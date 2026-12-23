-- |
-- Module      : Haskoin.Store.Manager.Fleet
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The half of the wiring of a store that stays whatever the store takes
-- its blocks from: the folder of the database, with the places of its blocks in
-- the node's files, and the store as a
-- member of its fleet in Redis, with the events that the fleet tells the
-- clients.
--
-- "Haskoin.Store.Manager" starts these around the other half,
-- "Haskoin.Store.Manager.Node", which follows the node. Nothing here knows
-- of the node.
module Haskoin.Store.Manager.Fleet
  ( cachePrefix,
    connectDB,
    storeMember,
    remembering,
    withStoreFleet,
    withFleetEvents,
  )
where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.STM (STM, atomically, readTVar)
import Control.Exception (Exception (..), handle, throwIO)
import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.Bytewise (Serial, decode)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.Text qualified as T
import Database.Redis qualified as Redis
import Haskoin (BlockHash, ChainFamily (BitcoinCash), KnownNetwork, Network)
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Common (StoreEvent (..))
import Haskoin.Store.Database.BlockIndex (ModeChanged, readerFolder, settleBlockMode)
import Haskoin.Store.Database.Folder (FolderOptions (..), storeOptions)
import Haskoin.Store.Database.Layer (keepingLayer)
import Haskoin.Store.Database.Metrics (createDataMetrics)
import Haskoin.Store.Database.Query (checkSlots)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withStoreReader)
import Haskoin.Store.Database.Version (VersionStep (..), storedVersion, versionRefusal, versionStep)
import Haskoin.Store.Exception (bracket, tryAny)
import Haskoin.Store.Fleet (Held (..))
import Haskoin.Store.Fleet.Member
  ( Member (..),
    MemberConfig (..),
    memberEvents,
    memberListen,
    memberLoop,
    newMember,
    randomNumber,
  )
import Haskoin.Store.Fleet.Redis (FleetEvent (..))
import Haskoin.Store.Log (LogLevel (..), logAt, withSource)
import Haskoin.Store.Manager.Config (StoreClocks (..), StoreConfig (..))
import Haskoin.Store.Manager.Files (blockModeOf)
import Haskoin.Store.Node.Link (NodeLink (..), chainWork)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Prepare (creatingDatabase, databaseFolder)
import Haskoin.Store.Settled.Build.Machine (roomForFolder)
import Haskoin.Store.Startup (StartupError (..))
import NQE (Publisher, publish, withPublisher)

-- | What every key of the fleet in Redis starts with. The number is that of
-- the way the fleet keeps its state: stores that keep it in another way
-- have another number, and so are a fleet of their own on the same Redis,
-- where sharing keys would have each misread what the other wrote.
cachePrefix :: Network n -> ByteString
cachePrefix net = "hs3:" <> C.pack net.name <> ":"

-- | The store as a member of its fleet, on the Redis that
-- 'Haskoin.Store.Startup.connectRedis' connected and checked ('Nothing'
-- only without one, in tests): under a name of its own, with the lease of
-- its clocks (the @clocks@ of its configuration) and views of its last six
-- blocks. The node's best block is the one that the follower last heard
-- (@heard@): the member asks the node nothing on a clock.
--
-- Why what the member says of the node is never wrong, though its turn
-- asks the node nothing:
--
-- * The follower's thread alone writes the node's best block, at each
--   walk, and every move of the node's chain wakes a walk
--   (@docs\/node.md@), forced ones (@invalidateblock@) and a node's
--   initial download included. The walk hears the new best block before
--   it takes a block back or in, and each of those wakes a turn
--   ('Haskoin.Store.Fleet.Member.noteBest').
-- * The member reads that block and the state of the link in one
--   transaction. While the link's RPC or its subscription is down, the
--   member gives 'Nothing' for every block, remembered or not: a store
--   whose node is down does not vote.
-- * At a new session of the link, until its walk hears the node, the
--   block is the one that the node last said: as an answer that the node
--   changed right after it gave it. A node that hangs, with the link still
--   up, leaves the store voting with its last best block until a call
--   fails ('Haskoin.Store.Node.Link.nodeAsked'): lower than the truth,
--   never wrong.
-- * The height and work of a block are fixed by its hash, which fixes its
--   parents: remembering them is never wrong, whatever the node does
--   later ('remembering').
storeMember ::
  StoreConfig n ->
  NodeLink n ->
  STM (Maybe BlockHash) ->
  Maybe Redis.Connection ->
  DatabaseReader n ->
  IO (Maybe (Member n))
storeMember cfg lk heard redis db = case redis of
  Just conn -> do
    name <- randomNumber
    -- the store's newest block and its node's best, and a few before them
    -- in a reorganisation
    work <- remembering (depth + 2) (fmap (fmap held) . chainWork lk)
    Just
      <$> newMember
        MemberConfig
          { prefix = cachePrefix cfg.net,
            name,
            lease = cfg.clocks.lease,
            depth,
            xpubCache = cfg.xpubCache,
            stats = cfg.stats,
            note,
            -- a node that is down or does not answer gives nothing: the
            -- store does not vote, and the keeper says no block, until it
            -- answers
            nodeWork = \h -> linked >>= \up -> if up then asked (work h) else return Nothing,
            nodeBest =
              atomically ((,) <$> linked' <*> heard) >>= \case
                (True, Just h) -> fmap (h,) <$> asked (work h)
                _ -> return Nothing
          }
        conn
        db
  -- without Redis the store syncs blocks, but is unhealthy and answers 503
  Nothing -> return Nothing
  where
    depth = 6
    note level = logAt level (withSource "Fleet" cfg.logger)
    held (height, work) = Held {height, work}
    linked = atomically linked'
    linked' = (&&) <$> readTVar lk.rpcUp <*> readTVar lk.zmqUp
    asked :: IO (Maybe a) -> IO (Maybe a)
    asked ask =
      tryAny ask >>= \case
        Right r -> return r
        Left e -> Nothing <$ note LevelDebug ("The node did not say the work of a block: " <> T.pack (show e))

-- | Remember the answers of a question whose answer never changes once
-- given, as the height and work of a block, fixed by its hash: the last
-- answers given, at most so many, the newest kept. Only answers are
-- remembered. 'Nothing' and a failure are asked again the next time: a
-- block that the node lacks may come later, and a node that was replaced
-- may lack one that it had.
--
-- Threads may ask at once: each change of what is kept is one atomic
-- step, and two that asked the same block keep one answer of it, the
-- same.
remembering :: (Eq k) => Int -> (k -> IO (Maybe v)) -> IO (k -> IO (Maybe v))
remembering n ask = do
  kept <- newIORef []
  let keep k v = atomicModifyIORef' kept (\xs -> (take n ((k, v) : filter ((/= k) . fst) xs), ()))
  return $ \k ->
    lookup k <$> readIORef kept >>= \case
      Just v -> Just v <$ keep k v
      Nothing -> ask k >>= mapM (\v -> v <$ keep k v)

-- | Take the store's turns as a member of its fleet while an action runs,
-- if it is one: every two seconds, and whenever the best block changes
-- ('memberLoop'); and keep its view of the pool in memory meanwhile
-- ('memberListen').
withStoreFleet :: (KnownNetwork n) => Maybe (Member n) -> IO a -> IO a
withStoreFleet Nothing action = action
withStoreFleet (Just member) action =
  withAsync (memberLoop member) $ \a ->
    withAsync (memberListen member) $ \b -> link a >> link b >> action

-- | Run an action with the events that the store tells its clients: those
-- of the fleet, which a thread reads from Redis for as long as the action
-- runs. Without a fleet, in tests, those that the follower publishes.
withFleetEvents ::
  Publisher StoreEvent ->
  Maybe (Member n) ->
  (Publisher StoreEvent -> IO a) ->
  IO a
withFleetEvents pub Nothing action = action pub
withFleetEvents _ (Just member) action =
  withPublisher $ \shared ->
    withAsync (memberEvents member False (tell shared)) $ \a -> link a >> action shared
  where
    tell shared _ event = forM_ (told event) (`publish` shared)
    told = \case
      FleetBlock h -> StoreBestBlock <$> hash h
      FleetEntered h -> StoreMempoolNew <$> hash h
      FleetLeft h -> StoreMempoolDelete <$> hash h
    hash :: (Serial x) => ByteString -> Maybe x
    hash = either (const Nothing) Just . decode

-- | Open the database described by the configuration, check its version
-- ("Haskoin.Store.Database.Version"), check that it names places in the
-- node's folder that this start reads
-- ("Haskoin.Store.Database.BlockIndex"), open that folder for reading, and
-- run an action with the reader. A database of another version, or of
-- another folder, is refused before the node's folder is opened, and is
-- left as it was: one of RocksDB too, which has no manifest, and would
-- otherwise get one beside its files.
connectDB ::
  StoreConfig n ->
  SharedFolder ->
  (DatabaseReader n -> IO a) ->
  IO a
connectDB cfg files f = do
  stats <- mapM createDataMetrics cfg.stats
  versionStep False <$> storedVersion database >>= \case
    KeepDatabase -> return ()
    RefuseDatabase v -> refuse (versionRefusal False v)
    ReplaceDatabase v -> refuse (versionRefusal False v)
  -- a folder that is made here carries the marker of a database being made
  -- until it is open ('creatingDatabase')
  let opened run =
        withStoreReader
          cfg.net
          (cfg.net.chain == BitcoinCash)
          cfg.gap
          database
          FolderOptions
            { keep = fromIntegral cfg.keep,
              foldEvery = storeOptions.foldEvery,
              joinAbove = storeOptions.joinAbove
            }
          stats
          $ \db -> keepingLayer (withSource "Database" cfg.logger) database (readerFolder db) (run db)
  creatingDatabase cfg.folder opened $ \db0 -> do
    let db = db0 {maxAddrs = cfg.maxAddresses}
    checkSlots db >>= either refuse return
    withBlockFiles db f
  where
    database = databaseFolder cfg.folder
    -- a fault of the start, which the program reports in words
    refuse :: String -> IO x
    refuse = throwIO . StartupError . T.pack
    -- the mode first: a database whose places are of another folder is
    -- refused before any folder is opened
    withBlockFiles db g = do
      handle (\(m :: ModeChanged) -> refuse (displayException m)) $
        settleBlockMode (logAt LevelInfo (withSource "Database" cfg.logger)) db (blockModeOf files)
      -- read where they are, and never written; the reader keeps each
      -- file open, and the limit of open files must hold them all
      bracket
        (openNodeReader cfg.net files.blocks >>= either throwIO return >>= roomChecked)
        closeBlockReader
        (\r -> g db {blockFiles = Just r})
    roomChecked r = roomForFolder r >>= maybe (pure r) refuse
