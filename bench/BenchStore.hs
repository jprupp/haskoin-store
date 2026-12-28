-- | The store of the benchmarks that serve a made-up chain over HTTP: the
-- load-test server of @bench\/Main.hs@ and @haskoin-store-bench xpub-load@
-- ("XPubLoad").
--
-- A made-up chain has blocks with no work and transactions with no
-- signatures, so no node would take it, and the store, which follows a
-- node, cannot be given it as it runs. 'benchStore' puts together a
-- t'Store' from the parts that 'Haskoin.Store.withStore' starts, with no
-- node and no follower, and a way to import each block of the chain after
-- its best block: written to block files as a node writes them, with the
-- writer of the tests ("Haskoin.Store.Integration.BlockWriter"), and
-- imported with the import that the follower runs
-- ('Haskoin.Store.Database.Logic.importBlockAt'). A request goes through the same
-- web server and the same readers as in a store that follows a node.
module BenchStore
  ( benchStore,
    benchStoreWith,
    openAsStore,
    storeConfig,
    webConfig,
    quiet,
    scriptOf,
    mine,
  )
where

import Control.Concurrent.STM (STM, TVar, atomically, newTVarIO, readTVar, writeTVar)
import Control.Monad (forM_, void)
import Data.ByteString (ByteString)
import Data.Int (Int64)
import Data.List.NonEmpty qualified as NonEmpty
import Data.Maybe (fromMaybe)
import Haskoin
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..))
import Haskoin.Bitcoind.Zmq (Topic (..))
import Haskoin.Store
import Haskoin.Store.BlockFiles (openNodeReader)
import Haskoin.Store.BlockNode qualified as Store
import Haskoin.Store.Database.BlockIndex (readerFolder)
import Haskoin.Store.Database.Folder (putLayerBack, storeOptions)
import Haskoin.Store.Database.Logic (importBlockAt, initBest)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Fleet (Held (..))
import Haskoin.Store.Fleet.Member (Member (..), MemberConfig (..), noteBest, noteSynced)
import Haskoin.Store.Follow (defaultKeep)
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter, writeChainBlock)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Manager.Fleet (connectDB, storeMember, withFleetEvents, withStoreFleet)
import Haskoin.Store.Node.Link (LinkConfig (..), newNodeLink)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Startup (connectRedis)
import NQE (publish, withPublisher)
import System.FilePath ((</>))

-- | Open a database as a store does when it starts, for a benchmark that
-- imports into it with no server: with the newest blocks of the last run,
-- which are not in the tables yet, put back, and with the node's block files,
-- in the second folder, for its reads.
openAsStore :: Network n -> FilePath -> FilePath -> (DatabaseReader n -> IO a) -> IO a
openAsStore net dir folder f =
  withStoreReader net False 32 dir storeOptions Nothing $ \db -> do
    reader <- openNodeReader net folder >>= either (fail . show) return
    void (putLayerBack quiet (readerFolder db))
    f db {blockFiles = Just reader}

-- | A link to a node that is not there, for the member of the fleet
-- ('storeMember'): the benchmark has none, and its member hears from
-- 'standIn' what a node would say.
noNode :: StoreConfig n -> FilePath -> LinkConfig n
noNode cfg folder =
  LinkConfig
    { net = cfg.net,
      rpc =
        RpcConfig
          { endpoint = UnixEndpoint (folder </> "no-node.sock"),
            credentials = CookieFile (folder </> "no-cookie")
          },
      zmq = NonEmpty.singleton (UnixEndpoint (folder </> "no-zmq.sock"), [HashBlock]),
      rpcWait = 1000000,
      rpcServerTimeout = 1000000,
      logger = cfg.logger
    }

-- | A member of the fleet that hears of its own store what a store hears
-- of its node: the work of each block that it has, and its best block. The
-- keeper moves the tip of the fleet only to blocks that its node says, so
-- without this the tip would never move.
standIn :: DatabaseReader n -> STM ChainHeader -> Member n -> Member n
standIn db heard m = m {config = m.config {nodeWork = held, nodeBest = best}}
  where
    held h = fmap (\b -> Held {height = b.height, work = b.work}) <$> Q.getBlock db h
    best = do
      ChainHeader header _ <- atomically heard
      let h = headerHash header
      fmap (h,) <$> held h

-- | The store of the benchmark, with a way to import a block of the chain
-- after its best block: the parts that 'withStore' starts, but the node
-- and its follower, with a node whose health is always up (see the head
-- of the module). A block is written to the block files of the folder
-- given, which the store reads as a node's, and imported with its places;
-- it is then the best block of the store, of its member of the fleet and
-- of its events, as one that the follower imports.
benchStore ::
  (KnownNetwork n) => FilePath -> StoreConfig n -> (Store n -> (Block n -> IO ()) -> IO a) -> IO a
benchStore folder cfg action = do
  writer <- newChainWriter cfg.net folder maxBlockFileSize
  benchStoreWith folder cfg (writeChainBlock writer) action

-- | 'benchStore' with the writing of each block left to the caller: a
-- function that writes the block of a height where the store's reader will
-- find it, in the folder given or linked into it, and gives its places.
-- A benchmark whose folder holds a chain written before, which a fresh
-- writer would write over, uses it.
benchStoreWith ::
  (KnownNetwork n) =>
  FilePath ->
  StoreConfig n ->
  (BlockHeight -> Block n -> IO BlockFileVal) ->
  (Store n -> (Block n -> IO ()) -> IO a) ->
  IO a
benchStoreWith folder cfg write action = do
  redis <- mapM connectRedis cfg.redis
  connectDB cfg SharedFolder {blocks = folder, index = folder </> "index"} $ \db ->
    withPublisher $ \pub -> do
      lk <- newNodeLink (noNode cfg folder)
      linkless <- storeMember cfg lk (pure Nothing) redis db
      initBest db >>= either (fail . show) return
      own <-
        Q.getBestBlock db
          >>= maybe (fail "The database has no best block") (Q.getBlock db)
          >>= maybe (fail "The database lacks its best block") (\bd -> return (ChainHeader bd.header bd.height))
      heard <- newTVarIO (own, fromIntegral own.header.timestamp)
      let member = standIn db (fst <$> readTVar heard) <$> linkless
      let add b = do
            best <-
              Q.getBestBlock db
                >>= maybe (fail "The database has no best block") (Q.getBlock db)
                >>= maybe (fail "The database lacks its best block") return
            let node = Store.BlockNode b.header (best.height + 1) (best.work + Store.headerWork b.header)
                h = headerHash b.header
            places <- write node.height b
            _ <- importBlockAt db b node places >>= either (fail . show) return
            atomically (writeTVar heard (ChainHeader b.header node.height, fromIntegral b.header.timestamp))
            forM_ member (`noteBest` h)
            publish (StoreBestBlock h) pub
      -- the bench writes every block itself: its store is in sync from
      -- the start, and its member may take turns once it is well
      forM_ member (atomically . noteSynced)
      withStoreFleet member . withFleetEvents pub member $ \events ->
        action
          Store
            { db,
              fleet = member,
              events,
              pub,
              net = cfg.net,
              nodeHealth = alwaysWell heard,
              mirror = Nothing
            }
          add

-- | The health of a node that is always up, which the store follows, and
-- whose mempool the store has.
--
-- Its best block is the store's own, heard as each block is imported:
-- the benchmark's member takes its turns, and the age of the best block
-- is that of its time.
alwaysWell :: TVar (ChainHeader, Int64) -> HealthReads
alwaysWell heard =
  HealthReads
    { node =
        return
          NodeHealth {rpc = True, zmq = True, synced = True, stop = Nothing, checking = Nothing, reorganising = False},
      mempool =
        return MirrorHealth {dirty = False, known = 0, held = 0, synced = True, primed = True, refilling = False},
      pending = return 0,
      asked = return (),
      nodeBest = Just <$> readTVar heard,
      reorganising = return False,
      walkedFrom = return Nothing
    }

-- | The store of the benchmark, with its database in the folder given.
storeConfig :: Network n -> FilePath -> Maybe String -> Logger -> StoreConfig n
storeConfig net dir redis logger =
  StoreConfig
    { folder = dir,
      keep = defaultKeep,
      net = net,
      redis = redis,
      gap = 32,
      maxAddresses = 0,
      xpubCache = True,
      clocks = defaultClocks,
      follow = Nothing,
      stats = Nothing,
      logger = logger
    }

-- | A logger that says nothing below an error, and keeps nothing.
quiet :: Logger
quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}

-- | The web server of the benchmark, on a port, with the store's own
-- readers and no limit on requests.
webConfig :: Store n -> Int -> WebConfig n
webConfig store port =
  WebConfig
    { host = "127.0.0.1",
      port = port,
      store = store,
      maxLaggingBlocks = 1000000,
      limits = defaultWebLimits,
      version = "bench",
      stats = Nothing,
      tickerURL = "",
      priceHistoryURL = "",
      noBlockchainInfo = False,
      accessLog = False,
      tls = Nothing,
      nodeRpc = Nothing,
      idleTimeout = 30,
      logger = quiet,
      wrapReads = return
    }

-- | The output script of an address.
scriptOf :: Address n -> ByteString
scriptOf = fromMaybe (error "script") . addressToScriptBS

-- | A block that holds the transactions on top of a parent, with a header
-- that has the work of a regtest chain and the parent's difficulty.
mine :: BlockHeader -> [Tx n] -> Block n
mine parent txs = Block header txs
  where
    merkle = either error id (buildMerkleRoot (map txHash txs))
    candidate = BlockHeader 0x20000000 (headerHash parent) merkle (parent.timestamp + 600) parent.bits
    header = mineHeader candidate
