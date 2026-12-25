-- |
-- Module      : Haskoin.Store.Node.Shared
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The watch of a node's files ("Haskoin.Store.Node.Watch") as the store
-- holds it: one watch for the life of the store, whether the places of
-- the store's chain were checked in the instance of the node that runs, and the
-- blocks of the node read where the node wrote them.
--
-- = The problem
--
-- A store keeps no block files of its own: it reads its node's
-- (@docs\/shared-files.md@). When the node announces a block, the store
-- takes it from the node's files, and records its places in its database.
-- After a crash the node can write other bytes at places that it had not
-- flushed. "Haskoin.Store.Node.Watch" knows which places are safe; this
-- module gives the follower ("Haskoin.Store.Follower") the few questions
-- that it asks of it, and keeps what one question learns for the next:
--
-- * where a block is, read and checked ('fetchBlock'): at the places that
--   the database recorded for it, when the node vouches for them, or
--   where the watch finds it;
-- * whether the node started again since the places of the store's chain
--   were last checked ('refresh', 'isChecked', 'markChecked'), by this
--   run of the store or by one before it ('openShared', 'checkedRun');
-- * the first block file that may not be left for good ('leftForGoodNow'),
--   which the follower records for the next start;
-- * what to do with a place that the database recorded ('checkRecorded').
--
-- = What it does not do
--
-- It writes nothing: neither in the node's folder, which it reads through
-- the watch and a t'BlockReader', nor in the database, which the follower
-- writes through its importer. It keeps durability in memory only, and
-- the follower writes in which instance of the node the places were
-- checked ("Haskoin.Store.Node.Checked"). It
-- keeps nothing for each block that the store took in: the database holds
-- the places, and the watch only what is needed to tell whether the node
-- vouches for them.
module Haskoin.Store.Node.Shared
  ( -- * The shared files
    Shared (..),
    SharedFailed (..),
    openShared,

    -- * Updates
    refresh,
    leftForGoodNow,
    FilesWitness,
    filesWitness,
    isChecked,
    checkedRun,
    startsSeen,
    markChecked,
    unmarkChecked,

    -- * Blocks
    Fetched (..),
    fetchBlock,
    checkBytes,
    placeOf,
    describeFetched,

    -- * Recorded places
    Recorded (..),
    compareRecorded,
    checkRecorded,
    ReadAhead,
    readRecorded,
    checkRecordedAhead,
    describePlaces,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, readMVar)
import Control.Exception (Exception (..), IOException, throwIO, try)
import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.Bytewise (decode)
import Data.Functor ((<&>))
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    KnownChain,
    Net,
    blockHashToHex,
    buildMerkleRoot,
    headerHash,
    txHash,
  )
import Haskoin.Store.BlockFiles (BlockReader (..), Kind (..), fileName, fileNumbers, readBlockBytes)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Node.Watch
  ( Asked (..),
    IndexStamp (..),
    Known,
    Located (..),
    NodeRun,
    NotYet (..),
    ReadAhead,
    RecordedPlaces (..),
    Spends,
    StampChange (..),
    Update (..),
    Watch (..),
    WatchFailure (..),
    WatchFolder (..),
    checkPlaces,
    deepen,
    describeNotYet,
    describeWatchFailure,
    durable,
    locateAhead,
    readAhead,
    readIndexStamp,
    sameUndo,
    startWatchKnowing,
    updateWatch,
    vouched,
  )
import Haskoin.Store.NodeFiles (Place (..))
import System.Directory (getFileSize, getModificationTime)
import System.FilePath ((</>))
import Text.Printf (printf)

-- | The node's files as the store holds them.
data Shared (n :: Net) = Shared
  { folder :: !(WatchFolder n),
    -- | reads blocks at their places, as the database reader does
    reader :: !(BlockReader n),
    -- | the coins that a block spends, as the store knows them, which tell
    -- its undo record from a sibling's ('Spends')
    spends :: !Spends,
    watch :: !(MVar Watch),
    -- | the starts of the node that updates saw, and whether the places of
    -- the store's chain were checked since the last one ('openShared',
    -- 'markChecked'): none is durable until they are
    checked :: !(IORef (Int, Bool))
  }

-- | A failure of the watch, thrown: the follower stops on it, for good
-- when it says that the folder was replaced or cut.
newtype SharedFailed = SharedFailed WatchFailure
  deriving (Show)

instance Exception SharedFailed where
  displayException (SharedFailed failure) = describeWatchFailure failure

-- | Start the watch of a node's files, from the first block file that may
-- not be left for good, with the places of the store's chain if an earlier
-- run of the store checked them: see 'startWatchKnowing'. They count as
-- checked ('isChecked') if the node still runs the instance in which they
-- were. The watch keeps every other record of
-- the files from that one. A folder of another network or that was replaced
-- fails here.
openShared :: WatchFolder n -> Int -> Maybe Known -> BlockReader n -> Spends -> IO (Either WatchFailure (Shared n))
openShared folder low known reader spends =
  startWatchKnowing folder low known >>= \case
    Left failure -> pure (Left failure)
    Right (started, taken) -> do
      watch <- newMVar started
      checked <- newIORef (0, taken)
      pure (Right Shared {folder, reader, spends, watch, checked})

-- | An update of the watch, at an event of the node: the walk of what the
-- node wrote since the last one. After a start of the node, the places of
-- the store's chain are to be checked again ('isChecked'). Throws
-- t'SharedFailed'.
refresh :: Shared n -> IO StampChange
refresh = refreshWith id

-- | The first block file that may not be left for good, as the watch
-- knows it now: it moves up as updates see the node's flushes.
leftForGoodNow :: Shared n -> IO Int
leftForGoodNow self = (.low) <$> readMVar self.watch

-- | 'refresh' of the watch changed first.
refreshWith :: (Watch -> Watch) -> Shared n -> IO StampChange
refreshWith change self = modifyMVar self.watch $ \w ->
  updateWatch self.folder (change w) >>= \case
    Left failure -> throwIO (SharedFailed failure)
    Right update -> do
      when (update.change == Reopened) $ atomicModifyIORef' self.checked (\(n, _) -> ((n + 1, False), ()))
      pure (update.watch, update.change)

-- | What the node's files are at a moment, as far as a walk could find
-- them otherwise: the stamp of the block index, and the size and the time
-- of the last change of each block and undo file from the first that is
-- not left for good. The node writes a record by growing a file, flushes
-- by writing its index, and starts again with a new manifest, and each
-- changes this, as does a file written over in place: the follower that
-- stopped on files that do not give a block walks again when it changes
-- ("Haskoin.Store.Follower").
data FilesWitness = FilesWitness !IndexStamp ![(Int, Maybe (Integer, UTCTime), Maybe (Integer, UTCTime))]
  deriving (Eq, Show)

-- | The node's files now, or 'Nothing' if they cannot be read.
filesWitness :: Shared n -> IO (Maybe FilesWitness)
filesWitness self = do
  low <- (.low) <$> readMVar self.watch
  readIndexStamp self.folder.index >>= \case
    Left _ -> pure Nothing
    Right stamp -> do
      seen <- try $ do
        numbers <- filter (>= low) <$> fileNumbers self.folder.blocks BlockFile
        mapM (\n -> (n,,) <$> stat BlockFile n <*> stat UndoFile n) numbers
      pure $ case seen of
        Left (_ :: IOException) -> Nothing
        Right files -> Just (FilesWitness stamp files)
  where
    -- 'Nothing' for a file that is not there: an undo file not begun yet
    stat kind n = do
      let path = self.folder.blocks.path </> fileName kind n
      try ((,) <$> getFileSize path <*> getModificationTime path) <&> \case
        Left (_ :: IOException) -> Nothing
        Right found -> Just found

-- | Whether the places that the database recorded for the store's chain were
-- checked in the instance of the node that updates last saw: by this run
-- of the store ('checkRecorded' for each, then 'markChecked'), or by an
-- earlier one ('openShared'). Until they are, the follower checks them at
-- its next walk.
isChecked :: Shared n -> IO Bool
isChecked self = snd <$> readIORef self.checked

-- | The instance of the node in which the places of the store's chain were
-- checked, 'Nothing' if they were not in the one that updates last saw. An
-- update that sees a start of the node meanwhile can only make it one that
-- ended, whose checks no later start of the store takes.
checkedRun :: Shared n -> IO (Maybe NodeRun)
checkedRun self = do
  w <- readMVar self.watch
  isChecked self <&> \ok -> if ok then Just w.stamp.run else Nothing

-- | The count of the starts of the node that updates saw, for
-- 'markChecked'.
startsSeen :: Shared n -> IO Int
startsSeen self = fst <$> readIORef self.checked

-- | Say that the places of the store's chain were checked, each with
-- 'checkRecorded', from a moment when 'startsSeen' gave this count:
-- nothing changes if the node started again since.
markChecked :: Shared n -> Int -> IO ()
markChecked self since = atomicModifyIORef' self.checked $ \(n, ok) -> ((n, ok || n == since), ())

-- | Say that the places of the store's chain are to be checked again: the
-- last check left out blocks that the node has now.
unmarkChecked :: Shared n -> IO ()
unmarkChecked self = atomicModifyIORef' self.checked $ \(n, _) -> ((n, False), ())

-- | Where a block that the node has is in its files:
-- 'Haskoin.Store.Node.Watch.locate', once more after an update if it is
-- not found, and once more after a walk again from the cursors
-- ('deepen'). The node writes a block and its undo
-- record before it makes the block part of its chain, so a block of its
-- chain that three looks do not find is a fault, not a wait. Throws
-- t'SharedFailed'.
--
-- The count given is what 'startsSeen' said before the caller asked the
-- node whether it has the block on its best chain, and the node said
-- yes: the block is the node's ('HeldByNode') if no update has seen a
-- start of the node since, and else may be one that the node forgot
-- ('MaybeForgotten'), whose look moves no cursor of the watch. Ask the
-- node first: a block that the node does not have is never looked for
-- here.
--
-- The places that the database recorded for the block, if any, are given
-- too: in a block file left for good, which the watch does not walk, the
-- block's is where the block is, and the undo record's is looked for by
-- its checksum ('Haskoin.Store.Node.Watch.locate').
placeOf :: (KnownChain n) => Shared n -> Int -> Maybe BlockFileVal -> BlockHash -> IO (Either NotYet Located)
placeOf self since recorded hash = fmap fst <$> placeRead self Nothing since recorded hash

-- | 'placeOf', with the block that the look read there, decoded and
-- checked ('Haskoin.Store.Node.Watch.locate'): for 'fetchBlock', which
-- then reads it no more.
placeRead ::
  (KnownChain n) =>
  Shared n ->
  Maybe (ReadAhead n) ->
  Int ->
  Maybe BlockFileVal ->
  BlockHash ->
  IO (Either NotYet (Located, Block n))
placeRead self early since recorded hash =
  look early >>= \case
    Right found -> pure (Right found)
    Left _ ->
      refresh self >> look Nothing >>= \case
        Right found -> pure (Right found)
        Left _ -> refreshWith deepen self >> look Nothing
  where
    look read' = modifyMVar self.watch $ \w -> do
      starts <- startsSeen self
      let asked = if starts == since then HeldByNode else MaybeForgotten
      locateAhead read' self.folder self.spends w asked places hash >>= \case
        Left failure -> throwIO (SharedFailed failure)
        Right (w', found) -> pure (w', found)
    places = recordedPlaces <$> recorded

recordedPlaces :: BlockFileVal -> RecordedPlaces
recordedPlaces val = RecordedPlaces {block = val.block, undo = val.undo}

-- | What 'fetchBlock' found.
data Fetched (n :: Net)
  = -- | the block, read at its place, and its places
    Fetched !(Block n) !Located
  | -- | the node's files do not hold the block with an undo record whose
    -- checksum fits it: why
    NotInFiles !NotYet
  | -- | the bytes at the place are not the block: what they are
    OtherBytes !Place !Text

-- | A block that the node has, read in its files at the places that the
-- database recorded for it, if the node vouches for them ('vouched'), or
-- else at those that the watch finds: its bytes must be a block of that hash whose transactions
-- hash to the Merkle root of its header. The node is trusted for what a
-- block holds (it validated it), but not to have kept the bytes that the
-- store reads in place: a disk, or a node started again over places that
-- it had not flushed, can change them, and the header alone would not
-- see a changed transaction. The count is that of 'placeOf'. Throws
-- t'SharedFailed'.
--
-- A block that the watch had to look for is the one that the look read and
-- checked (@placeRead@): it is not read again.
fetchBlock :: (KnownChain n) => Shared n -> Int -> Maybe BlockFileVal -> BlockHash -> IO (Fetched n)
fetchBlock self since recorded hash =
  atRecorded >>= \case
    Just fetched -> pure fetched
    Nothing ->
      -- the undo record is told by its shape or by the coins that the store
      -- holds, not by the one recorded ('Haskoin.Store.Node.Watch.locate'). The look
      -- read the block whole, with the checks of 'checkBytes': it is not
      -- read again
      let blockOnly val = BlockFileVal {block = val.block, undo = Nothing}
       in placeRead self Nothing since (blockOnly <$> recorded) hash <&> \case
            Left notYet -> NotInFiles notYet
            Right (located, block) -> Fetched block located
  where
    -- the places recorded, if the node vouches for them and they hold the
    -- block: a block that the store took back and takes again, which the
    -- node wrote once
    atRecorded = case recorded of
      Nothing -> pure Nothing
      Just val -> do
        w <- readMVar self.watch
        if not (vouched w val.block val.undo)
          then pure Nothing
          else
            checkPlaces self.folder hash val.block val.undo >>= \case
              Left _ -> pure Nothing
              Right header ->
                readBlockBytes self.reader val.block <&> \bytes -> case checkBytes hash bytes of
                  -- the node wrote the block there and nothing over it
                  -- since: the bytes changed under it
                  Left what -> Just (OtherBytes val.block what)
                  Right block ->
                    Just . Fetched block $
                      Located
                        { hash,
                          parent = header.prev,
                          block = val.block,
                          undo = val.undo,
                          txCount = length block.txs
                        }

-- | Whether bytes read at a place are the block of a hash: the block, or
-- what they are.
checkBytes :: (KnownChain n) => BlockHash -> Maybe ByteString -> Either Text (Block n)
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
describeFetched :: BlockHash -> Fetched n -> Text
describeFetched hash = \case
  Fetched _ _ -> "The block " <> blockHashToHex hash <> " was read in the node's files."
  NotInFiles notYet ->
    T.unwords
      [ T.pack (describeNotYet hash notYet),
        "The node has it on its chain, and writes a block and its undo record before that:",
        "its files are damaged, or are not those of the node that the store follows.",
        "The store looks again once the node's files or its best block change, or at a new session of the link."
      ]
  OtherBytes place what ->
    T.unwords
      [ "The bytes of block",
        blockHashToHex hash,
        "at",
        T.pack (describePlace place),
        "of the node's block files",
        what <> ":",
        "the node's files changed under the store, which looks again once they or the node's best block change,",
        "or at a new session of the link."
      ]

-- | What a place that the database recorded for a block is to the watch.
data Recorded
  = -- | the watch finds the block there
    Holds
  | -- | the watch finds it, and the database recorded no places for it:
    -- the genesis block of a new database, which the store writes itself
    Unrecorded !Located
  | -- | the watch finds it at the place recorded, and its undo record at
    -- another place that holds the same bytes as the one recorded: a twin,
    -- the record of a sibling of the same parent that spends the same
    -- coins, which the node wrote first. Either is the block's undo data;
    -- the place found is the first copy, which lies before any leftover of
    -- a past instance of the node ('checkRecorded')
    Twin !BlockFileVal !Located
  | -- | the watch finds it at other places than those recorded: the
    -- recorded ones no longer hold it, or hold a leftover of a past
    -- instance of the node, or a record of other coins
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

-- | The places recorded for a block, if any, against what the node's files
-- hold. Places that the node vouches for are checked where they are, with
-- no walk; a durable place that no longer holds the block fails
-- ('DurableMoved'), once the places were checked since the node started
-- ('isChecked'): before that, it can be a place recorded in a past
-- instance, which the node wrote over before a later flush. Any other is
-- looked for ('placeOf', with its count): ask the node first, and check
-- only the blocks that it has on its best chain. Throws t'SharedFailed'.
--
-- A recorded undo record that the look does not give, at the same place
-- of the block, is a 'Twin' when it holds the same bytes as the one found:
-- after a reorganisation between two blocks of one parent that spend the
-- same coins (two blocks of a coinbase only, on a test network), each has
-- a record of those bytes, and the look gives the first. Nothing moved,
-- and the store says nothing; it takes the place found, the first copy,
-- since the recorded one can be a leftover of a past instance of the node
-- that the node is about to write over, as for a block. A twin is not
-- 'Moved': that would warn at every start after such a reorganisation.
checkRecorded :: (KnownChain n) => Shared n -> Int -> BlockHash -> Maybe BlockFileVal -> IO Recorded
checkRecorded self = checkRecordedAhead self Nothing

-- | Read a block at the places recorded for it, before the check of them
-- ('checkRecordedAhead'): the part of the check that needs nothing of the
-- watch, so several can run at once ('readAhead').
readRecorded :: (KnownChain n) => Shared n -> BlockHash -> BlockFileVal -> IO (Maybe (ReadAhead n))
readRecorded self hash = readAhead self.folder hash . recordedPlaces

-- | 'checkRecorded', with what 'readRecorded' gave for the same places, if
-- anything. Only the first look takes it: one after an update of the watch
-- reads the files again.
checkRecordedAhead ::
  (KnownChain n) =>
  Shared n ->
  Maybe (ReadAhead n) ->
  Int ->
  BlockHash ->
  Maybe BlockFileVal ->
  IO Recorded
checkRecordedAhead self early since hash recorded = case recorded of
  Nothing -> look
  Just val -> do
    w <- readMVar self.watch
    ok <- isChecked self
    if not (vouched w val.block val.undo)
      then look
      else
        checkPlaces self.folder hash val.block val.undo >>= \case
          Right _ -> pure Holds
          Left problem
            | ok && durable w val.block val.undo -> throwIO (SharedFailed (DurableMoved hash problem))
            | otherwise -> look
  where
    look =
      compareRecorded recorded . fmap fst <$> placeRead self early since recorded hash >>= \case
        Moved val located
          | val.block == located.block,
            Just u <- val.undo,
            Just v <- located.undo ->
              sameUndo self.folder located.parent u v <&> \same ->
                if same then Twin val located else Moved val located
        other -> pure other
