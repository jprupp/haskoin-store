-- | Load-test server for the web API.
--
-- Imports a synthetic regtest chain into a fresh database, then serves the
-- web API on it until killed, so that a load generator such as wrk can be
-- pointed at it. See @scripts/bench-web.sh@.
--
-- The chain is made up: its blocks have no work and its transactions no
-- signatures, so no node would take it, and the store, which follows a
-- node, cannot be given it as it runs. The server writes each block to
-- block files as a node writes them, with the writer of the tests
-- ("Haskoin.Store.Integration.BlockWriter": the store itself writes no
-- block file), and imports it with the places of its records, with the
-- import that the follower of a store runs
-- ('Haskoin.Store.Logic.importBlockAt'). It serves through a t'Store'
-- that it puts together from the parts that 'Haskoin.Store.withStore'
-- starts: the same database, the same reader of the node's block files,
-- member of the fleet and its events, with a node whose health is always
-- up. A request goes through the same web server and the same
-- readers as in a store that follows a node. The genesis block is not in
-- the files, and its raw block is not served.
--
-- > haskoin-store-bench PORT BLOCKS [REDIS_URL]
--
-- Ten other things are measured without a server: @haskoin-store-bench
-- micro@ times the pure functions that encode a response,
-- @haskoin-store-bench bootstrap@ the bootstrap of an empty database, step
-- by step ("Bootstrap"),
-- @haskoin-store-bench import@ the import of full blocks ("Import"),
-- @haskoin-store-bench catchup@ the import of a chain of heavy blocks from
-- a node's files, as the follower takes them in ("Catchup"),
-- @haskoin-store-bench merge@ what the merge records of those blocks cost
-- the readers of the database ("Merge"), @haskoin-store-bench
-- admission@ how the limit on long requests behaves under load
-- ("Admission"), @haskoin-store-bench rawblock@ a raw block from the node's block files
-- ("RawBlock"), @haskoin-store-bench xpub-page@
-- what a page of a cached xpub costs Redis ("XPubPage"), and
-- @haskoin-store-bench pool-reads@ what the shared mempool costs to fill,
-- to move over a block and to read ("PoolReads"), and @haskoin-store-bench
-- pool-block@ how long a store's shared mempool takes to be in step with
-- its node again after each block, against a real node ("PoolBlock").
--
-- Set @BENCH_LOG=1@ to print the log of the store.
--
-- Every block holds a coinbase and ten transactions. The coinbase and one
-- output of each transaction pay the "hot" address, so it gains eleven
-- transactions per block. Nine outputs per block go to the first 100
-- external and change addresses of the benchmark xpub, in turn. Both are
-- printed once the chain is synced. With 400 blocks or more, the last one
-- also holds 3,000 transactions that spend outputs of the hot address.
--
-- While it serves, the server reads commands from its standard input, each
-- of which mines blocks on its chain and imports them, as the store
-- imports what its node announces, to measure how the store keeps up
-- with what comes after the xpub is cached:
--
-- * @idle N@: N blocks with nothing but their coinbase, which touch no
--   address of the xpub;
-- * @pay@: a block as those of the chain, which pays nine addresses of the
--   xpub;
-- * @addr M I@: a block that pays the address of index I of chain M of the
--   xpub, once: one past the gap is not seen until a payment within the gap
--   brings it in.
--
-- It prints @mined H@ with the height of the last block once it has
-- imported them.
module Main (main) where

import Admission (admissionBench)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVar, writeTVar)
import Control.DeepSeq (NFData, force)
import Control.Exception (bracket, evaluate)
import Control.Monad (forM_, unless)
import Data.Aeson (toEncoding)
import Data.Aeson.Encoding (encodingToLazyByteString)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Default (def)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Serialize (decode, encode)
import Data.Streaming.Network (bindPortTCP)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Vector qualified as V
import Data.Word (Word32)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin
import Haskoin.Store
import Haskoin.Store.BlockNode qualified as Store
import Haskoin.Store.Common (childKey)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Fleet.Member (noteBest)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.Log (LogLevel (..), Logger (..), withLogger)
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter, writeChainBlock)
import Haskoin.Store.Logic (importBlockAt, initBest)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Manager.Fleet (connectDB, storeMember, withFleetEvents, withStalls, withStoreFleet)
import Haskoin.Store.Database.Writer (runWriterReport)
import Haskoin.Store.Startup (connectRedis)
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..))
import Haskoin.Bitcoind.Zmq (Topic (..))
import Haskoin.Store.Node.Link (LinkConfig (..), newNodeLink)
import Data.List.NonEmpty qualified as NonEmpty
import Bootstrap (bootstrapBench)
import Catchup (catchupBench)
import Import (importBench)
import Merge (mergeBench)
import NQE (publish, withPublisher)
import Network.Socket (close)
import PoolBlock (poolBlockBench)
import PoolReads (poolReadsBench)
import RawBlock (rawBlockBench)
import XPubPage (xpubPageBench)
import System.Environment (getArgs, lookupEnv)
import System.FilePath ((</>))
import System.IO (hFlush, isEOF, stdout)

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["micro"] -> micro
    "import" : more -> importBench more
    "catchup" : more -> catchupBench more
    "bootstrap" : more -> bootstrapBench more
    "merge" : more -> mergeBench more
    "admission" : more -> admissionBench more
    "rawblock" : more -> rawBlockBench more
    "xpub-page" : more -> xpubPageBench more
    "pool-reads" : more -> poolReadsBench more
    "pool-block" : more -> poolBlockBench more
    _ -> server args

server :: [String] -> IO ()
server args = do
  let (port, nblocks, redis) = case args of
        [p, n] -> (read p, read n, Nothing)
        [p, n, r] -> (read p, read n, Just r)
        _ -> error "usage: haskoin-store-bench PORT BLOCKS [REDIS_URL]"
  withSystemTempDirectory "haskoin-store-bench-" $ \dir -> do
    let net = bchRegTest
        blocks = chain net nblocks
    logged <- maybe False (`notElem` ["", "0"]) <$> lookupEnv "BENCH_LOG"
    -- MAX_REQUESTS: the ceiling of the limit on the long requests answered
    -- at once, whose other inputs are the store's; no limit by default
    capped <- maybe 0 read <$> lookupEnv "MAX_REQUESTS"
    -- BLOCK_CACHE_MB: RocksDB's block cache, for a store whose reads go to
    -- the disk; 1024 MB otherwise
    cache <- maybe 1024 read <$> lookupEnv "BLOCK_CACHE_MB"
    let withLog f = if logged then withLogger LevelDebug f else f quiet
    withLog $ \logger ->
      benchStore (dir </> "blocks") (storeConfig net (dir </> "db") redis logger cache) $ \store add -> do
        mapM_ add blocks
        T.putStrLn $ "hot address: " <> addrText net hotAddr
        T.putStrLn $ "xpub: " <> xPubExport net benchXPub
        T.putStrLn $ "xpub address: " <> addrText net (xpubAddr 0 0)
        bh <- Q.getBestBlock store.db
        T.putStrLn $ "best block: " <> maybe "" blockHashToHex bh
        putStrLn $ "serving on port " <> show port
        hFlush stdout
        let limits = def {maxRequests = capped}
        -- with BENCH_LOG=1 the web server logs each request too
        withAsync (commands blocks add) $ \_ ->
          bracket (bindPortTCP port "127.0.0.1") close $
            runWebSocket
              ((webConfig store port) {limits = limits, logger = if logged then logger else quiet} :: WebConfig)

-- | A link to a node that is not there, for the member of the fleet
-- ('storeMember'), which asks a node for the work of a block: the
-- benchmark has none, so each call fails at once and the member hears
-- nothing from it.
noNode :: StoreConfig -> FilePath -> LinkConfig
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

-- | The store of the benchmark, with a way to import a block of the chain
-- after its best block: the parts that 'withStore' starts, but the node
-- and its follower, with a node whose health is always up (see the head
-- of the module). A block is written to the block files of the folder
-- given, which the store reads as a node's, and imported with its places;
-- it is then the best block of the store, of its member of the fleet and
-- of its events, as one that the follower imports.
benchStore :: FilePath -> StoreConfig -> (Store -> (Block -> IO ()) -> IO a) -> IO a
benchStore folder cfg action = do
  redis <- mapM connectRedis cfg.redis
  writer <- newChainWriter cfg.net folder maxBlockFileSize
  connectDB cfg SharedFolder {blocks = folder, index = folder </> "index"} $ \db ->
    withStalls cfg db $ \writes ->
      withPublisher $ \pub -> do
        lk <- newNodeLink (noNode cfg folder)
        member <- storeMember cfg lk redis db
        _ <- runWriterReport cfg.net db cfg.logger initBest
        own <-
          Q.getBestBlock db
            >>= maybe (fail "The database has no best block") (Q.getBlock db)
            >>= maybe (fail "The database lacks its best block") (\bd -> return (ChainHeader bd.header bd.height))
        heard <- newTVarIO (own, fromIntegral own.header.timestamp)
        let add b = do
              best <-
                Q.getBestBlock db
                  >>= maybe (fail "The database has no best block") (Q.getBlock db)
                  >>= maybe (fail "The database lacks its best block") return
              let node = Store.BlockNode b.header (best.height + 1) (best.work + Store.headerWork b.header)
                  h = headerHash b.header
              places <- writeChainBlock writer node.height b
              _ <- runWriterReport cfg.net db cfg.logger (\w -> importBlockAt w b node places)
              atomically (writeTVar heard (ChainHeader b.header node.height, fromIntegral b.header.timestamp))
              forM_ member (`noteBest` h)
              publish (StoreBestBlock h) pub
        withStoreFleet member . withFleetEvents cfg pub member $ \events ->
          action
            Store
              { db,
                fleet = member,
                events,
                pub,
                net = cfg.net,
                writes,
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
          NodeHealth {rpc = True, zmq = True, synced = True, stop = Nothing, embedded = False, reorganising = False},
      checking = return Nothing,
      mempool =
        return MirrorHealth {dirty = False, known = 0, held = 0, synced = True, primed = True, refilling = False},
      pending = return 0,
      asked = return (),
      nodeBest = Just <$> readTVar heard,
      reorganising = return False,
      walkedFrom = return Nothing
    }

-- | Mine the blocks that the commands on the standard input ask for, on top
-- of the chain and of those mined before, and import them.
commands :: [Block] -> (Block -> IO ()) -> IO ()
commands blocks add = newIORef [] >>= loop
  where
    loop mined =
      isEOF >>= \case
        True -> return ()
        False -> do
          ws <- words <$> getLine
          more <- readIORef mined
          let tip = last (blocks <> more)
              h0 = length blocks + length more
              new = case ws of
                ["idle", n] -> grow tip (h0 + 1) [const [] | _ <- [1 .. read n :: Int]]
                ["pay"] -> grow tip (h0 + 1) [\h -> spends h (txHash (coinbase (h - 1)))]
                ["addr", m, i] -> grow tip (h0 + 1) [\h -> [toAddr (read m) (read i) (txHash (coinbase (h - 1)))]]
                _ -> []
          unless (null new) $ do
            modifyIORef' mined (<> new)
            mapM_ add new
            putStrLn ("mined " <> show (h0 + length new))
            hFlush stdout
          loop mined
    grow _ _ [] = []
    grow parent h (f : fs) =
      let b = mine parent.header (coinbase h : f h)
       in b : grow b (h + 1) fs
    toAddr m i cb =
      Tx
        1
        [TxIn (OutPoint cb 0) "" maxBound]
        [TxOut 400000000 (scriptOf (xpubAddr m i)), TxOut 4500000000 hotScript]
        []
        0

addrText :: Network -> Address -> T.Text
addrText net = fromMaybe (error "address") . addrToText net

-- | The store of the benchmark, with the megabytes of its block cache.
storeConfig :: Network -> FilePath -> Maybe String -> Logger -> Int -> StoreConfig
storeConfig net dir redis logger cache =
  StoreConfig
    { db = dir,
      net = net,
      redis = redis,
      gap = 32,
      redisMaxXPubBytes = 2048 * 1048576,
      xpubs = defaultXPubConfig,
      clocks = defaultClocks,
      follow = Nothing,
      stats = Nothing,
      blockCache = Just (cache * 1024 * 1024),
      logger = logger
    }

quiet :: Logger
quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}

webConfig :: Store -> Int -> WebConfig
webConfig store port =
  WebConfig
    { host = "127.0.0.1",
      port = port,
      store = store,
      maxLaggingBlocks = 1000000,
      limits = def,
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

---------------------
-- Synthetic chain --
---------------------

benchXPub :: XPubKey
benchXPub = deriveXPubKey (either error id (makeXPrvKey "haskoin-store benchmark seed"))

xpubAddr :: Word32 -> Word32 -> Address
xpubAddr m i = maybe (error "No child key") xPubAddr (childKey benchXPub m >>= (`childKey` i))

hotAddr :: Address
hotAddr = pubKeyAddr (derivePublicKey (wrapSecKey True key))
  where
    key = fromMaybe (error "key") (secKey (B.replicate 32 0x42))

scriptOf :: Address -> ByteString
scriptOf = fromMaybe (error "script") . addressToScriptBS

-- | Blocks at heights 1 to n on top of the regtest genesis. The last block
-- of a chain of 400 blocks or more also spends 3,000 outputs that earlier
-- blocks paid to the hot address, one transaction each, so that there is a
-- large block to answer about.
chain :: Network -> Int -> [Block]
chain net n = go 1 net.genesisHeader
  where
    hot = hotScript
    -- the transactions of the block at a height, after its coinbase
    regular h
      | h <= 1 = []
      | otherwise = spends h (txHash (coinbase (h - 1)))
    go h parent
      | h > n = []
      | otherwise =
          let extra = if h == n && n >= 400 then wide else []
              block = mine parent (coinbase h : regular h <> extra)
           in block : go (h + 1) block.header
    -- the outputs to the hot address of the transactions of blocks 2 to
    -- 335, nine a block, each spent by a transaction of its own
    wide =
      [ Tx 1 [TxIn (OutPoint (txHash t) 1) "" maxBound] [TxOut 98990000 hot] [] 0
      | h <- [2 .. 335],
        t <- drop 1 (regular h)
      ]

-- | The script of the hot address.
hotScript :: ByteString
hotScript = scriptOf hotAddr

-- | The coinbase of the block at a height: it pays the hot address.
coinbase :: Int -> Tx
coinbase h = Tx 1 [TxIn nullOutPoint (encode (fromIntegral h :: Word32)) maxBound] [TxOut 5000000000 hotScript] [] 0

-- | The transactions of a block at a height but its coinbase, spending a
-- coinbase: one that splits it in nine, and nine that each pay an address of
-- the xpub, in turn, and the hot address.
spends :: Int -> TxHash -> [Tx]
spends h cb =
  let t1 = Tx 1 [TxIn (OutPoint cb 0) "" maxBound] (replicate 9 (TxOut 500000000 hotScript)) [] 0
      tk k =
        let j = fromIntegral (h * 9 + k) :: Word32
            a = xpubAddr (j `mod` 2) ((j `div` 2) `mod` 50)
         in Tx
              1
              [TxIn (OutPoint (txHash t1) (fromIntegral k)) "" maxBound]
              [TxOut 400000000 (scriptOf a), TxOut 99000000 hotScript]
              []
              0
   in t1 : map tk [0 .. 8]

mine :: BlockHeader -> [Tx] -> Block
mine parent txs = Block header txs
  where
    merkle = either error id (buildMerkleRoot (map txHash txs))
    candidate = BlockHeader 0x20000000 (headerHash parent) merkle (parent.timestamp + 600) parent.bits
    header = mineHeader candidate

-----------------------
-- Microbenchmarks --
-----------------------

-- | Time per call of the pure functions on the encoding path of a response.
-- Each call gets one of 64 different inputs, so that GHC cannot share the
-- result between calls.
micro :: IO ()
micro = do
  let net = bchRegTest
      blocks = chain net 66
      txs = V.fromList [b.txs !! 2 | b <- drop 2 blocks]
      addrs = V.generate 64 (xpubAddr 0 . fromIntegral)
      hot = scriptOf hotAddr
      txdata tx =
        TxData
          { block = BlockRef 3 2,
            tx = tx,
            prevs = IntMap.fromList [(0, Prev hot 500000000)],
            deleted = False,
            rbf = False,
            timestamp = 1700000000,
            spenders = IntMap.fromList [(0, Spender (txHash tx) 0)]
          }
      tds = V.map txdata txs
      tdbytes = V.map encode tds
      ts = V.map (toTransaction net) tds
      pick :: V.Vector a -> Int -> a
      pick v i = v V.! (i `mod` 64)
  _ <- evaluate (force (tds, tdbytes, ts, addrs))
  bench "addrToText cashaddr" (addrToText net . pick addrs)
  bench "addrToText base58" (addrToText btc . pick addrs)
  bench "Address JSON (cashaddr)" (fmap encodingToLazyByteString . addrToEncoding net . pick addrs)
  bench "txHash" (txHash . pick txs)
  bench "TxData decode" (\i -> either error id (decode (pick tdbytes i)) :: TxData)
  bench "toTransaction" (toTransaction net . pick tds)
  bench "Transaction JSON" (encodingToLazyByteString . marshalEncoding net . pick ts)
  bench "TxHash JSON" (encodingToLazyByteString . toEncoding . txHash . pick txs)
  bench "BlockRef JSON" (\i -> encodingToLazyByteString (toEncoding (BlockRef (fromIntegral i) 1)))
  bench "StoreOutput JSON" (encodingToLazyByteString . marshalEncoding net . firstOf . (.outputs) . pick ts)
  bench "StoreInput JSON" (encodingToLazyByteString . marshalEncoding net . firstOf . (.inputs) . pick ts)
  where
    n = 200000
    firstOf = fromMaybe (error "empty") . listToMaybe
    bench :: (NFData a) => String -> (Int -> a) -> IO ()
    bench name f = do
      _ <- evaluate (force (f 0))
      t0 <- getMonotonicTimeNSec
      let go i
            | i >= n = return ()
            | otherwise = evaluate (force (f i)) >> go (i + 1)
      go 0
      t1 <- getMonotonicTimeNSec
      putStrLn $ name <> ": " <> show (fromIntegral (t1 - t0) / fromIntegral n / 1000 :: Double) <> " us"
