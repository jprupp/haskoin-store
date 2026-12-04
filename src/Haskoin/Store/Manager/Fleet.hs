-- |
-- Module      : Haskoin.Store.Manager.Fleet
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The half of the wiring of a store that stays whatever the store takes
-- its blocks from: the RocksDB database with its block files and settled
-- files, the watch on its write stalls, and the store as a member of its
-- fleet in Redis, with the events that the fleet tells the clients.
--
-- "Haskoin.Store.Manager" starts these around the other half,
-- "Haskoin.Store.Manager.Node", which starts the peer-to-peer node, the
-- validation and the path into the pool, and which the store is to
-- replace by a bitcoind that it follows. Nothing here knows of peers.
module Haskoin.Store.Manager.Fleet
  ( cachePrefix,
    connectDB,
    withStalls,
    storeMember,
    withStoreFleet,
    withFleetEvents,
  )
where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.STM (TVar, newTVarIO)
import Control.Exception (Exception (..), handle, throwIO)
import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.Serialize (Serialize, decode)
import Data.Text qualified as T
import Data.Word (Word64)
import Database.Redis qualified as Redis
import Haskoin (Network (..))
import Haskoin.Store.Log (LogLevel (..), logAt, withSource)
import Haskoin.Store.BlockFiles
  ( StoreBlocks (..),
    blockFilesConfig,
    closeBlockReader,
    closeStoreBlocks,
    openNodeReader,
  )
import Haskoin.Store.Common (StoreEvent (..))
import Haskoin.Store.Data (DatabaseHealth)
import Haskoin.Store.Database.BlockIndex (ModeChanged, openStoreBlockFiles, settleBlockMode)
import Haskoin.Store.Database.Version (VersionRefused, checkVersion)
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    createDataMetrics,
    withGenerations,
    withLayeredReader,
  )
import Haskoin.Store.Database.Stalls (noStall, watchStalls)
import Haskoin.Store.Exception (bracket)
import Haskoin.Store.Startup (StartupError (..))
import Haskoin.Store.Fleet.Member
  ( Member (..),
    MemberConfig (..),
    memberCacheLoop,
    memberEvents,
    memberKeeperLoop,
    memberLoop,
    newMember,
  )
import Haskoin.Store.Fleet.Redis (FleetEvent (..))
import Haskoin.Store.Manager.Config (StoreClocks (..), StoreConfig (..))
import Haskoin.Store.Manager.Files (StoreFiles (..), blockModeOf)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Settled.Generations (closeGenerations, newGenerations)
import Haskoin.Store.TipLayer.Fold (FoldFailed (..), SettledConfig (..), checkSettledConfig)
import Haskoin.Store.Validate (Validation)
import Haskoin.Store.XPub.Service (XPubConfig (..))
import NQE (Publisher, publish, withPublisher)
import System.Random (randomIO)

-- | What every key of the fleet in Redis starts with. The number is that of
-- the way the fleet keeps its state: stores that keep it in another way
-- have another, and so are a fleet of their own on the same Redis, where
-- sharing keys would have each misread what the other wrote. It is 3 since
-- the rules of the shared mempool are decided in Haskell
-- ("Haskoin.Store.Fleet.Pool.Decide"), which keeps what a transaction does
-- at addresses in a form that the script before it does not read.
cachePrefix :: Network -> ByteString
cachePrefix net = "hs3:" <> C.pack net.name <> ":"

-- | The store as a member of its fleet, on the Redis that
-- 'Haskoin.Store.Startup.connectRedis' connected and checked ('Nothing'
-- only without one, in tests): under a name of its own, with the lease of its clocks (the @clocks@ of its
-- configuration), views of its last six blocks, and the store's limit on
-- the age of unconfirmed transactions.
storeMember :: StoreConfig -> Maybe Redis.Connection -> DatabaseReader -> Maybe Validation -> IO (Maybe Member)
storeMember cfg redis db validation = case redis of
  Just conn -> do
    name <- C.pack . show <$> (randomIO :: IO Word64)
    Just
      <$> newMember
        MemberConfig
          { prefix = cachePrefix cfg.net,
            name,
            lease = cfg.clocks.lease,
            depth = 6,
            expiry = fromIntegral cfg.mempoolTimeout * 24 * 3600,
            maxMempool = cfg.maxMempool,
            cacheMax = max 1 cfg.redisMaxXPubs,
            indexer = cfg.xpubs.indexer,
            stats = cfg.stats,
            note = \level -> logAt level (withSource "Fleet" cfg.logger),
            validation
          }
        conn
        db
  -- without Redis the store syncs blocks, but is unhealthy and answers 503
  Nothing -> return Nothing

-- | Watch RocksDB for write stalls while an action runs
-- ("Haskoin.Store.Database.Stalls"), and give the action the latest state.
withStalls :: StoreConfig -> DatabaseReader -> (TVar DatabaseHealth -> IO a) -> IO a
withStalls cfg db action = do
  writes <- newTVarIO noStall
  withAsync (watchStalls note cfg.stats db.db writes) $ \a -> link a >> action writes
  where
    note level = logAt level (withSource "Database" cfg.logger)

-- | Take the store's turns as a member of its fleet while an action runs,
-- if it is one: every two seconds, whenever the best block changes, and
-- an offer as soon as a transaction comes ('memberLoop'). Beside them, in
-- a thread of its own, the member builds the entries of the fleet's cache
-- of extended public keys that requests asked for.
--
-- Each time the member finds that the pool lost what it had, the path
-- into the pool reads its sources again: it reads the count of that
-- itself ('Haskoin.Store.Ingest.Run.fleet'), in its order with the moves
-- of the tip.
withStoreFleet :: Maybe Member -> IO a -> IO a
withStoreFleet Nothing action = action
withStoreFleet (Just member) action =
  withAsync (memberLoop member) $ \a ->
    withAsync (memberCacheLoop member) $ \b ->
      withAsync (memberKeeperLoop member) $ \d -> link a >> link b >> link d >> action

-- | Run an action with the events that the store tells its clients: those
-- of the fleet, which a thread reads from Redis for as long as the action
-- runs. Without a fleet, in tests, those that the block store publishes.
withFleetEvents ::
  StoreConfig ->
  Publisher StoreEvent ->
  Maybe Member ->
  (Publisher StoreEvent -> IO a) ->
  IO a
withFleetEvents _ pub Nothing action = action pub
withFleetEvents _ _ (Just member) action =
  withPublisher $ \shared ->
    withAsync (memberEvents member False (tell shared)) $ \a -> link a >> action shared
  where
    tell shared event = forM_ (told event) (`publish` shared)
    told = \case
      FleetBlock h -> StoreBestBlock <$> hash h
      FleetEntered h -> StoreMempoolNew <$> hash h
      FleetLeft h -> StoreMempoolDelete <$> hash h
    hash :: (Serialize x) => ByteString -> Maybe x
    hash = either (const Nothing) Just . decode

-- | Open the database described by the configuration, check its version
-- ('checkVersion'), open the block files with what the database holds
-- of them ("Haskoin.Store.Database.BlockIndex"), and run an action with
-- the reader. A database of another version is refused before the folder
-- of the block files is touched, and is left as it was.
connectDB ::
  StoreConfig ->
  StoreFiles ->
  (DatabaseReader -> IO a) ->
  IO a
connectDB cfg files f = do
  -- tip layer: a fold depth below the least is refused before anything
  forM_ cfg.settled (either (throwIO . SettledConfigWrong) (\_ -> pure ()) . checkSettledConfig)
  stats <- mapM createDataMetrics cfg.stats
  withLayeredReader
    cfg.net
    cfg.initGap
    cfg.gap
    cfg.db
    cfg.bloom
    cfg.maxOpenFiles
    cfg.writeBufferSize
    cfg.maxWalSize
    cfg.backgroundJobs
    cfg.blockCache
    stats
    $ \db -> do
      -- a database of another version is a fault of the start, which the
      -- program reports in words
      handle (\(v :: VersionRefused) -> throwIO (StartupError (T.pack (displayException v)))) $
        checkVersion (logAt LevelInfo (withSource "Database" cfg.logger)) db
      withBlockFiles db (withSettled f)
  where
    -- settled-api: the generations of the settled files, opened when a
    -- request first names one ("Haskoin.Store.Settled.Generations")
    withSettled g db = case cfg.settled of
      Nothing -> g db
      Just settled ->
        bracket
          (newGenerations cfg.net settled.folder blocksFolder)
          closeGenerations
          (\gens -> g (withGenerations gens db))
    blocksFolder = case files of
      OwnStoreFiles -> cfg.blocks
      SharedStoreFiles shared -> shared.blocks
    -- the mode first: a database whose places are of another folder is
    -- refused before any folder is opened, as a fault of the start that
    -- the program reports in words
    withBlockFiles db g = do
      handle (\(m :: ModeChanged) -> throwIO (StartupError (T.pack (displayException m)))) $
        settleBlockMode (logAt LevelInfo (withSource "Database" cfg.logger)) db (blockModeOf files)
      case files of
        OwnStoreFiles -> do
          let report = logAt LevelWarn (withSource "Database" cfg.logger)
          bracket
            (openStoreBlockFiles report (blockFilesConfig cfg.net cfg.blocks) db)
            (mapM_ closeStoreBlocks . (.blockFiles))
            g
        -- read where they are: nothing of the store's own is opened
        SharedStoreFiles shared ->
          bracket
            (openNodeReader cfg.net shared.blocks >>= either throwIO return)
            closeBlockReader
            (\r -> g db {blockFiles = Just (NodeBlocks r)})
