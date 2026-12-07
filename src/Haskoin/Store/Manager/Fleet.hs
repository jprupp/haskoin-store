-- |
-- Module      : Haskoin.Store.Manager.Fleet
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The half of the wiring of a store that stays whatever the store takes
-- its blocks from: the RocksDB database, with the places of its blocks in
-- the node's files, the watch on its write stalls, and the store as a member of its
-- fleet in Redis, with the events that the fleet tells the clients.
--
-- "Haskoin.Store.Manager" starts these around the other half,
-- "Haskoin.Store.Manager.Node", which follows the node. Nothing here knows
-- of the node.
module Haskoin.Store.Manager.Fleet
  ( cachePrefix,
    connectDB,
    withStalls,
    storeMember,
    maxCachedXPubs,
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
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Common (StoreEvent (..))
import Haskoin.Store.Data (DatabaseHealth)
import Haskoin.Store.Database.BlockIndex (ModeChanged, settleBlockMode)
import Haskoin.Store.Database.Version (VersionRefused, checkVersion)
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    createDataMetrics,
    withLayeredReader,
  )
import Haskoin.Store.Database.Stalls (noStall, watchStalls)
import Haskoin.Store.Exception (bracket, tryAny)
import Haskoin.Store.Fleet (Held (..))
import Haskoin.Store.Node.Link (NodeLink, bestWork, chainWork)
import Haskoin.Store.Settled.Build.Machine (roomForFolder)
import Haskoin.Store.Startup (StartupError (..))
import Haskoin.Store.Fleet.Member
  ( Member (..),
    MemberConfig (..),
    memberCacheLoop,
    memberEvents,
    memberLoop,
    newMember,
  )
import Haskoin.Store.Fleet.Redis (FleetEvent (..))
import Haskoin.Store.Manager.Config (StoreClocks (..), StoreConfig (..))
import Haskoin.Store.Manager.Files (blockModeOf)
import Haskoin.Store.Node.Locate (SharedFolder (..))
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

-- | The most xpubs in the fleet's cache, 10,000, evicted by GreedyDual:
-- those that cost least to index again go first, of those not used for a
-- while. The memory that they take in Redis is the bound that a store sets
-- (@--redis-max-xpub-mb@, @redisMaxXPubBytes@ of t'StoreConfig'); this one
-- is fixed, and a builder who wants another changes it here.
maxCachedXPubs :: Int
maxCachedXPubs = 10000

-- | The store as a member of its fleet, on the Redis that
-- 'Haskoin.Store.Startup.connectRedis' connected and checked ('Nothing'
-- only without one, in tests): under a name of its own, with the lease of
-- its clocks (the @clocks@ of its configuration) and views of its last six
-- blocks.
storeMember :: StoreConfig -> NodeLink -> Maybe Redis.Connection -> DatabaseReader -> IO (Maybe Member)
storeMember cfg lk redis db = case redis of
  Just conn -> do
    name <- C.pack . show <$> (randomIO :: IO Word64)
    Just
      <$> newMember
        MemberConfig
          { prefix = cachePrefix cfg.net,
            name,
            lease = cfg.clocks.lease,
            depth = 6,
            cacheMax = maxCachedXPubs,
            cacheBytes = max 1048576 cfg.redisMaxXPubBytes,
            indexer = cfg.xpubs.indexer,
            stats = cfg.stats,
            note,
            -- a node that does not answer gives nothing: the store does
            -- not vote, and the keeper says no block, until it answers
            nodeWork = \h -> asked (fmap held <$> chainWork lk h),
            nodeBest = asked (Just . fmap held <$> bestWork lk)
          }
        conn
        db
  -- without Redis the store syncs blocks, but is unhealthy and answers 503
  Nothing -> return Nothing
  where
    note level = logAt level (withSource "Fleet" cfg.logger)
    held (height, work) = Held {height, work}
    asked :: IO (Maybe a) -> IO (Maybe a)
    asked ask =
      tryAny ask >>= \case
        Right r -> return r
        Left e -> Nothing <$ note LevelDebug ("The node did not say the work of a block: " <> T.pack (show e))

-- | Watch RocksDB for write stalls while an action runs
-- ("Haskoin.Store.Database.Stalls"), and give the action the latest state.
withStalls :: StoreConfig -> DatabaseReader -> (TVar DatabaseHealth -> IO a) -> IO a
withStalls cfg db action = do
  writes <- newTVarIO noStall
  withAsync (watchStalls note cfg.stats db.db writes) $ \a -> link a >> action writes
  where
    note level = logAt level (withSource "Database" cfg.logger)

-- | Take the store's turns as a member of its fleet while an action runs,
-- if it is one: every two seconds, and whenever the best block changes
-- ('memberLoop'). Beside them, in a thread of its own, the member builds
-- the entries of the fleet's cache of extended public keys that requests
-- asked for.
withStoreFleet :: Maybe Member -> IO a -> IO a
withStoreFleet Nothing action = action
withStoreFleet (Just member) action =
  withAsync (memberLoop member) $ \a ->
    withAsync (memberCacheLoop member) $ \b ->
      link a >> link b >> action

-- | Run an action with the events that the store tells its clients: those
-- of the fleet, which a thread reads from Redis for as long as the action
-- runs. Without a fleet, in tests, those that the follower publishes.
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
    tell shared _ event = forM_ (told event) (`publish` shared)
    told = \case
      FleetBlock h -> StoreBestBlock <$> hash h
      FleetEntered h -> StoreMempoolNew <$> hash h
      FleetLeft h -> StoreMempoolDelete <$> hash h
    hash :: (Serialize x) => ByteString -> Maybe x
    hash = either (const Nothing) Just . decode

-- | Open the database described by the configuration, check its version
-- ('checkVersion'), check that it names places in the node's folder that
-- this start reads ("Haskoin.Store.Database.BlockIndex"), open that
-- folder for reading, and run an action with the reader. A database of
-- another version, or of another folder, is refused before the folder is
-- opened, and is left as it was.
connectDB ::
  StoreConfig ->
  SharedFolder ->
  (DatabaseReader -> IO a) ->
  IO a
connectDB cfg files f = do
  stats <- mapM createDataMetrics cfg.stats
  withLayeredReader
    cfg.net
    cfg.gap
    cfg.db
    cfg.blockCache
    stats
    $ \db -> do
      -- a database of another version is a fault of the start, which the
      -- program reports in words
      handle (\(v :: VersionRefused) -> throwIO (StartupError (T.pack (displayException v)))) $
        checkVersion (logAt LevelInfo (withSource "Database" cfg.logger)) db
      withBlockFiles db f
  where
    -- the mode first: a database whose places are of another folder is
    -- refused before any folder is opened, as a fault of the start that
    -- the program reports in words
    withBlockFiles db g = do
      handle (\(m :: ModeChanged) -> throwIO (StartupError (T.pack (displayException m)))) $
        settleBlockMode (logAt LevelInfo (withSource "Database" cfg.logger)) db (blockModeOf files)
      -- read where they are, and never written; the reader keeps each
      -- file open, and the limit of open files must hold them all
      bracket
        (openNodeReader cfg.net files.blocks >>= either throwIO return >>= roomChecked)
        closeBlockReader
        (\r -> g db {blockFiles = Just r})
    roomChecked r = roomForFolder r >>= maybe (pure r) (throwIO . StartupError . T.pack)
