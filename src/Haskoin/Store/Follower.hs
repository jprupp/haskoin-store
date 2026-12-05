-- |
-- Module      : Haskoin.Store.Follower
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The block store of a store that follows a node, by its RPC and its
-- ZeroMQ sockets ("Haskoin.Store.Start"): it takes the blocks of the node's best chain into the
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
-- = Where the blocks come from, and go
--
-- The store keeps no block files of its own (@docs\/shared-files.md@):
-- it reads each block where the node wrote it ("Haskoin.Store.Node.Shared"),
-- and the import records its places, block and undo record, in the same
-- batch ('Haskoin.Store.Logic.importBlockAt'): nothing is copied, and
-- nothing is written to the node's files. Before each walk
-- it updates its watch of the node's files, and at the first walk, after
-- each new session of the link, after the node started again, and when
-- the update found an answer that no longer holds, it checks the place
-- recorded of every block of its tip layer (@checkTipLayer@): a block
-- that moved is read at its new place and its places are mended, logged
-- as a warning; a block that the node no longer has is taken back by the
-- walk; a block that the node has and its files do not stops the store.
-- Settled blocks are never mended: their places are checked by the watch,
-- which fails for good if one moved. The fold takes only blocks whose
-- places the node flushed ('filesFoldable').
--
-- A block is not validated: the node is its judge. A block taken back
-- needs nothing of the node, nor of its files
-- ('Haskoin.Store.Logic.revertBlock').
--
-- = What stops it
--
-- These stop the following, log an error, and fail @\/health@: its @node@
-- section says @following@ false, and why in @stop@
-- ('Haskoin.Store.Data.NodeHealth'):
--
-- * the node's best chain leaves the settled block;
-- * the node gives bytes that do not hash to the block asked for, or its
--   files do not give a block that it has (a store that shares them);
-- * a block of the tip layer that the node has is not in its files;
-- * the node's files cannot be read (until a walk can read them), or
--   were replaced or cut under the store: a settled or durable block
--   moved, a file shrank, or the first block is another network's. These
--   are for good, until the store is started again with a new bootstrap;
-- * the node is on another network, or pruned (found by the session of
--   the link, 'followerRefuse');
-- * an import fails, as when the store lacks a coin that the block spends:
--   the store's coins are not the node's chain, and only a bootstrap
--   mends them. This one is for good, until the store is started again.
--
-- A node that cannot be followed is not walked at all until the next
-- session of the link finds it right ('followerAccept'). A problem of the
-- walk is looked at again at the first event after the node or its files
-- changed, or a new session of the link ('walkDue'), and
-- clears when the node is right again: a walk that would see the same
-- would only do the same work again.
module Haskoin.Store.Follower
  ( FollowerConfig (..),
    Follower (..),
    Stopped (..),
    StopKind (..),
    StopWitness (..),
    walkDue,
    withFollower,
    followerWakeSTM,
    followerRelinkedSTM,
    followerRelocate,
    filesStopKind,
    filesFoldable,
    filesFolded,
    followerRefuse,
    followerAccept,
    followerSynced,
    followerNodeBest,
    followerBehind,
    followerReverted,
    followerChainView,
    storeChainView,
    headerChainView,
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
    orElse,
    readTVar,
    readTVarIO,
    stateTVar,
    writeTVar,
  )
import Control.Exception (Exception (..), SomeException, fromException, onException, throwIO)
import Control.Monad (forM_, forever, unless, when)
import Data.Functor ((<&>))
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Maybe (listToMaybe)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Int (Int64)
import Data.Time.Clock (UTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    blockHashToHex,
    headerHash,
  )
import Haskoin.Store.BlockNode (BlockNode (..), headerWork)
import Haskoin.Store.BlockStore.Import
  ( Importer (..),
    ImporterConfig (..),
    blockText,
    foldIfDue,
    pendingDoneSTM,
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
import Haskoin.Store.Data (BlockData (..), UnixTime)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Settled (layeredHeader)
import Haskoin.Store.BlockFiles (readBlockBytes)
import Haskoin.Store.Database.BlockIndex (blockFileOps, getBlockFileVal)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (BlockFileVal (..), SettledVal (..))
import Haskoin.Store.Database.Writer (writeRaw)
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Follow (Outcome (..), Problem, Seen (..), Tip (..), Walk (..), describeProblem, walk)
import Haskoin.Store.Follow qualified as Follow
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Logic (ImportException, importBlockAt, revertBlock)
import Haskoin.Store.Node.Link (NodeLink, bestSeen, hashesAt, headerAt, seenOf)
import Haskoin.Store.Node.Shared
  ( Fetched (..),
    Recorded (..),
    Shared (..),
    SharedFailed (..),
    checkBytes,
    describeFetched,
    describePlaces,
    fetchBlock,
    FilesWitness,
    filesWitness,
    isDurable,
    refresh,
    settleWhere,
    checkRecorded,
    isChecked,
    markChecked,
    startsSeen,
  )
import Haskoin.Store.Node.Watch (Located (..), StampChange (..), WatchFailure (..))
import NQE (publish)

-- | What the follower needs.
data FollowerConfig = FollowerConfig
  { importer :: !ImporterConfig,
    link :: !NodeLink,
    -- | the watch of the node's block files, where the blocks come from
    shared :: !Shared,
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
    kind :: !StopKind,
    -- | for a stop of kind 'Walked': the node and its files as they were
    -- when the walk that stopped began. The follower walks again only
    -- once they changed, or at a new session of the link ('walkDue')
    waits :: !(Maybe StopWitness)
  }

-- | What can change the outcome of a walk that stopped: the node's best
-- block, and its files ('Haskoin.Store.Node.Shared.filesWitness'), each 'Nothing' if it could not
-- be read. The node's next block changes the first; a record written in
-- a file, a flush, a start of the node and a file written over in place
-- change the second. A walk that stopped and would see the same again
-- would only do the same work again, as the take-backs and the looks in
-- the files that lead to the stop, and stop again.
data StopWitness = StopWitness
  { best :: !(Maybe BlockHash),
    files :: !(Maybe FilesWitness)
  }
  deriving (Eq, Show)

-- | What it takes for the follower to go on after it stopped.
data StopKind
  = -- | a walk that finds the node right again, made at the first event
    -- after the node or its files changed ('waits'), or at a new session
    -- of the link
    Walked
  | -- | a session of the link that finds the node one that can be
    -- followed ('followerAccept'): until then the follower does not walk
    Unfollowable
  | -- | nothing: it is for good, until the store is started again
    Lasting
  deriving (Eq, Show)

-- | The follower of a running store.
data Follower = Follower
  { config :: !FollowerConfig,
    importer :: !Importer,
    -- | whether an event came that the follower has not walked for
    wake :: !(TVar Bool),
    -- | the node's best block as the follower last heard it; 'Nothing'
    -- until it first asked
    nodeBest :: !(TVar (Maybe ChainHeader)),
    -- | when, by the store's clock in seconds, the follower first heard of
    -- the block of 'nodeBest' ('followerNodeBest')
    nodeBestSeen :: !(TVar (Maybe Int64)),
    -- | why it stopped, if it did
    stopped :: !(TVar (Maybe Stopped)),
    -- | whether the next walk checks the places of the tip layer in the
    -- node's files first: at the start, and after each new session of the
    -- link (@checkTipLayer@)
    recheck :: !(TVar Bool),
    -- | whether a new session of the link began since the last walk: a
    -- stop of kind 'Walked' is walked again then, whatever changed
    relinked :: !(TVar Bool),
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

-- | A block of the tip layer, at this height, that the node's files do
-- not give right: why. The walk stops until a walk finds them right.
data FilesBroken = FilesBroken !BlockHash !BlockHeight !Text
  deriving (Show)

instance Exception FilesBroken

-- | Run the follower while an action runs. It makes the database ready
-- first ('Haskoin.Store.BlockStore.Import.startImporter'), and walks for
-- the first time when it is first woken.
withFollower :: FollowerConfig -> (Follower -> IO a) -> IO a
withFollower config action = do
  importer <- newImporter config.importer
  wake <- newTVarIO False
  nodeBest <- newTVarIO Nothing
  nodeBestSeen <- newTVarIO Nothing
  stopped <- newTVarIO Nothing
  recheck <- newTVarIO True
  relinked <- newTVarIO False
  reverts <- newTVarIO 0
  lastBest <- newIORef Nothing
  let self = Follower {config, importer, wake, nodeBest, nodeBestSeen, stopped, recheck, relinked, reverts, lastBest}
  startImporter importer
  withAsync (forever (awaitWork self)) $ \a ->
    link a >> action self `finallyIO` stopImporter importer
  where
    finallyIO act after = do
      r <- tryAny act
      _ <- after
      either throwIO return r

-- | Wake the follower: the node may have moved.
followerWakeSTM :: Follower -> STM ()
followerWakeSTM self = writeTVar self.wake True

-- | Wake the follower for a new session of the link: the node may have
-- started again, and a store that shares its files checks the places of
-- its tip layer at the walk (@checkTipLayer@).
followerRelinkedSTM :: Follower -> STM ()
followerRelinkedSTM self = writeTVar self.recheck True >> writeTVar self.relinked True >> followerWakeSTM self

-- | Where a block is now in the node's files, asked by a reader that found
-- other bytes at the places that the database recorded for it
-- ('Haskoin.Store.Database.Reader.relocate'): the block read and checked
-- where the watch finds it, or 'Nothing' if the files do not hold it, or
-- the watch failed. It wakes the follower to check its tip layer at once,
-- which writes the new places, so that the next read finds them; the
-- reader does not wait for that.
--
-- The node is asked first whether it has the block on its best chain:
-- one that it forgot when it started again, which the store has not taken
-- back yet, is not looked for. Its leftover may still be in the files,
-- after what the node has written again, and a look that found it would
-- tell the watch nothing true of where the node writes next
-- ('Haskoin.Store.Node.Watch.locate').
--
-- A block off the store's chain, which it took back, is not looked for:
-- the node wrote other blocks over it after a crash, and has it nowhere,
-- or has it again on its chain, where the store takes it in anew. So a
-- request for such a block costs one read of the database, and not a walk
-- of the node's files each time.
followerRelocate :: Follower -> Shared -> BlockHash -> IO (Maybe BlockFileVal)
followerRelocate self shared h =
  Q.getBlock self.importer.config.db h >>= \case
    Just bd | bd.main -> do
      atomically (followerRelinkedSTM self)
      say self LevelInfo $
        "The bytes at the places of block " <> blockHashToHex h <> " are not the block: looking for it"
      since <- startsSeen shared
      tryAny (seenOf self.config.link h) >>= \case
        Right (Just seen)
          | seen.onBest ->
              tryAny (fetchBlock shared since Nothing h) <&> \case
                Right (Fetched _ located) -> Just BlockFileVal {block = located.block, undo = located.undo}
                _ -> Nothing
        _ -> return Nothing
    _ -> return Nothing

-- | Wait for what there is to do, and do it: a walk when the follower was
-- woken, or the end of a fold or a join that ran beside it, which is
-- finished at once ('pendingDoneSTM'), and not at the next block.
awaitWork :: Follower -> IO ()
awaitWork self = do
  woken <-
    atomically $
      (readTVar self.wake >>= check >> writeTVar self.wake False >> return True)
        `orElse` (pendingDoneSTM self.importer >>= check >> return False)
  if woken then follow self else foldIfDue self.importer

say :: Follower -> LogLevel -> Text -> IO ()
say self level = logAt level self.config.logger

-- | One walk, and what came of it. After a stop of kind 'Walked', only
-- once the node or its files changed since the walk that stopped began,
-- or a new session of the link began ('walkDue').
follow :: Follower -> IO ()
follow self = do
  stop <- readTVarIO self.stopped
  case stop of
    Just s | s.kind /= Walked -> return ()
    _ -> do
      relinked <- atomically (stateTVar self.relinked (,False))
      now <- witness self
      when (walkDue relinked (stop >>= (.waits)) now) (walkFrom now)
  where
    walkFrom now =
      tryAny (prepareFiles self >> startsSeen self.config.shared >>= walk self.config.batch . walking self) >>= \case
        Right (Followed back on) -> do
          atomically (writeTVar self.reverts 0)
          clear
          when (back > 0 || on > 1) . say self LevelInfo . cs . unwords $
            ["Following the node: took", show back, "blocks back and", show on, "in"]
          setStoreHeight self.importer
        Right (Refused p) -> refuse now p
        Left e
          | Just (ImportFailed why) <- fromException e -> lasting why
          | Just (SharedFailed failure) <- fromException e -> filesFailed now failure
          | Just (FilesBroken h height why) <- fromException e -> stopWith self Walked (Just now) h height why
          | otherwise ->
              say self LevelWarn $
                "Could not follow the node, and will at the next event: " <> cs (show (e :: SomeException))
    clear =
      readTVarIO self.stopped >>= \case
        Just s | s.kind == Walked -> do
          atomically (writeTVar self.stopped Nothing)
          say self LevelWarn "The node can be followed again: following it"
        _ -> return ()
    refuse now p = do
      let (h, height) = problemBlock p
      stopWith self Walked (Just now) h height (describeProblem p)
    filesFailed now failure = do
      tip <- storeTip self
      let reason = cs (displayException (SharedFailed failure))
      if filesStopKind failure == Lasting
        then
          stopWith self Lasting Nothing tip.hash tip.height . cs . unwords $
            [cs reason, "The store follows the node no more, and goes on answering from its own chain."]
        else stopWith self Walked (Just now) tip.hash tip.height reason

    lasting why = do
      tip <- storeTip self
      stopWith self Lasting Nothing tip.hash tip.height . cs . unwords $
        [ "An import failed:",
          show why <> ".",
          "The coins of the store are not those of the node's chain, and only a new bootstrap mends them.",
          "The store follows the node no more, and goes on answering from its own chain."
        ]

-- | Whether a walk is due: always, but after a stop of kind 'Walked',
-- which waits on what its walk saw, only once the node or its files
-- changed since, or at a new session of the link.
walkDue :: Bool -> Maybe StopWitness -> StopWitness -> Bool
walkDue relinked waits now = relinked || maybe True (/= now) waits

-- | What the node and its files are now, for 'walkDue'.
witness :: Follower -> IO StopWitness
witness self = do
  best <- either (const Nothing) (Just . (.hash)) <$> tryAny (bestSeen self.config.link)
  files <- either (const Nothing) id <$> tryAny (filesWitness self.config.shared)
  return StopWitness {best, files}

-- | The block that a problem is about, for @\/health@.
problemBlock :: Problem -> (BlockHash, BlockHeight)
problemBlock = \case
  Follow.LeavesSettled _ best height -> (best, height)
  Follow.WrongBytes asked height _ -> (asked, height)
  Follow.FilesWrong asked height _ -> (asked, height)

-- | What it takes to go on after the watch of the node's files failed: a
-- folder that was replaced or cut is for good, since only a new bootstrap
-- mends what the store recorded of it (a settled or durable block that
-- moved, a file shorter than its durable records, another first block); a
-- read that the system refused is looked at again at the next walk.
filesStopKind :: WatchFailure -> StopKind
filesStopKind = \case
  NodeUnreadable _ -> Walked
  IndexUnreadable _ _ -> Walked
  GenesisDiffers _ _ -> Lasting
  SettledMoved _ _ -> Lasting
  DurableMoved _ _ -> Lasting
  FileShrank {} -> Lasting

-- | Before a walk: the update of the watch of the node's files, and the
-- check of the tip layer when it is due. A check that fails is due again
-- at the next walk.
prepareFiles :: Follower -> IO ()
prepareFiles self = do
  let shared = self.config.shared
  change <- refresh shared
  again <- atomically (stateTVar self.recheck (,False))
  checked <- isChecked shared
  when (again || not checked) $ do
    when (change == Reopened) $
      say self LevelWarn "The node started again: checking where its files hold the blocks of the tip layer"
    checkTipLayer self shared `onException` atomically (writeTVar self.recheck True)

-- | The places recorded for each block of the tip layer, against where the
-- node's files hold it now. The watch holds no answer for a block that a
-- past run of the store took in, nor for one of a past instance of the
-- node, so this also gives each its answer of this instance, which a
-- later flush of the node makes durable.
--
-- * Where the files hold it, nothing changes.
-- * Somewhere else, the block is read at its new place, and its places
--   are written over the old ones, with a warning: after the node starts
--   again, it writes again the blocks that it had not flushed, at other
--   places. The block's transactions do not change: what the database
--   holds of them is within the block, not of a file.
-- * Nowhere: its files are not right, and the walk stops (@FilesBroken@).
--
-- Only the blocks that the node has on its best chain are looked for, as
-- the node says in one batch (@hashesAt@) asked after the update. The
-- others the walk takes back, which reads nothing of the files: a block
-- that the node forgot when it started again may still have a leftover
-- in the files, after what the node has written again, and a look that
-- found it would tell the watch nothing true of where the node writes
-- next ('Haskoin.Store.Node.Watch.locate').
--
-- A settled block is not looked at: the watch checks those, and fails
-- for good if one moved.
checkTipLayer :: Follower -> Shared -> IO ()
checkTipLayer self shared = do
  since <- startsSeen shared
  tip <- storeTip self
  from <- maybe 0 ((+ 1) . (.height)) <$> Q.getSettled db
  held <- hashesAt self.config.link [from .. tip.height]
  forM_ (zip [from .. tip.height] (map Just held <> repeat Nothing)) $ \(height, nodes) ->
    mainAt height >>= \case
      Nothing -> throwIO (FilesBroken tip.hash tip.height (lacks height))
      Just h | nodes /= Just h -> return ()
      Just h -> do
        recorded <- getBlockFileVal db h
        checkRecorded shared since h recorded >>= \case
          Holds -> return ()
          Unrecorded located -> mend h height located $ \placed ->
            say self LevelInfo . cs . unwords $
              [ "Block",
                cs (blockHashToHex h),
                "at height",
                show height,
                "is at",
                placed <> ": its places are recorded."
              ]
          -- the same undo data at another place: nothing to say
          Twin _ located -> mend h height located (const (return ()))
          Moved was located -> mend h height located $ \placed ->
            say self LevelWarn . cs . unwords $
              [ "Block",
                cs (blockHashToHex h),
                "at height",
                show height,
                "moved in the node's files: it was recorded at",
                describePlaces was.block was.undo <> ",",
                "and is at",
                placed <> ".",
                "Its places are mended."
              ]
          Lost notYet -> throwIO (FilesBroken h height (describeFetched h (NotInFiles notYet)))
  markChecked shared since
  where
    db = self.importer.config.db
    net = self.importer.config.net
    lacks height = "The database of the store lacks the block of its chain at height " <> cs (show height)
    mainAt height = do
      hs <- Q.getBlocksAtHeight db height
      bds <- mapM (\h -> fmap (h,) <$> Q.getBlock db h) hs
      return (listToMaybe [h | Just (h, bd) <- bds, bd.main])
    -- the bytes checked, the places written, and the log told where
    mend h height located tell = do
      bytes <- readBlockBytes shared.reader located.block
      case checkBytes h bytes of
        Right _ -> return ()
        Left what -> throwIO (FilesBroken h height (describeFetched h (OtherBytes located.block what)))
      let val = BlockFileVal {block = located.block, undo = located.undo}
      runImport self.importer net (\wr -> writeRaw wr (blockFileOps db.db h val)) >>= \case
        Left e -> throwIO (ImportFailed e)
        Right () -> tell (describePlaces located.block located.undo)

-- | Whether the blocks of the store's chain above a fold height, up to
-- another, may be folded, for a store that shares its node's files: only
-- when the node flushed the places of each, and never writes over them
-- (@docs\/shared-files.md@). The reason of the wait otherwise.
filesFoldable :: DatabaseReader -> Shared -> BlockHeight -> BlockHeight -> IO (Maybe Text)
filesFoldable db shared from to =
  isChecked shared >>= \case
    False -> return (Just "the places of the tip layer are not checked yet since the node or the store started")
    True -> go (from + 1)
  where
    -- the first block that waits: the next ones wait too, and are not read
    go height
      | height > to = return Nothing
      | otherwise =
          main' height >>= \case
            Nothing -> return (Just "the database lacks a block of its chain below that height")
            Just h ->
              getBlockFileVal db h >>= \case
                Nothing -> return (Just ("the database has no places for block " <> blockHashToHex h))
                Just val ->
                  isDurable shared val >>= \case
                    True -> go (height + 1)
                    False ->
                      return . Just . T.unwords $
                        [ "block",
                          blockHashToHex h,
                          "is at places of the node's files that the node has not flushed yet;",
                          "the fold goes on after the node's next flush"
                        ]
    main' height = do
      hs <- Q.getBlocksAtHeight db height
      bds <- mapM (\h -> fmap (h,) <$> Q.getBlock db h) hs
      return (listToMaybe [h | Just (h, bd) <- bds, bd.main])

-- | After a fold up to a height, for a store that shares its node's
-- files: the watch forgets the blocks at or below it, which the settled
-- files now hold, and those that left the chain below it.
filesFolded :: DatabaseReader -> Shared -> BlockHeight -> BlockHeight -> IO ()
filesFolded db shared _ to =
  settleWhere shared (fmap (maybe False ((<= to) . (.height))) . Q.getBlock db)

-- | Stop following, and say why, once for each new reason; for a stop of
-- kind 'Walked', with what the walk that stopped saw when it began.
stopWith :: Follower -> StopKind -> Maybe StopWitness -> BlockHash -> BlockHeight -> Text -> IO ()
stopWith self kind waits h height reason = do
  now <- getCurrentTime
  was <- readTVarIO self.stopped
  atomically (writeTVar self.stopped (Just Stopped {hash = h, height, reason, time = now, kind, waits}))
  unless (fmap (.reason) was == Just reason) $ say self LevelError reason

-- | The session of the link found that the node cannot be followed (on
-- another network, or pruned): the follower stops, with the node's best
-- block and its height, and walks no more until 'followerAccept'.
followerRefuse :: Follower -> BlockHash -> BlockHeight -> Text -> IO ()
followerRefuse self = stopWith self Unfollowable Nothing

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

-- | Whether the best block of the database is the node's best block, as
-- the follower last heard it: never before it first asked the node.
followerSynced :: Follower -> IO Bool
followerSynced self = do
  best <- Q.getBestBlock self.importer.config.db
  node <- readTVarIO self.nodeBest
  return $ case (best, node) of
    (Just b, Just n) -> b == headerHash n.header
    _ -> False

-- | The node's best block as the follower last heard it, with when, by
-- the store's clock in seconds, it first heard of that block: 'Nothing'
-- until it has heard one since the store started. The health of the store
-- needs both: whether it knows how far behind it is at all, and an age of
-- the best block that counts from when the store learned of it if that is
-- earlier than the block's own time, which may be up to two hours ahead
-- of the clock ('Haskoin.Store.NodeHealth.headerSince').
followerNodeBest :: Follower -> STM (Maybe (ChainHeader, Int64))
followerNodeBest self = do
  best <- readTVar self.nodeBest
  seen <- readTVar self.nodeBestSeen
  return ((,) <$> best <*> seen)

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

-- | The walk, on the node through the link and on the database, from an
-- update of the watch that had seen this count of the node's starts: the
-- blocks that the walk reads are those that the node said after it were
-- on its best chain ('Haskoin.Store.Node.Shared.placeOf').
walking :: Follower -> Int -> Walk IO (Block, BlockFileVal)
walking self since =
  Walk
    { tip = storeTip self,
      settled = fmap (\s -> Tip {hash = s.hash, height = s.height}) <$> Q.getSettled db,
      best = do
        seen <- bestSeen lk
        known <- readTVarIO self.nodeBest
        unless (fmap (headerHash . (.header)) known == Just seen.hash) $
          headerAt lk seen.hash >>= mapM_ (heard seen.height)
        return seen,
      seen = seenOf lk,
      hashesAt = hashesAt lk,
      block = \h ->
        getBlockFileVal db h >>= \recorded -> fetchBlock self.config.shared since recorded h >>= \case
          Fetched blk located ->
            return (Right (Just (blk, BlockFileVal {block = located.block, undo = located.undo})))
          other -> return (Left (describeFetched h other)),
      headerOf = (.header) . fst,
      revert = \h -> do
        say self LevelWarn ("Taking back block " <> blockHashToHex h <> ": the node left it")
        runImport self.importer net (`revertBlock` h) >>= \case
          Left e -> throwIO (ImportFailed e)
          Right () -> do
            atomically (modifyTVar' self.reverts (+ 1))
            -- as after an import: the member first, then whoever listens
            Q.getBestBlock db >>= mapM_ (\b -> cfg.onBest b >> publish (StoreBestBlock b) cfg.pub),
      import' = \t (blk, places) -> do
        parent <-
          Q.getBlock db t.hash >>= \case
            Just bd -> return bd
            Nothing -> throwIO (userError ("The database lacks block " <> cs (blockHashToHex t.hash)))
        let h = headerHash blk.header
            node =
              BlockNode
                { header = blk.header,
                  height = t.height + 1,
                  work = parent.work + headerWork blk.header
                }
            -- the places in the node's files, in the batch of the import
            keep wr = importBlockAt wr blk node places
        r <- withBlockTiming self.importer (runImportNotify self.importer (Just h) keep)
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
    -- a new best block of the node, with when the store first heard of it
    heard height h = do
      now <- round <$> getPOSIXTime
      atomically $ do
        writeTVar self.nodeBest (Just (ChainHeader h height))
        writeTVar self.nodeBestSeen (Just now)

-- | The chain as its readers see it, in this mode: the best block is the
-- node's, as the follower last heard it, or the store's own before it
-- first asked; a header at a height and the searches by time are of the
-- store's own chain: its settled files up to the fold height, and its
-- database above ("Haskoin.Store.Database.Query.Settled").
--
-- The searches halve on the heights of the store's chain, as those of
-- haskoin-core 3 halved on its header chain (@binSearch@ of
-- @Haskoin.Block.Headers@, gone since haskoin-core 4): the times of blocks
-- are not in order, so a search finds a block of the right time, not
-- always the first one.
followerChainView :: DatabaseReader -> Follower -> ChainView
followerChainView db self = storeChainView db (readTVarIO self.nodeBest)

-- | A chain view over a database and whatever tells the node's best
-- header: the best header is what that action says, or the store's own
-- best block while it says nothing; a header at a height and the searches
-- by time are of the database and its settled files, as in
-- 'followerChainView', which is this with the follower's own variable of
-- the node's best header.
--
-- It is apart so that its other caller, the load test of the web server
-- (@bench\/Main.hs@), serves a database that it fills itself, with no
-- node and no follower, through the very readers of the chain that a
-- store runs in production.
storeChainView :: DatabaseReader -> IO (Maybe ChainHeader) -> ChainView
storeChainView db sourceBest = headerChainView best ownBest (layeredHeader db)
  where
    best =
      sourceBest >>= \case
        Just n -> return n
        Nothing -> ownBest
    ownBest =
      Q.getBestBlock db >>= \case
        Just h ->
          Q.getBlock db h >>= \case
            Just bd -> return (ChainHeader bd.header bd.height)
            Nothing -> throwIO (userError "The store lacks its best block")
        Nothing -> throwIO (userError "The database of the store has no best block")

-- | A chain view from its best header, the best header of the store's own
-- chain, where the searches end, and the header of that chain at a
-- height ('Haskoin.Store.Database.Query.Settled.layeredHeader' in a
-- store). The searches halve on heights and read nothing but headers:
-- each step of a search by median time past reads the eleven headers up
-- to each of three heights, which are in memory below the fold height.
--
-- It is apart from 'storeChainView' so that a test holds the searches to
-- what they gave when each step read whole blocks, on chains of any
-- times that it makes up.
headerChainView :: IO ChainHeader -> IO ChainHeader -> (BlockHeight -> IO (Maybe ChainHeader)) -> ChainView
headerChainView best top heightHeader =
  ChainView
    { best,
      ancestor = \height tip ->
        if height > tip.height
          then return (Right Nothing)
          else
            heightHeader height >>= \case
              Just found -> return (Right (Just found))
              Nothing -> return (Left ("the store does not have a block at height " <> show height <> " yet")),
      firstAtOrAfter = \q -> fmap hashOf <$> search False (byTime q),
      lastAtOrBefore = \q -> fmap hashOf <$> search True (byTime q),
      firstMtpAtOrAfter = \q -> fmap (fmap hashOf) <$> searchEither False (byMtp q)
    }
  where
    hashOf found = headerHash found.header
    byTime :: UnixTime -> ChainHeader -> IO (Either () Ordering)
    byTime q found = return (Right (fromIntegral found.header.timestamp `compare` q))
    byMtp :: UnixTime -> ChainHeader -> IO (Either String Ordering)
    byMtp q found = do
      parents <- mapM heightHeader [found.height - min found.height 10 .. found.height]
      case sequence parents of
        Just (p : ps) -> return (Right (fromIntegral (medianOf (fmap (.header.timestamp) (p :| ps))) `compare` q))
        _ -> return (Left ("the store lacks a block of the eleven up to height " <> show found.height))
    -- the median time past as the nodes take it (@GetMedianTimePast@ of
    -- Bitcoin Core): the middle one of the sorted times, the later of the
    -- two middle ones for an even count; half the count is below it
    medianOf :: NonEmpty Word32 -> Word32
    medianOf ts = NE.sort ts NE.!! (length ts `div` 2)
    search up f = either (\() -> Nothing) id <$> searchEither up f
    searchEither :: Bool -> (ChainHeader -> IO (Either e Ordering)) -> IO (Either e (Maybe ChainHeader))
    searchEither up f = do
      a <- heightHeader 0
      b <- top
      case a of
        Nothing -> return (Right Nothing)
        Just a' -> go a' b
      where
        go a b = do
          m <- heightHeader (a.height + (b.height - a.height) `div` 2)
          case m of
            Nothing -> return (Right Nothing)
            Just m' ->
              f a >>= either (return . Left) (\a' ->
                f b >>= either (return . Left) (\b' ->
                  f m' >>= either (return . Left) (\mo -> r (a, a') (b, b') (m', mo))))
        r (a, a') (b, b') (m, m')
          | if up then a' == GT else b' == LT = return (Right Nothing)
          | not up && a' /= LT = return (Right (Just a))
          | up && b' /= GT = return (Right (Just b))
          | b.height - a.height <= 1 = return (Right (Just (if up then a else b)))
          | a' /= GT && m' /= LT = go a m
          | m' /= GT && b' /= LT = go m b
          | otherwise = return (Right Nothing)
