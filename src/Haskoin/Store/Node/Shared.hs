-- |
-- Module      : Haskoin.Store.Node.Shared
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The watch of a node's files ("Haskoin.Store.Node.Watch") as a store
-- that shares them holds it: one watch for the life of the store, the
-- places that its updates found stale until the follower mends them, and
-- the blocks of the node read where the node wrote them.
--
-- = The problem
--
-- A store on the machine of its node keeps no block files of its own
-- (@docs\/shared-files.md@). When the node announces a block, the store
-- takes it from the node's files, and records its places in its database.
-- After a crash the node can write other bytes at places that it had not
-- flushed. "Haskoin.Store.Node.Watch" knows which places are safe; this
-- module gives the follower ("Haskoin.Store.Follower") the few questions
-- that it asks of it, and keeps what one question learns for the next:
--
-- * where a block is, read and checked ('fetchBlock');
-- * which places moved since it last asked ('refresh', 'takeStale');
-- * whether a block may be folded into the settled files: only when its
--   places are durable ('isDurable');
-- * what to do with a place that the database recorded ('compareRecorded').
--
-- = What it does not do
--
-- It writes nothing: neither in the node's folder, which it reads through
-- the watch and a t'BlockReader', nor in the database, which the follower
-- writes through its importer. It keeps durability in memory only: a
-- store that starts again folds only after the node's next flush.
module Haskoin.Store.Node.Shared
  ( -- * The shared files
    Shared (..),
    SharedFailed (..),
    openShared,
    settledOf,

    -- * Updates
    refresh,
    takeStale,

    -- * Blocks
    Fetched (..),
    fetchBlock,
    checkBytes,
    placeOf,
    describeFetched,

    -- * Recorded places
    Recorded (..),
    compareRecorded,
    describePlaces,

    -- * The fold
    isDurable,
    settleWhere,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, readMVar)
import Control.Exception (Exception (..), throwIO)
import Control.Monad (filterM)
import Data.ByteString (ByteString)
import Data.Functor ((<&>))
import Data.IORef (IORef, atomicModifyIORef', newIORef)
import Data.Map.Strict qualified as Map
import Data.Serialize (decode)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (Block (..), BlockHash, BlockHeader (..), blockHashToHex, buildMerkleRoot, headerHash, txHash)
import Haskoin.Store.BlockFiles (BlockReader, readBlockBytes)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Node.Watch
  ( Located (..),
    NotYet (..),
    Settled (..),
    StampChange (..),
    Stale (..),
    Update (..),
    Watch (..),
    WatchFailure,
    WatchFolder,
    describeNotYet,
    describeWatchFailure,
    durable,
    locate,
    settleWatch,
    startWatch,
    updateWatch,
  )
import Haskoin.Store.NodeFiles (Place (..))
import Text.Printf (printf)

-- | The node's files as a store that shares them holds them.
data Shared = Shared
  { folder :: !WatchFolder,
    -- | reads blocks at their places, as the database reader does
    reader :: !BlockReader,
    watch :: !(MVar Watch),
    -- | the answers that updates found stale and the follower has not
    -- taken yet, the latest first
    stale :: !(IORef [Stale])
  }

-- | A failure of the watch, thrown: the follower stops on it, for good
-- when it says that the folder was replaced or cut.
newtype SharedFailed = SharedFailed WatchFailure
  deriving (Show)

instance Exception SharedFailed where
  displayException (SharedFailed failure) = describeWatchFailure failure

-- | The places of the last settled block, from what the database recorded
-- of it, for the start of the watch.
settledOf :: BlockHash -> BlockFileVal -> Settled
settledOf hash val = Settled {hash, block = val.block, undo = val.undo}

-- | Start the watch of a node's files, from the settled blocks given (the
-- last one at least, for a store that has settled files): see
-- 'startWatch'. A folder that was reindexed, replaced or cut fails here.
openShared :: WatchFolder -> BlockReader -> [Settled] -> IO (Either WatchFailure Shared)
openShared folder reader settled =
  startWatch folder settled >>= \case
    Left failure -> pure (Left failure)
    Right started -> do
      watch <- newMVar started
      stale <- newIORef []
      pure (Right Shared {folder, reader, watch, stale})

-- | An update of the watch, at an event of the node: the walk again of
-- the files where the node may write, and the check of every answer. The
-- answers that no longer hold are kept for 'takeStale'. Throws
-- t'SharedFailed'.
refresh :: Shared -> IO StampChange
refresh self = modifyMVar self.watch $ \w ->
  updateWatch self.folder w >>= \case
    Left failure -> throwIO (SharedFailed failure)
    Right update -> do
      atomicModifyIORef' self.stale (\old -> (reverse update.stale <> old, ()))
      pure (update.watch, update.change)

-- | The answers that updates found stale since the last call, the oldest
-- first.
takeStale :: Shared -> IO [Stale]
takeStale self = reverse <$> atomicModifyIORef' self.stale ([],)

-- | Where a block that the node has is in its files: 'locate', and once
-- more after an update if it is not found. The node writes a block and
-- its undo record before it makes the block part of its chain, so a block
-- of its chain that two looks do not find is a fault, not a wait. Throws
-- t'SharedFailed'.
placeOf :: Shared -> BlockHash -> IO (Either NotYet Located)
placeOf self hash =
  look >>= \case
    Right located -> pure (Right located)
    Left _ -> refresh self >> look
  where
    look = modifyMVar self.watch $ \w ->
      locate self.folder w hash >>= \case
        Left failure -> throwIO (SharedFailed failure)
        Right (w', found) -> pure (w', found)

-- | What 'fetchBlock' found.
data Fetched
  = -- | the block, read at its place, and its places
    Fetched !Block !Located
  | -- | the node's files do not hold the block with an undo record whose
    -- checksum fits it: why
    NotInFiles !NotYet
  | -- | the bytes at the place are not the block: what they are
    OtherBytes !Place !Text

-- | A block that the node has, read in its files at the place that the
-- watch found: its bytes must be a block of that hash whose transactions
-- hash to the Merkle root of its header. The node is trusted for what a
-- block holds (it validated it), but not to have kept the bytes that the
-- store reads in place: a disk, or a node started again over places that
-- it had not flushed, can change them, and the header alone would not
-- see a changed transaction. Throws t'SharedFailed'.
fetchBlock :: Shared -> BlockHash -> IO Fetched
fetchBlock self hash =
  placeOf self hash >>= \case
    Left notYet -> pure (NotInFiles notYet)
    Right located ->
      readBlockBytes self.reader located.block <&> \bytes -> case checkBytes hash bytes of
        Right block -> Fetched block located
        Left what -> OtherBytes located.block what

-- | Whether bytes read at a place are the block of a hash: the block, or
-- what they are.
checkBytes :: BlockHash -> Maybe ByteString -> Either Text Block
checkBytes hash = \case
  Nothing -> Left "are not a whole record"
  Just bytes -> case decode bytes of
    Left _ -> Left "are no block"
    Right block
      | headerHash block.header /= hash -> Left ("are block " <> blockHashToHex (headerHash block.header))
      | buildMerkleRoot (map txHash block.txs) /= Right block.header.merkle ->
          Left "are its header with transactions that do not hash to its Merkle root"
      | otherwise -> Right block

-- | Why a block was not fetched, in words, for the log and @\/health@.
describeFetched :: BlockHash -> Fetched -> Text
describeFetched hash = \case
  Fetched _ _ -> "The block " <> blockHashToHex hash <> " was read in the node's files."
  NotInFiles notYet ->
    T.unwords
      [ T.pack (describeNotYet hash notYet),
        "The node has it on its chain, and writes a block and its undo record before that:",
        "its files are damaged, or are not those of the node that the store follows.",
        "The store follows it again at the next event of the node."
      ]
  OtherBytes place what ->
    T.unwords
      [ "The bytes of block",
        blockHashToHex hash,
        "at",
        T.pack (describePlace place),
        "of the node's block files",
        what <> ":",
        "the node's files changed under the store, which follows the node again at the next event."
      ]

-- | What a place that the database recorded for a block is to the watch.
data Recorded
  = -- | the watch finds the block there
    Holds
  | -- | the watch finds it, and the database recorded no places for it:
    -- the genesis block of a new database, which the store writes itself
    Unrecorded !Located
  | -- | the watch finds it at other places than those recorded
    Moved !BlockFileVal !Located
  | -- | the watch does not find it
    Lost !NotYet
  deriving (Eq, Show)

-- | The places recorded for a block, if any, against what the watch finds
-- now.
compareRecorded :: Maybe BlockFileVal -> Either NotYet Located -> Recorded
compareRecorded recorded = \case
  Left notYet -> Lost notYet
  Right located
    | Just val <- recorded ->
        if val.block == located.block && val.undo == located.undo then Holds else Moved val located
    | otherwise -> Unrecorded located

-- | The places of a block, for a log line.
describePlaces :: Place -> Maybe Place -> String
describePlaces block undo =
  describePlace block <> maybe ", no undo record" (\u -> ", undo record at " <> describePlace u) undo

describePlace :: Place -> String
describePlace p = printf "byte %d of file %d (%d bytes)" p.offset p.file p.size

-- | Whether the places of a block are durable: the node flushed after the
-- watch confirmed them, and never writes over them. A block that the
-- watch holds no answer for is not.
isDurable :: Shared -> BlockHash -> IO Bool
isDurable self hash = (== Just True) . (`durable` hash) <$> readMVar self.watch

-- | Forget the blocks of the answers of the watch that a test picks: those
-- that the settled files now hold, after a fold.
settleWhere :: Shared -> (BlockHash -> IO Bool) -> IO ()
settleWhere self gone = modifyMVar self.watch $ \w -> do
  hashes <- filterM gone (Map.keys w.answers)
  pure (settleWatch hashes w, ())
