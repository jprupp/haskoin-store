-- |
-- Module      : Haskoin.Store.Follower
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The block store of a store that follows a node (@--node-rpc@ with
-- @--node-zmq@): it takes the blocks of the node's best chain into the
-- database, and takes back those that the node left, when an event says
-- that the node may have moved.
--
-- = What wakes it
--
-- Nothing on a clock. The follower walks the node's chain
-- ("Haskoin.Store.Follow") when it is woken ('followerWakeSTM'), by:
--
-- 1. the link coming up, for a session of its own: the subscription is
--    made, and the node may have moved while nobody listened
--    ("Haskoin.Store.Node.Link");
-- 2. @hashblock@: the node has a new best block. Both nodes publish it
--    only for the new tip, once for a whole reorganisation, and not
--    during their initial download;
-- 3. a counter of ZeroMQ that skipped: a @hashblock@ may be lost;
-- 4. a block connected or disconnected on @sequence@, which Bitcoin Core
--    alone publishes: a node told to forget blocks (@invalidateblock@,
--    @parkblock@) publishes no @hashblock@, since no block becomes its
--    tip;
-- 5. a transaction that the store has in a block, published as one that
--    the node takes: the node disconnected that block. A node publishes
--    every transaction of a block that it disconnects, the coinbase too,
--    and this is how a forced disconnect is heard on Bitcoin Cash Node;
-- 6. a probe of @\/health@ that finds another best block than the one
--    that the follower knows: how a store follows a node that is in its
--    initial download, and publishes nothing;
-- 7. the end of its own walk: 'Haskoin.Store.Follow.walk' asks the node
--    again after each round that took a block in or back.
--
-- Wakes that come while it walks are one: the walk that follows asks the
-- node anew, and sees all that they would.
--
-- = Where the blocks go
--
-- Each block comes from @getblock HASH 0@ and goes through the importer
-- ("Haskoin.Store.BlockStore.Import"), which writes it to the store's own
-- block files as every block ('Haskoin.Store.Logic.importBlock'). It is
-- not validated: the node is its judge. A block taken back needs nothing
-- of the node ('Haskoin.Store.Logic.revertBlock').
--
-- = What stops it
--
-- These stop the following, log an error, and fail @\/health@, by the
-- @consensus@ section that a refused block fails it with
-- ('followerConsensus'):
--
-- * the node's best chain leaves the settled block;
-- * the node gives bytes that do not hash to the block asked for;
-- * the node is on another network, or pruned (found by the session of
--   the link, 'followerRefuse');
-- * an import fails, as when the store lacks a coin that the block spends:
--   the store's coins are not the node's chain, and only a bootstrap
--   mends them. This one is for good, until the store is started again.
--
-- A node that cannot be followed is not walked at all until the next
-- session of the link finds it right ('followerAccept'). A problem of the
-- walk is looked at again at the next event, and clears when the node is
-- right again.
module Haskoin.Store.Follower
  ( FollowerConfig (..),
    Follower (..),
    Stopped (..),
    StopKind (..),
    withFollower,
    followerWakeSTM,
    followerRefuse,
    followerAccept,
    followerConsensus,
    followerSynced,
    followerBehind,
    followerReverted,
    followerChainView,
  )
where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    check,
    modifyTVar',
    newTVarIO,
    readTVar,
    readTVarIO,
    writeTVar,
  )
import Control.Exception (Exception, SomeException, fromException, throwIO)
import Control.Monad (forever, unless, when)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (listToMaybe)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Time.Clock (UTCTime, getCurrentTime)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    BlockNode (..),
    blockHashToHex,
    headerHash,
    headerWork,
    medianTime,
  )
import Haskoin.Store.BlockStore.Import
  ( Importer (..),
    ImporterConfig (..),
    blockText,
    foldIfDue,
    newImporter,
    runImport,
    runImportNotify,
    setStoreHeight,
    startImporter,
    stopImporter,
    withBlockTiming,
  )
import Haskoin.Store.ChainView (ChainHeader (..), ChainView (..))
import Haskoin.Store.Common (StoreEvent (..))
import Haskoin.Store.Data (BlockData (..), ConsensusHealth (..), RefusalHealth (..), UnixTime)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader)
import Haskoin.Store.Database.Types (SettledVal (..))
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Follow (Outcome (..), Problem, Tip (..), Walk (..), describeProblem, walk)
import Haskoin.Store.Follow qualified as Follow
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Logic (ImportException, importBlock, revertBlock)
import Haskoin.Store.Node.Link (NodeLink, bestSeen, blockOf, hashesAt, headerAt, seenOf)
import NQE (publish)

-- | What the follower needs.
data FollowerConfig = FollowerConfig
  { importer :: !ImporterConfig,
    link :: !NodeLink,
    -- | the most blocks taken in to a round of the walk
    batch :: !Int,
    logger :: !Logger
  }

-- | Why the follower stopped.
data Stopped = Stopped
  { -- | the block concerned, and its height
    hash :: !BlockHash,
    height :: !BlockHeight,
    reason :: !Text,
    time :: !UTCTime,
    -- | what it takes to go on
    kind :: !StopKind
  }

-- | What it takes for the follower to go on after it stopped.
data StopKind
  = -- | a walk that finds the node right again
    Walked
  | -- | a session of the link that finds the node one that can be
    -- followed ('followerAccept'): until then the follower does not walk
    Unfollowable
  | -- | nothing: it is for good, until the store is started again
    Lasting
  deriving (Eq)

-- | The follower of a running store.
data Follower = Follower
  { config :: !FollowerConfig,
    importer :: !Importer,
    -- | whether an event came that the follower has not walked for
    wake :: !(TVar Bool),
    -- | the node's best block as the follower last heard it; 'Nothing'
    -- until it first asked
    nodeBest :: !(TVar (Maybe ChainHeader)),
    -- | why it stopped, if it did
    stopped :: !(TVar (Maybe Stopped)),
    -- | how many blocks it took back since it was last in sync
    reverts :: !(TVar Int),
    -- | the best block of the database when 'followerReverted' was last
    -- asked
    lastBest :: !(IORef (Maybe BlockHash))
  }

-- | An import that failed: the walk stops, for good.
newtype ImportFailed = ImportFailed ImportException
  deriving (Show)

instance Exception ImportFailed

-- | Run the follower while an action runs. It makes the database ready
-- first ('Haskoin.Store.BlockStore.Import.startImporter'), and walks for
-- the first time when it is first woken.
withFollower :: FollowerConfig -> (Follower -> IO a) -> IO a
withFollower config action = do
  importer <- newImporter config.importer 0 0
  wake <- newTVarIO False
  nodeBest <- newTVarIO Nothing
  stopped <- newTVarIO Nothing
  reverts <- newTVarIO 0
  lastBest <- newIORef Nothing
  let self = Follower {config, importer, wake, nodeBest, stopped, reverts, lastBest}
  startImporter importer
  withAsync (forever (awaitWake self >> follow self)) $ \a ->
    link a >> action self `finallyIO` stopImporter importer
  where
    finallyIO act after = do
      r <- tryAny act
      _ <- after
      either throwIO return r

-- | Wake the follower: the node may have moved.
followerWakeSTM :: Follower -> STM ()
followerWakeSTM self = writeTVar self.wake True

awaitWake :: Follower -> IO ()
awaitWake self = atomically (readTVar self.wake >>= check >> writeTVar self.wake False)

say :: Follower -> LogLevel -> Text -> IO ()
say self level = logAt level self.config.logger

-- | One walk, and what came of it.
follow :: Follower -> IO ()
follow self =
  readTVarIO self.stopped >>= \case
    Just s | s.kind /= Walked -> return ()
    _ ->
      tryAny (walk self.config.batch (walking self)) >>= \case
        Right (Followed back on) -> do
          atomically (writeTVar self.reverts 0)
          clear
          when (back > 0 || on > 1) . say self LevelInfo . cs . unwords $
            ["Following the node: took", show back, "blocks back and", show on, "in"]
          setStoreHeight self.importer
        Right (Refused p) -> refuse p
        Left e
          | Just (ImportFailed why) <- fromException e -> lasting why
          | otherwise ->
              say self LevelWarn $
                "Could not follow the node, and will at the next event: " <> cs (show (e :: SomeException))
  where
    clear =
      readTVarIO self.stopped >>= \case
        Just s | s.kind == Walked -> do
          atomically (writeTVar self.stopped Nothing)
          say self LevelWarn "The node can be followed again: following it"
        _ -> return ()
    refuse p = do
      let (h, height) = problemBlock p
      stopWith self Walked h height (describeProblem p)
    lasting why = do
      tip <- storeTip self
      stopWith self Lasting tip.hash tip.height . cs . unwords $
        [ "An import failed:",
          show why <> ".",
          "The coins of the store are not those of the node's chain, and only a new bootstrap mends them.",
          "The store follows the node no more, and goes on answering from its own chain."
        ]

-- | The block that a problem is about, for @\/health@.
problemBlock :: Problem -> (BlockHash, BlockHeight)
problemBlock = \case
  Follow.LeavesSettled _ best height -> (best, height)
  Follow.WrongBytes asked height _ -> (asked, height)

-- | Stop following, and say why, once for each new reason.
stopWith :: Follower -> StopKind -> BlockHash -> BlockHeight -> Text -> IO ()
stopWith self kind h height reason = do
  now <- getCurrentTime
  was <- readTVarIO self.stopped
  atomically (writeTVar self.stopped (Just Stopped {hash = h, height, reason, time = now, kind}))
  unless (fmap (.reason) was == Just reason) $ say self LevelError reason

-- | The session of the link found that the node cannot be followed (on
-- another network, or pruned): the follower stops, with the node's best
-- block and its height, and walks no more until 'followerAccept'.
followerRefuse :: Follower -> BlockHash -> BlockHeight -> Text -> IO ()
followerRefuse self = stopWith self Unfollowable

-- | The session of the link found that the node can be followed: a stop
-- of 'followerRefuse' clears. A stop for good does not, and one of the
-- walk clears when a walk finds the node right.
followerAccept :: Follower -> IO ()
followerAccept self =
  readTVarIO self.stopped >>= \case
    Just s | s.kind == Unfollowable -> do
      atomically (writeTVar self.stopped Nothing)
      say self LevelWarn "The node can be followed: following it"
    _ -> return ()

-- | The @consensus@ section of @\/health@ in this mode: not sound while the
-- follower is stopped, with why.
followerConsensus :: Follower -> STM ConsensusHealth
followerConsensus self =
  readTVar self.stopped >>= \case
    Nothing -> return ConsensusHealth {sound = True, lastRefusal = Nothing}
    Just s ->
      return
        ConsensusHealth
          { sound = False,
            lastRefusal = Just RefusalHealth {hash = s.hash, height = s.height, reason = s.reason, time = s.time}
          }

-- | Whether the best block of the database is the node's best block, as
-- the follower last heard it: never before it first asked the node.
followerSynced :: Follower -> IO Bool
followerSynced self = do
  best <- Q.getBestBlock self.importer.config.db
  node <- readTVarIO self.nodeBest
  return $ case (best, node) of
    (Just b, Just n) -> b == headerHash n.header
    _ -> False

-- | How many blocks the store has to take back and in to have the node's
-- best block: those that it took back since it was last in sync, and
-- those that it lacks up to the height of the node's best block.
followerBehind :: Follower -> IO Int
followerBehind self = do
  back <- readTVarIO self.reverts
  tip <- storeTip self
  node <- readTVarIO self.nodeBest
  let ahead = maybe 0 (\n -> max 0 (fromIntegral n.height - fromIntegral tip.height)) node
  return (back + ahead)

-- | Whether the store took back a block since this was last asked: the
-- best block of the database then is no block of its chain now. A block
-- taken back is kept, and marked as off the chain ('main').
followerReverted :: Follower -> IO Bool
followerReverted self = do
  let db = self.importer.config.db
  best <- Q.getBestBlock db
  was <- readIORef self.lastBest
  writeIORef self.lastBest best
  case (was, best) of
    (Just old, Just new)
      | old /= new -> maybe True (not . (.main)) <$> Q.getBlock db old
    _ -> return False

-- | The tip of the store.
storeTip :: Follower -> IO Tip
storeTip self = do
  let db = self.importer.config.db
  Q.getBestBlock db >>= \case
    Nothing -> throwIO (userError "The database of the store has no best block")
    Just h ->
      Q.getBlock db h >>= \case
        Nothing -> throwIO (userError ("The database of the store lacks its best block " <> cs (blockHashToHex h)))
        Just bd -> return Tip {hash = h, height = bd.height}

-- | The walk, on the node through the link and on the database.
walking :: Follower -> Walk IO Block
walking self =
  Walk
    { tip = storeTip self,
      settled = fmap (\s -> Tip {hash = s.hash, height = s.height}) <$> Q.getSettled db,
      best = do
        seen <- bestSeen lk
        known <- readTVarIO self.nodeBest
        unless (fmap (headerHash . (.header)) known == Just seen.hash) $
          headerAt lk seen.hash
            >>= mapM_ (\h -> atomically (writeTVar self.nodeBest (Just (ChainHeader h seen.height))))
        return seen,
      seen = seenOf lk,
      hashesAt = hashesAt lk,
      block = blockOf lk,
      headerOf = (.header),
      revert = \h -> do
        say self LevelWarn ("Taking back block " <> blockHashToHex h <> ": the node left it")
        runImport self.importer net (`revertBlock` h) >>= \case
          Left e -> throwIO (ImportFailed e)
          Right () -> do
            atomically (modifyTVar' self.reverts (+ 1))
            -- as after an import: the member first, then whoever listens
            Q.getBestBlock db >>= mapM_ (\b -> cfg.onBest b >> publish (StoreBestBlock b) cfg.pub),
      import' = \t blk -> do
        parent <-
          Q.getBlock db t.hash >>= \case
            Just bd -> return bd
            Nothing -> throwIO (userError ("The database lacks block " <> cs (blockHashToHex t.hash)))
        let h = headerHash blk.header
            -- the import reads the header, the height and the work of
            -- the node; the skip is of the header chain of haskoin-node,
            -- which the store does not keep, and nothing reads it
            node =
              BlockNode
                { header = blk.header,
                  height = t.height + 1,
                  work = parent.work + headerWork blk.header,
                  skip = t.hash
                }
        r <- withBlockTiming self.importer (runImportNotify self.importer (Just h) (\wr -> importBlock wr blk node))
        case r of
          Left e -> throwIO (ImportFailed e)
          Right _ -> do
            say self LevelInfo ("Best block: " <> blockText node (Just blk))
            foldIfDue self.importer
    }
  where
    lk = self.config.link
    cfg = self.importer.config
    db = cfg.db
    net = cfg.net

-- | The chain as its readers see it, in this mode: the best block is the
-- node's, as the follower last heard it, or the store's own before it
-- first asked; a header at a height and the searches by time are of the
-- store's own chain, in its database.
--
-- The searches halve on the heights of the store's chain as those of
-- haskoin-core halve on the header chain (@binSearch@ of
-- "Haskoin.Block.Headers"): the times of blocks are not in order, so a
-- search finds a block of the right time, not always the first one.
followerChainView :: DatabaseReader -> Follower -> ChainView
followerChainView db self =
  ChainView
    { best =
        readTVarIO self.nodeBest >>= \case
          Just n -> return n
          Nothing -> headerOf <$> ownBest,
      ancestor = \height tip ->
        if height > tip.height
          then return (Right Nothing)
          else
            mainAt height >>= \case
              Just bd -> return (Right (Just (headerOf bd)))
              Nothing -> return (Left ("the store does not have a block at height " <> show height <> " yet")),
      firstAtOrAfter = \q -> fmap hashOf <$> search False (byTime q),
      lastAtOrBefore = \q -> fmap hashOf <$> search True (byTime q),
      firstMtpAtOrAfter = \q -> fmap (fmap hashOf) <$> searchEither False (byMtp q)
    }
  where
    headerOf bd = ChainHeader {header = bd.header, height = bd.height}
    hashOf bd = headerHash bd.header
    ownBest =
      Q.getBestBlock db >>= \case
        Just h -> Q.getBlock db h >>= maybe (throwIO (userError "The store lacks its best block")) return
        Nothing -> throwIO (userError "The database of the store has no best block")
    mainAt height = do
      hs <- Q.getBlocksAtHeight db height
      bds <- mapM (Q.getBlock db) hs
      return (listToMaybe [bd | Just bd <- bds, bd.main])
    byTime :: UnixTime -> BlockData -> IO (Either () Ordering)
    byTime q bd = return (Right (fromIntegral bd.header.timestamp `compare` q))
    byMtp :: UnixTime -> BlockData -> IO (Either String Ordering)
    byMtp q bd = do
      parents <- mapM mainAt [bd.height - min bd.height 10 .. bd.height]
      case sequence parents of
        Just (p : ps) -> return (Right (fromIntegral (medianTime (fmap (.header.timestamp) (p :| ps))) `compare` q))
        _ -> return (Left ("the store lacks a block of the eleven up to height " <> show bd.height))
    search top f = either (\() -> Nothing) id <$> searchEither top f
    searchEither :: Bool -> (BlockData -> IO (Either e Ordering)) -> IO (Either e (Maybe BlockData))
    searchEither top f = do
      a <- mainAt 0
      b <- ownBest
      case a of
        Nothing -> return (Right Nothing)
        Just a' -> go a' b
      where
        go a b = do
          m <- mainAt (a.height + (b.height - a.height) `div` 2)
          case m of
            Nothing -> return (Right Nothing)
            Just m' ->
              f a >>= either (return . Left) (\a' ->
                f b >>= either (return . Left) (\b' ->
                  f m' >>= either (return . Left) (\mo -> r (a, a') (b, b') (m', mo))))
        r (a, a') (b, b') (m, m')
          | if top then a' == GT else b' == LT = return (Right Nothing)
          | not top && a' /= LT = return (Right (Just a))
          | top && b' /= GT = return (Right (Just b))
          | b.height - a.height <= 1 = return (Right (Just (if top then a else b)))
          | a' /= GT && m' /= LT = go a m
          | m' /= GT && b' /= LT = go m b
          | otherwise = return (Right Nothing)
