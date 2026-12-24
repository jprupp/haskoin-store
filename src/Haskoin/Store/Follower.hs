-- |
-- Module      : Haskoin.Store.Follower
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The block store of a store that follows a node, by its RPC and its
-- ZeroMQ sockets ("Haskoin.Store.Start"): it takes the blocks of the
-- node's best chain into the database, and takes back those that the node
-- left, when an event says that the node may have moved.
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
-- and the import records its places, block and undo record, in the step of
-- the block ('Haskoin.Store.Database.Logic.importBlockAt'): nothing is copied, and
-- nothing is written to the node's files. Before each walk it updates its
-- watch of the node's files, and after the node started again, or when a
-- place is in doubt, it checks the place recorded of each block of its
-- chain that may be above the first file that is not left for good
-- (@checkChain@). The first walk checks them too, unless an earlier run of
-- the store did so in the same instance of the node
-- ("Haskoin.Store.Node.Checked"). A block that moved is read at its new
-- place and its places are mended, logged as a warning; a block that the node no longer has is taken back by the walk;
-- a block that the node has and its files do not stops the store.
--
-- A block is not validated: the node is its judge. A block taken back is
-- not read at all: the store drops its step from the recent layer of its
-- folder ('Haskoin.Store.Database.Logic.takeBack'), in memory.
--
-- = When it is in sync
--
-- Each walk that ends with the store at its node's best block
-- ('Haskoin.Store.Follow.InSync') tells it ('onSynced'): the member of
-- the fleet takes no turn before the first, so that a store that starts
-- behind what it last reported does not speak for old blocks
-- ('Haskoin.Store.Fleet.turn'). Right before the first, the follower does
-- once what was put off to after the start ('afterStart').
--
-- = While it reorganises
--
-- From before the first block that a walk takes back until the walk has
-- ended, the follower says that it reorganises ('followerReorganising'),
-- and @\/health@ says so: a fact. Requests go on meanwhile: each reads
-- the view of the database at the fleet tip, which the walk does not
-- change ("Haskoin.Store.Database.Views").
--
-- = What stops it
--
-- These stop the following, log an error, and fail @\/health@: its @node@
-- section says @following@ false, and why in @stop@
-- ('Haskoin.Store.Data.NodeHealth'):
--
-- * the node is behind the store: it does not have the store's best block
--   on its best chain, which does not reach its height, as after a crash
--   before it flushed its files ('Haskoin.Store.Follow.Behind'). The store
--   takes nothing back for that, and follows on once the node's chain
--   reaches its height;
-- * a reorganisation deeper than the store keeps
--   ('Haskoin.Store.Follow.TooDeep', 'Haskoin.Store.Follow.NotKept'). The follower writes the marker
--   @rebuild@ ('Haskoin.Store.Prepare.markRebuild') and throws
--   t'RebuildNeeded': the store stops, the program exits with status 75,
--   and the next start builds the database again from nothing;
-- * the node gives bytes that do not hash to the block asked for, or its
--   files do not give a block that it has;
-- * a block of the store's chain that the node has is not in its files;
-- * the node's files cannot be read (until a walk can read them), or
--   were replaced or cut under the store: a durable block moved, a file
--   shrank, or the first block is another network's. These are for good,
--   until the store is built again;
-- * the node is on another network, or pruned (found by the session of
--   the link, 'followerRefuse');
-- * an import cannot use the undo record of its block, as when the node
--   removed the file since the block was found;
-- * an import fails for another reason, as when the store lacks a coin
--   that the block spends: the store's coins are not the node's chain, and
--   only a bootstrap mends them. This one is for good, until the store is
--   started again.
--
-- A node that cannot be followed is not walked at all until the next
-- session of the link finds it right ('followerAccept'). A problem of the
-- walk is looked at again at the first event after the node or its files
-- changed, or a new session of the link ('walkDue'), and clears when the node is right again: a walk
-- that would see the same would only do the same work again.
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
    followerUnlinkedSTM,
    followerRelocate,
    filesStopKind,
    importStopKind,
    followerRefuse,
    followerAccept,
    followerSynced,
    followerNodeBest,
    followerReorganising,
    followerWalkedFrom,
    followerChecking,
  )
where

import Control.Concurrent (getNumCapabilities)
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
    stateTVar,
    writeTVar,
  )
import Control.Exception (Exception (..), SomeException, finally, fromException, onException, throwIO)
import Control.Monad (forM_, forever, unless, when)
import Data.Functor ((<&>))
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeight,
    KnownNetwork,
    Net,
    blockHashToHex,
    headerHash,
  )
import Haskoin.Store.BlockFiles (readBlockBytes)
import Haskoin.Store.BlockNode (BlockNode (..), headerWork)
import Haskoin.Store.BlockStore.Import
  ( Importer (..),
    ImporterConfig (..),
    blockText,
    importNotify,
    newImporter,
    setStoreHeight,
    startImporter,
    takeBackNotify,
  )
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Cores (ahead)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.BlockIndex
  ( MainPlaces (..),
    databaseName,
    firstToCheck,
    getBlockFileVal,
    mainPlaces,
    movesKept,
    noteChecked,
    noteMended,
    raiseLeftForGood,
    settledPlaces,
  )
import Haskoin.Store.Database.Logic (TakeBackFailure (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Follow
  ( Outcome (..),
    Problem (..),
    Seen (..),
    Tip (..),
    Walk (..),
    describeProblem,
    walk,
  )
import Haskoin.Store.Follow qualified as Follow
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Node.Checked (Checked (..), checkedFile, forgetChecked, writeChecked)
import Haskoin.Store.Node.Link (NodeLink, bestSeen, hashesAt, headerAt, seenOf)
import Haskoin.Store.Node.Shared
  ( Fetched (..),
    FilesWitness,
    Recorded (..),
    Shared (..),
    SharedFailed (..),
    checkBytes,
    checkRecordedAhead,
    checkedRun,
    describeFetched,
    describePlaces,
    fetchBlock,
    filesWitness,
    isChecked,
    leftForGoodNow,
    markChecked,
    readRecorded,
    refresh,
    startsSeen,
    unmarkChecked,
  )
import Haskoin.Store.Node.Watch (Located (..), NodeRun (..), StampChange (..), WatchFailure (..))
import Haskoin.Store.Prepare (RebuildNeeded (..), markRebuild, rebuildMarker)
import Haskoin.Store.Prepared (ImportException (..))

-- | What the follower needs.
data FollowerConfig (n :: Net) = FollowerConfig
  { importer :: !(ImporterConfig n),
    link :: !(NodeLink n),
    -- | the watch of the node's block files, where the blocks come from
    shared :: !(Shared n),
    -- | the most blocks taken in to a round of the walk
    batch :: !Int,
    -- | the most blocks taken back in a reorganisation: deeper, the store
    -- is built again ('Haskoin.Store.Follow.tooDeep',
    -- 'Haskoin.Store.Follow.defaultKeep')
    keep :: !Word32,
    -- | the folder of the network, where the marker @rebuild@ goes
    -- ('Haskoin.Store.Prepare.rebuildMarker')
    folder :: !FilePath,
    -- | done once, by the follower's thread, at the end of the first walk
    -- that ends with the store at its node's best block, before
    -- 'onSynced': nothing is imported meanwhile, and the member of the
    -- fleet takes no turn yet
    afterStart :: !(IO ()),
    -- | told at the end of each walk that ends with the store at its
    -- node's best block: the member of the fleet takes no turn before the
    -- first ('Haskoin.Store.Fleet.Member.noteSynced')
    onSynced :: !(STM ()),
    logger :: !Logger,
    -- | where the follower keeps the node's best block as it last heard
    -- it (the follower's @nodeBest@), which it alone writes: made by
    -- whoever starts it, so that the member of the fleet, made before the
    -- follower, reads it too
    nodeBest :: !(TVar (Maybe ChainHeader))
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
data Follower (n :: Net) = Follower
  { config :: !(FollowerConfig n),
    importer :: !(Importer n),
    -- | whether an event came that the follower has not walked for
    wake :: !(TVar Bool),
    -- | the node's best block as the follower last heard it; 'Nothing'
    -- until it first asked
    nodeBest :: !(TVar (Maybe ChainHeader)),
    -- | when, by the store's clock in seconds, the follower first heard of
    -- the block of @nodeBest@ ('followerNodeBest')
    nodeBestSeen :: !(TVar (Maybe Int64)),
    -- | why it stopped, if it did
    stopped :: !(TVar (Maybe Stopped)),
    -- | whether the node may have started again since the last walk: at
    -- the start, from the end of each session of the link, and at the
    -- start of the next. The next walk finds out, and checks the places
    -- of the store's chain in the node's files first if it did
    -- (@checkChain@). Until then the store does not follow its node
    -- ('followerChecking')
    recheck :: !(TVar Bool),
    -- | whether a reader found other bytes at the places of a block
    -- ('followerRelocate'): the next walk checks those of the store's
    -- chain, whether the node started again or not
    doubted :: !(TVar Bool),
    -- | the blocks that the last check left out, as the node did not have
    -- them on its best chain, with their heights (@checkSkipped@)
    skipped :: !(IORef [(BlockHeight, BlockHash)]),
    -- | whether the folder of the network says in which instance of the
    -- node the places were checked (@remember@)
    remembered :: !(IORef Bool),
    -- | whether a new session of the link began since the last walk: a
    -- stop of kind 'Walked' is walked again then, whatever changed
    relinked :: !(TVar Bool),
    -- | whether a walk is reorganising the store's chain
    -- ('followerReorganising')
    reorganising :: !(TVar Bool),
    -- | the height of the store's best block when the walk that
    -- reorganises took its first block back, while it walks
    -- ('followerWalkedFrom')
    walkedFrom :: !(TVar (Maybe Word32)),
    -- | the blocks looked at so far and in all, from when a walk takes a
    -- due check until the check ends ('followerChecking')
    checking :: !(TVar (Maybe (Int, Int))),
    -- | how many blocks the last check looked at, or the first would: what
    -- @\/health@ says of a check that is due and has not begun
    checkTotal :: !(TVar Int),
    -- | the highest height that the store's tip has been at since the
    -- follower started: how deep a reorganisation goes is counted from it
    -- ('Haskoin.Store.Follow.tooDeep'). Each walk raises it to the tip
    -- that it reads, so 0 before the first is the same as the tip
    highest :: !(IORef BlockHeight),
    -- | whether 'afterStart' was done
    settled :: !(IORef Bool)
  }

-- | An import or a revert that failed: the walk stops, and
-- 'importStopKind' says for how long.
newtype ImportFailed = ImportFailed ImportException
  deriving (Show)

instance Exception ImportFailed

-- | A block of the store's chain, at this height, that the node's files do
-- not give right: why. The walk stops until a walk finds them right.
data FilesBroken = FilesBroken !BlockHash !BlockHeight !Text
  deriving (Show)

instance Exception FilesBroken

-- | Run the follower while an action runs. It makes the database ready
-- first ('Haskoin.Store.BlockStore.Import.startImporter'), and walks for
-- the first time when it is first woken.
withFollower :: (KnownNetwork n) => FollowerConfig n -> (Follower n -> IO a) -> IO a
withFollower config action = do
  importer <- newImporter config.importer
  wake <- newTVarIO False
  let nodeBest = config.nodeBest
  nodeBestSeen <- newTVarIO Nothing
  stopped <- newTVarIO Nothing
  recheck <- newTVarIO True
  doubted <- newTVarIO False
  skipped <- newIORef []
  known <- isChecked config.shared
  remembered <- newIORef known
  relinked <- newTVarIO False
  reorganising <- newTVarIO False
  walkedFrom <- newTVarIO Nothing
  checking <- newTVarIO Nothing
  checkTotal <- newTVarIO 0
  highest <- newIORef 0
  settled <- newIORef False
  let self =
        Follower
          { config,
            importer,
            wake,
            nodeBest,
            nodeBestSeen,
            stopped,
            recheck,
            doubted,
            skipped,
            remembered,
            relinked,
            reorganising,
            walkedFrom,
            checking,
            checkTotal,
            highest,
            settled
          }
  startImporter importer
  first <- checkSpan self config.shared
  atomically (writeTVar checkTotal first.total)
  when known . say self LevelInfo $
    "Checked where the node's files hold the blocks of the store's chain: \
    \the node has not started again since an earlier start of the store checked them"
  withAsync (forever (awaitWork self)) $ \a -> link a >> action self

-- | Wake the follower: the node may have moved.
followerWakeSTM :: Follower n -> STM ()
followerWakeSTM self = writeTVar self.wake True

-- | Wake the follower for a new session of the link: the walk looks whether
-- the node started again, and if it did, checks the places of the store's
-- chain (@checkChain@).
followerRelinkedSTM :: Follower n -> STM ()
followerRelinkedSTM self = followerUnlinkedSTM self >> writeTVar self.relinked True >> followerWakeSTM self

-- | A session of the link ended: the node may start again before the
-- next, so the store does not follow its node until a walk has looked, and
-- checked its chain if it did ('followerChecking'). The follower is not
-- woken: the next session wakes it ('followerRelinkedSTM').
followerUnlinkedSTM :: Follower n -> STM ()
followerUnlinkedSTM self = writeTVar self.recheck True

-- | Where a block is now in the node's files, asked by a reader that found
-- other bytes at the places that the database recorded for it
-- ('Haskoin.Store.Database.Reader.relocate'): the block read and checked
-- where the watch finds it, or 'Nothing' if the files do not hold it, or
-- the watch failed. It wakes the follower to check its chain at once,
-- which keeps the new places in the folder; the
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
followerRelocate :: (KnownNetwork n) => Follower n -> Shared n -> BlockHash -> IO (Maybe BlockFileVal)
followerRelocate self shared h =
  Q.getBlock self.importer.config.db h >>= \case
    Just bd | bd.main -> do
      atomically (writeTVar self.doubted True >> followerRelinkedSTM self)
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

-- | Wait until the follower is woken, and walk.
awaitWork :: (KnownNetwork n) => Follower n -> IO ()
awaitWork self = do
  atomically (readTVar self.wake >>= check >> writeTVar self.wake False)
  follow self

say :: Follower n -> LogLevel -> Text -> IO ()
say self level = logAt level self.config.logger

-- | One walk, and what came of it. After a stop of kind 'Walked', only
-- once the node or its files changed since the walk that stopped began,
-- or a new session of the link began ('walkDue').
follow :: (KnownNetwork n) => Follower n -> IO ()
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
      tryAny
        (prepareFiles self >> startsSeen self.config.shared >>= walk self.config.batch self.config.keep . walking self)
        >>= \r ->
          reopen >> case r of
            Right (Followed back on) -> do
              settle
              atomically self.config.onSynced
              clear
              when (back > 0 || on > 1) . say self LevelInfo . T.pack . unwords $
                ["Following the node: took", show back, "blocks back and", show on, "in"]
              setStoreHeight self.importer
              checkSkipped self
              remember self
            Right (Refused p@(Follow.TooDeep tip _ _)) -> rebuild p tip
            Right (Refused p@(Follow.NotKept tip)) -> rebuild p tip
            Right (Refused p) -> refuse now p
            Left e
              | Just (ImportFailed why) <- fromException e -> importFailed now why
              | Just (SharedFailed failure) <- fromException e -> filesFailed now failure
              | Just (FilesBroken h height why) <- fromException e -> stopWith self Walked (Just now) h height why
              | otherwise ->
                  say self LevelWarn $
                    "Could not follow the node, and will at the next event: " <> T.pack (show (e :: SomeException))
    settle =
      readIORef self.settled >>= \done -> unless done $ do
        self.config.afterStart
        writeIORef self.settled True
    -- the end of a reorganisation
    reopen =
      readTVarIO self.reorganising >>= \shut -> when shut $ do
        atomically (writeTVar self.reorganising False >> writeTVar self.walkedFrom Nothing)
        say self LevelInfo "Reorganisation done"
    clear =
      readTVarIO self.stopped >>= \case
        Just s | s.kind == Walked -> do
          atomically (writeTVar self.stopped Nothing)
          say self LevelWarn "The node can be followed again: following it"
        _ -> return ()
    -- looked at again when the node or its files change
    refuse now p = do
      let (h, height) = problemBlock p
      stopWith self Walked (Just now) h height (describeProblem p)
    -- deeper than the store keeps: the marker, synced, then the stop of
    -- the store, which the program ends with status 75
    rebuild p tip = do
      now <- getCurrentTime
      let why = describeProblem p
      stopWith self Lasting Nothing tip.hash tip.height why
      markRebuild self.config.folder . T.unwords $
        [ "A reorganisation deeper than",
          T.pack (show self.config.keep),
          "blocks: the node's best chain left block",
          blockHashToHex tip.hash,
          "at height",
          T.pack (show tip.height) <> ",",
          "at",
          T.pack (show now)
        ]
      say self LevelError . T.pack . unwords $
        [ "The store stops: it wrote the marker",
          rebuildMarker self.config.folder <> ",",
          "and its next start builds the database again from nothing"
        ]
      throwIO (RebuildNeeded why)
    filesFailed now failure = do
      tip <- storeTip self
      let reason = T.pack (displayException (SharedFailed failure))
      if filesStopKind failure == Lasting
        then
          stopWith self Lasting Nothing tip.hash tip.height . T.pack . unwords $
            [T.unpack reason, "The store follows the node no more, and goes on answering from its own chain."]
        else stopWith self Walked (Just now) tip.hash tip.height reason

    importFailed now why = do
      tip <- storeTip self
      let reason = ["An import failed:", show why <> "."]
      if importStopKind why == Lasting
        then
          stopWith self Lasting Nothing tip.hash tip.height . T.pack . unwords $
            reason
              <> [ "The coins of the store are not those of the node's chain, and only a new database mends them.",
                   "The store follows the node no more, and goes on answering from its own chain."
                 ]
        else stopWith self Walked (Just now) tip.hash tip.height (T.pack (unwords reason))

-- | Whether a walk is due: always, but after a stop of kind 'Walked',
-- which waits on what its walk saw, only once the node or its files
-- changed since, or at a new session of the link.
walkDue :: Bool -> Maybe StopWitness -> StopWitness -> Bool
walkDue relinked waits now = relinked || maybe True (/= now) waits

-- | What the node and its files are now, for 'walkDue'.
witness :: Follower n -> IO StopWitness
witness self = do
  best <- either (const Nothing) (Just . (.hash)) <$> tryAny (bestSeen self.config.link)
  files <- either (const Nothing) id <$> tryAny (filesWitness self.config.shared)
  return StopWitness {best, files}

-- | The block that a problem is about, for @\/health@.
problemBlock :: Problem -> (BlockHash, BlockHeight)
problemBlock = \case
  Follow.Behind tip _ _ -> (tip.hash, tip.height)
  Follow.NotKept tip -> (tip.hash, tip.height)
  Follow.TooDeep tip _ _ -> (tip.hash, tip.height)
  Follow.Genesis ours _ -> (ours, 0)
  Follow.WrongBytes asked height _ -> (asked, height)
  Follow.FilesWrong asked height _ -> (asked, height)

-- | What it takes to go on after the watch of the node's files failed: a
-- folder that was replaced or cut is for good, since only a new build of
-- the database mends what the store recorded of it (a durable block that
-- moved, a file shorter than its durable records, another first block); a
-- read that the system refused is looked at again at the next walk.
filesStopKind :: WatchFailure -> StopKind
filesStopKind = \case
  NodeUnreadable _ -> Walked
  IndexUnreadable _ _ -> Walked
  GenesisDiffers _ _ -> Lasting
  DurableMoved _ _ -> Lasting
  FileShrank {} -> Lasting

-- | What it takes to go on after an import or a revert failed: an undo
-- record that cannot be used is the fault of the node's files, which may
-- hold the block elsewhere at the next walk; any other failure is of the
-- store's own chain or coins, and for good.
importStopKind :: ImportException -> StopKind
importStopKind = \case
  UndoNotRead _ -> Walked
  PrevBlockNotBest -> Lasting
  OrphanInput _ -> Lasting
  BestBlockNotFound -> Lasting
  BlockNotBest -> Lasting
  TxNotFound -> Lasting
  TxSpent -> Lasting

-- | Before a walk: the update of the watch of the node's files, which says
-- whether the node started again, and the check of the store's chain if its
-- places were not checked since ('isChecked'), or if a reader doubts one
-- (@doubted@). A new session of the link alone needs no check: the node
-- that runs on only appended to its files. A check that fails is due again
-- at the next walk.
--
-- What is due goes from 'recheck' to 'checking' in one transaction, and
-- back to 'recheck' if it fails: @\/health@, which reads both
-- ('followerChecking'), never sees the store follow its node in between.
prepareFiles :: (KnownNetwork n) => Follower n -> IO ()
prepareFiles self = do
  let shared = self.config.shared
  (again, doubted) <- atomically $ do
    again <- stateTVar self.recheck (,False)
    doubted <- stateTVar self.doubted (,False)
    total <- readTVar self.checkTotal
    when again (writeTVar self.checking (Just (0, total)))
    return (again, doubted)
  let dueAgain = when again (writeTVar self.recheck True) >> when doubted (writeTVar self.doubted True)
  flip finally (atomically (writeTVar self.checking Nothing)) $ do
    change <- refresh shared `onException` atomically dueAgain
    checked <- isChecked shared
    when (doubted || not checked) $ do
      when (change == Reopened) $
        say self LevelWarn "The node started again: checking where its files hold the blocks of the store's chain"
      checkChain self shared `onException` atomically (dueAgain >> writeTVar self.recheck True)
  recordLeftForGood self shared

-- | The first block file that may not be left for good, set in the
-- database when the watch moved it up (the next fold writes it): the next start of the store walks
-- the files from it, and checks only the blocks that may be above it
-- ('Haskoin.Store.Manager.Files.startShared', 'checkChain'). It runs after
-- the check, on the thread that imports, so each step that carries the new
-- file carries what the check mended too.
recordLeftForGood :: Follower n -> Shared n -> IO ()
recordLeftForGood self shared = leftForGoodNow shared >>= raiseLeftForGood self.importer.config.db

-- | After a walk that ended at the node's best block: whether the last check
-- left out a block that the store still has. The node had not got back to
-- it after a crash when the check asked, and may since have written it
-- somewhere else. The places are then checked again, at once.
checkSkipped :: Follower n -> IO ()
checkSkipped self =
  readIORef self.skipped >>= \skipped -> unless (null skipped) $ do
    chain <- mainPlaces self.importer.config.db >>= maybe (throwIO noBest) return
    writeIORef self.skipped []
    when (any (\(height, h) -> fmap fst (chain.placesAt height) == Just h) skipped) $ do
      unmarkChecked self.config.shared
      atomically (followerWakeSTM self)

-- | After a walk that ended at the node's best block: write in the folder of
-- the network in which instance of the node the places were checked, once,
-- when they were and the database holds them on disk, with every place that
-- the check mended ('settledPlaces'). After a check that mended a place,
-- that is the first walk after a fold wrote it, some hundred blocks later.
-- The next start of the store then checks none while that instance runs
-- ("Haskoin.Store.Node.Checked"). A write that fails costs the next start a
-- check, and nothing else.
remember :: Follower n -> IO ()
remember self = do
  done <- readIORef self.remembered
  doubted <- readTVarIO self.doubted
  unless (done || doubted) $
    ((,) <$> checkedRun self.config.shared <*> settledPlaces db) >>= \case
      (Just run, Just (height, hash))
        | isJust run.opened ->
            tryAny (writeChecked self.config.folder Checked {database = databaseName db, height, hash, run}) >>= \case
              Right () -> writeIORef self.remembered True
              Left e ->
                say self LevelWarn . T.unwords $
                  [ "Could not write",
                    T.pack (checkedFile self.config.folder) <> ",",
                    "so the next start of the store checks the places of its blocks:",
                    T.pack (show e)
                  ]
      _ -> return ()
  where
    db = self.importer.config.db

-- | The places recorded for each block of the store's chain, against where the
-- node's files hold it now. The watch holds no answer for a block that a
-- past run of the store took in, nor for one of a past instance of the
-- node, so this also gives each its answer of this instance, which a
-- later flush of the node makes durable.
--
-- * Where the files hold it, nothing changes. A place that only a read had
--   noted is kept in the folder from now on.
-- * Somewhere else, the block is read at its new place, and that
--   place is kept in the folder over the old one, with a warning: after the node starts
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
-- It looks only at the blocks that may be above the first block file
-- that is not left for good (@firstToCheck@), and at the download window
-- below them, whose blocks are in files left for good: the watch walks no
-- such file, and finds such a block at the place that the database
-- recorded, with its undo record in the undo file of the same number,
-- which the node may still append to ('Haskoin.Store.Node.Watch.locate').
-- On a main network, two thousand blocks or so, whatever the length of the
-- chain, at each start of the node; at a start of the store, only if the
-- folder of the network does not say that this was done since the node
-- started (@remember@). Once the
-- watch gave a block in this run, a check of its places costs two short
-- reads.
--
-- The folder of the network says nothing of the places from before the
-- check until @remember@ writes it again.
--
-- @\/health@ says that the store is checking while it runs
-- ('followerChecking'); 'prepareFiles' clears it. The first check since
-- the store or its node started reads each block whole: it logs how far
-- it has gone every 500 blocks, and @\/health@ says so. Other cores read
-- the blocks at their recorded places before their turn ('readRecorded'),
-- which is nearly all of the work; the looks go in the order of the chain,
-- one at a time, since each moves the cursors of the watch.
checkChain :: forall n. (KnownNetwork n) => Follower n -> Shared n -> IO ()
checkChain self shared = do
  forgetChecked self.config.folder
  writeIORef self.remembered False
  since <- startsSeen shared
  first <- not <$> isChecked shared
  Span {chain, from, total} <- checkSpan self shared
  let top = chain.height
  atomically (writeTVar self.checking (Just (0, total)) >> writeTVar self.checkTotal total)
  held <- hashesAt self.config.link [from .. top]
  writeIORef self.skipped []
  started <- getCurrentTime
  when first $ do
    say self LevelInfo . T.pack . unwords $
      [ "Checking where the node's files hold the",
        show total,
        "blocks of the store's chain from height",
        show from
      ]
  workers <- min mostReaders <$> getNumCapabilities
  let blocks = zip3 [1 :: Int ..] [from .. top] (map Just held <> repeat Nothing)
      -- a later check costs two short reads for a block: nothing to share
      inTurn use
        | first = ahead workers (2 * workers) (early chain) use blocks
        | otherwise = forM_ blocks (`use` Nothing)
  inTurn $ \(n, height, nodes) read' -> do
    look since chain height nodes read'
    when (first && n `mod` progressEvery == 0 && n < total) $ do
      atomically (writeTVar self.checking (Just (n, total)))
      say self LevelInfo . T.pack . unwords $
        ["Checking the recorded blocks:", show n, "of", show total]
  when first $ do
    took <- (`diffUTCTime` started) <$> getCurrentTime
    say self LevelInfo . T.pack . unwords $
      ["Checked where the node's files hold the", show total, "blocks in", show took]
  kept <- movesKept db
  when (first && not kept) $
    say self LevelWarn . T.pack . unwords $
      [ "More blocks moved in the node's files than the database keeps the new places of.",
        "The next start of the store reads the node's files again from the first of them."
      ]
  markChecked shared since
  where
    db = self.importer.config.db
    progressEvery = 500
    -- twice as many decoded blocks are in memory at once
    mostReaders = 8
    -- a block that the node does not have is not read
    early chain (_, height, nodes) = case chain.placesAt height of
      Just (h, recorded) | nodes == Just h -> readRecorded shared h recorded
      _ -> return Nothing
    look since chain height nodes read' =
      case chain.placesAt height of
        Nothing -> throwIO (FilesBroken chain.newest chain.height (lacks height))
        Just (h, _) | nodes /= Just h -> modifyIORef' self.skipped ((height, h) :)
        Just (h, recorded) ->
          checkRecordedAhead shared read' since h (Just recorded) >>= \case
            Holds -> noteChecked db h recorded
            Unrecorded located -> mend h height located $ \placed ->
              say self LevelInfo . T.pack . unwords $
                [ "Block",
                  T.unpack (blockHashToHex h),
                  "at height",
                  show height,
                  "is at",
                  placed <> ": its places are recorded."
                ]
            -- the same undo data at another place: nothing to say
            Twin _ located -> mend h height located (const (return ()))
            Moved was located -> mend h height located $ \placed ->
              say self LevelWarn . T.pack . unwords $
                [ "Block",
                  T.unpack (blockHashToHex h),
                  "at height",
                  show height,
                  "moved in the node's files: it was recorded at",
                  describePlaces was.block was.undo <> ",",
                  "and is at",
                  placed <> ".",
                  "Its places are mended."
                ]
            Lost notYet -> throwIO (FilesBroken h height (describeFetched h (NotInFiles notYet)))
    lacks height = "The database of the store lacks the block of its chain at height " <> T.pack (show height)
    -- the bytes checked, the places written, and the log told where
    mend h height located tell = do
      bytes <- readBlockBytes shared.reader located.block
      case checkBytes @n h bytes of
        Right _ -> return ()
        Left what -> throwIO (FilesBroken h height (describeFetched h (OtherBytes located.block what)))
      let val = BlockFileVal {block = located.block, undo = located.undo}
      noteMended db h val
      tell (describePlaces located.block located.undo)

-- | What a check of the store's chain looks at: the chain, the lowest
-- height to check, and how many blocks that is.
data Span = Span
  { chain :: !MainPlaces,
    from :: !BlockHeight,
    total :: !Int
  }

-- | From the lowest height to check ('firstToCheck') to the tip.
checkSpan :: Follower n -> Shared n -> IO Span
checkSpan self shared = do
  chain <- mainPlaces self.importer.config.db >>= maybe (throwIO noBest) return
  from <- firstToCheck chain <$> leftForGoodNow shared
  return Span {chain, from, total = fromIntegral (chain.height - from) + 1}

-- | The database of a follower always has a block: the genesis block is
-- there before it runs.
noBest :: IOError
noBest = userError "The database of the store has no best block"

-- | Stop following, and say why, once for each new reason; for a stop of
-- kind 'Walked', with what the walk that stopped saw when it began.
stopWith :: Follower n -> StopKind -> Maybe StopWitness -> BlockHash -> BlockHeight -> Text -> IO ()
stopWith self kind waits h height reason = do
  now <- getCurrentTime
  was <- readTVarIO self.stopped
  atomically (writeTVar self.stopped (Just Stopped {hash = h, height, reason, time = now, kind, waits}))
  unless (fmap (.reason) was == Just reason) $ say self LevelError reason

-- | The session of the link found that the node cannot be followed (on
-- another network, or pruned): the follower stops, with the node's best
-- block and its height, and walks no more until 'followerAccept'.
followerRefuse :: Follower n -> BlockHash -> BlockHeight -> Text -> IO ()
followerRefuse self = stopWith self Unfollowable Nothing

-- | The session of the link found that the node can be followed: a stop
-- of 'followerRefuse' clears. A stop for good does not, and one of the
-- walk clears when a walk finds the node right.
followerAccept :: Follower n -> IO ()
followerAccept self =
  readTVarIO self.stopped >>= \case
    Just s | s.kind == Unfollowable -> do
      atomically (writeTVar self.stopped Nothing)
      say self LevelWarn "The node can be followed: following it"
    _ -> return ()

-- | Whether the best block of the database is the node's best block, as
-- the follower last heard it: never before it first asked the node.
followerSynced :: Follower n -> IO Bool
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
followerNodeBest :: Follower n -> STM (Maybe (ChainHeader, Int64))
followerNodeBest self = do
  best <- readTVar self.nodeBest
  seen <- readTVar self.nodeBestSeen
  return ((,) <$> best <*> seen)

-- | Whether the follower is reorganising the store's chain: from before
-- it takes back the first block of a walk until the walk has ended, or
-- stopped or failed. @\/health@ says so, as a fact: requests go on
-- meanwhile, from the view at the fleet tip.
followerReorganising :: Follower n -> STM Bool
followerReorganising self = readTVar self.reorganising

-- | The height of the store's best block when the walk that reorganises
-- the store's chain took its first block back, from then until the walk
-- has ended as 'followerReorganising' says. The store is not behind its
-- node by the depth of its own walk: while it takes blocks back and puts
-- others in, the check of blocks of @\/health@ measures it from where it
-- walked from ("Haskoin.Store.Web.Health"), so that a reorganisation
-- deeper than the lag allowed does not fail the check, a 503 to a load
-- balancer, while the store is only walking.
followerWalkedFrom :: Follower n -> STM (Maybe Word32)
followerWalkedFrom self = readTVar self.walkedFrom

-- | How far the first check of the store's chain since the store or its
-- node started has gone, while it runs: the blocks looked at, of how many
-- (@checkChain@). It is the first thing that a store does once its link is
-- up, before it hears its node's best block, and takes a minute or so on
-- a main network: @\/health@ says so, in @checking@ of its @node@ section
-- (haskoin-core's 'Haskoin.Store.Data.checkingText'), rather than only that the node's best block is
-- not known yet.
--
-- A check that may be due and has not begun is reported too, as at block 0
-- of as many as the last check looked at: from the start of the store, and
-- from the end of each session of the link ('followerUnlinkedSTM') until
-- the walk after the next session has found whether the node started
-- again, and has checked if it did. A node that started again
-- may hold the store's blocks at other places, and the store does not
-- follow it until it knows, and @\/health@ does not say that it does
-- while its mirror has already read the new mempool and the walk has not
-- yet begun the check.
followerChecking :: Follower n -> STM (Maybe (Int, Int))
followerChecking self = do
  running <- readTVar self.checking
  due <- readTVar self.recheck
  total <- readTVar self.checkTotal
  return $ case running of
    Just c -> Just c
    Nothing | due -> Just (0, total)
    Nothing -> Nothing

-- | The tip of the store.
storeTip :: Follower n -> IO Tip
storeTip self = do
  let db = self.importer.config.db
  Q.getBestBlock db >>= \case
    Nothing -> throwIO noBest
    Just h ->
      Q.getBlock db h >>= \case
        Nothing ->
          throwIO (userError ("The database of the store lacks its best block " <> T.unpack (blockHashToHex h)))
        Just bd -> return Tip {hash = h, height = bd.height}

-- | The walk, on the node through the link and on the database, from an
-- update of the watch that had seen this count of the node's starts: the
-- blocks that the walk reads are those that the node said after it were
-- on its best chain ('Haskoin.Store.Node.Shared.placeOf').
walking :: (KnownNetwork n) => Follower n -> Int -> Walk IO (Block n, BlockFileVal)
walking self since =
  Walk
    { tip = storeTip self,
      top = do
        t <- storeTip self
        atomicModifyIORef' self.highest (\h -> let m = max h t.height in (m, m)),
      best = do
        seen <- bestSeen lk
        known <- readTVarIO self.nodeBest
        unless (fmap (headerHash . (.header)) known == Just seen.hash) $
          headerAt lk seen.hash >>= mapM_ (heard seen.height)
        return seen,
      seen = seenOf lk,
      hashesAt = hashesAt lk,
      block = \h ->
        getBlockFileVal db h >>= \recorded ->
          fetchBlock self.config.shared since recorded h >>= \case
            Fetched blk located ->
              return (Right (Just (blk, BlockFileVal {block = located.block, undo = located.undo})))
            other -> return (Left (describeFetched h other)),
      headerOf = (.header) . fst,
      revert = \h -> do
        -- a reorganisation: @\/health@ says so until it ends, and the
        -- check of blocks measures the store from where the walk began
        -- until then
        from <- (.height) <$> storeTip self
        atomically $ do
          writeTVar self.reorganising True
          modifyTVar' self.walkedFrom (maybe (Just from) Just)
        say self LevelWarn ("Taking back block " <> blockHashToHex h <> ": the node left it")
        takeBackNotify self.importer h >>= \case
          Right () -> return True
          -- the files have its step: nothing changed
          Left (StepsNotDropped _) -> return False
          Left (NotToTakeBack e) -> throwIO (ImportFailed e),
      import' = \t (blk, places) -> do
        parent <-
          Q.getBlock db t.hash >>= \case
            Just bd -> return bd
            Nothing -> throwIO (userError ("The database lacks block " <> T.unpack (blockHashToHex t.hash)))
        let node =
              BlockNode
                { header = blk.header,
                  height = t.height + 1,
                  work = parent.work + headerWork blk.header
                }
        importNotify self.importer blk node places >>= \case
          Left e -> throwIO (ImportFailed e)
          Right _ -> do
            say self LevelInfo ("Best block: " <> blockText node (Just blk))
    }
  where
    lk = self.config.link
    db = self.importer.config.db
    -- a new best block of the node, with when the store first heard of it
    heard height h = do
      now <- round <$> getPOSIXTime
      atomically $ do
        writeTVar self.nodeBest (Just (ChainHeader h height))
        writeTVar self.nodeBestSeen (Just now)
