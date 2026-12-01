{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.Spenders
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Step 3 of the first build: the table of blocks, the file of spenders,
-- and one bit for each output that says whether it is unspent. This is
-- the input and output of the step. Its files and its marker are in
-- "Haskoin.Store.Settled.Build.SpendersFiles", its ranges and their memory in
-- "Haskoin.Store.Settled.Build.SpendersPlan", and the work for each spend
-- record in the spend kernel, "Haskoin.Store.Settled.Kernel.Spend", by the
-- rules of "Haskoin.Store.Settled.Build.SpendJoin".
--
-- == What it does
--
-- 'spendersToFiles' reads what step 2 left, and the map of the chain. It
-- reads blocks of the node's files only for a spend of twins (below).
-- It writes the table of blocks
-- ("Haskoin.Store.Settled.Build.BlocksFile") while its tasks run: they work
-- from the same counts, in memory, and not from the file. For each
-- range of heights of step 2, a task:
--
-- * loads the starts of the ids and the places of the transactions of
--   the range, and makes an index of them;
-- * reads the spend records of the range, a piece at a time, and writes
--   the number of each spender at the place of its output, in a part of
--   the file of spenders that it holds in memory;
-- * sets the bits of the outputs of the range that have no spender;
-- * writes its part of the file of spenders, in one piece.
--
-- The outputs of a range of heights follow each other in the file, so
-- the parts of the tasks do not overlap, and no write is at a random
-- place. As many tasks run at once as the processors and the memory
-- allow, by the true counts of each range.
--
-- == The chain
--
-- The step takes the tip of its chain from the marker of step 2, and
-- the chain that ends there from the map that it is given
-- ("Haskoin.Store.Settled.Build.Tip"). It never takes the best chain of the
-- map: the node has new blocks since step 2, and the files of step 2
-- know nothing of them. A map whose blocks or undo records are at other
-- places than when step 2 read them, as after a reindex, stops the
-- step: the table of blocks would name the old places, and step 2 must
-- run again.
--
-- == The bits at the border of two ranges
--
-- The bits of the chain are one array, which every task writes to. A
-- task writes the bytes whose 8 outputs are all of its range with no
-- lock: no other task has a bit there. The first and the last outputs
-- of a range can share a byte with the range before or after: these
-- bits, 14 at most for a range, are set by one task at a time.
--
-- == Two transactions with the same start of id
--
-- A record whose block has two transactions with its start of id stops
-- the join of its task. The task reads the two blocks in the node's
-- files, places the spender by the whole ids
-- ("Haskoin.Store.Settled.Build.Twins"), and goes on. Mainnet has no such
-- block up to height 978,169.
--
-- Mainnet has two pairs of coinbase transactions with the same id, in
-- blocks 91,722 and 91,880, and in blocks 91,812 and 91,842. A spend of
-- such an output has the height of the later block in the undo data,
-- so the later output gets the spender. The earlier output of each
-- pair can never have one, and its bit says unspent for ever, though
-- the node does not count it among its unspent outputs: a reader of
-- the bits that sums what an address holds must know these two
-- outputs. None of the four is spent at height 978,169.
--
-- == A build that stops
--
-- The marker is written last, after every file was written to the
-- drive, under another name, then renamed. A run that finds the marker
-- of the tip of step 2 does nothing. Any other run first reads what it
-- needs of step 2, and looks at the size of each file that it reads:
-- the marker of step 2 must not say that the build deleted a part that
-- the step reads, the totals of the blocks and the undo records of the
-- doubts are read whole, and each other file must have the size that
-- the marker gives it. A step that cannot run stops there, and deletes
-- nothing. Then it starts step 3 from nothing: it deletes the manifest
-- and the marker of step 4, then its own marker, then the folder
-- @spenders@ of the build folder, and @spenders.dat@ and @blocks.dat@
-- of the index folder ('Haskoin.Store.Settled.Build.Step.startOver'). It
-- deletes nothing of step 2: the first build deletes the spend records
-- when the step is complete.
--
-- == A spend that is refused
--
-- Every spend record is checked against the transactions of the chain,
-- by the rules of "Haskoin.Store.Settled.Build.SpendJoin". The first one that
-- is refused stops the build with a t'SpendersFailure' that names it:
-- an index with a wrong spender answers wrong. The files that were
-- written stay, with no marker, for the next run to delete.
--
-- An 'IOError', such as a drive that is full, is thrown as it is.
module Haskoin.Store.Settled.Build.Spenders
  ( -- * The step
    spendersToFiles,
    Spent (..),
    SpendersCost (..),

    -- * A build that stops
    SpendersFailure (..),
    RefusedSpend (..),
    TxPosition (..),
    describeSpendersFailure,
  )
where

import Control.Concurrent.Async (concurrently)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (Exception, bracket, throwIO, try)
import Control.Monad (forM, forM_, unless, void)
import Data.ByteString qualified as BS
import Data.ByteString.Short (fromShort)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.Monoid (Sum (..))
import Data.Serialize (decode)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word8)
import Foreign.Marshal.Alloc (callocBytes, free)
import Foreign.Marshal.Utils (fillBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekByteOff, sizeOf)
import Haskoin.Block.Common (Block (..), BlockHash, BlockHeight, blockHashToHex)
import Haskoin.Store.Settled.Build.BlocksFile (blockEntries, runningCounts)
import Haskoin.Store.Settled.Build.Drive (createFlat, readAt, sizesDiffer, syncFile, syncFolder, timed, withFd, withMemory, writeAt, writeDurably, writeDurablyWith)
import Haskoin.Store.Settled.Build.ScanFiles (Marker (..), RecordKind (Spends), ScanFolders (..), ScanPart (..), bucketFile, partFiles, readMarker, readSettled, storedRecords, totalsFile, txIdsFile, txsFile)
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..))
import Haskoin.Store.Settled.Build.SpendJoin (IndexError, RangeBlocks (..), SpendRefusal (..), Stop (..))
import Haskoin.Store.Settled.Build.SpendersFiles
import Haskoin.Store.Settled.Build.SpendersPlan (RangeWork (..), blocksOfRange, pieceRecords, rangeMemory, rangeWorks, sharedMemory, taskShare)
import Haskoin.Store.Settled.Build.Tasks (Room, inThreads, newRoom, withRoom)
import Haskoin.Store.Settled.Build.Step (Settings (..), Step (SpendersStep), deletedInput, describeDeleted, startOver)
import Haskoin.Store.Settled.Build.Tip (ChainGone (..), markedChain)
import Haskoin.Store.Settled.Build.Twins (Twin (..), hasOutput, spentTwin, twinsNamed)
import Haskoin.Store.Settled.Build.UnspentBits (markUnspent, packUnspent)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry, encodeEntry, entrySize)
import Haskoin.Store.Settled.Kernel.Spend (indexTxs, joinSpends, placeSpender, slotCount, slotSize, spendSize, spenderAt)
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder, readBlock)
import Haskoin.Validation.NodeFiles.ChainMap (BlockTree, ChainBlock (..), ChainMap, LinkedBlock (..), Pairing, chainBlock)
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..), IdPrefix (..), SpendRecord (..), TxPlace)
import Haskoin.Util (encodeHex)
import System.Posix.IO (OpenFileFlags (..), OpenMode (ReadOnly, WriteOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Unistd (fileSynchronise)
import Text.Printf (printf)

-- | A step 3 that is complete.
data Spent = Spent
  { -- | what the step leaves for the steps after it
    marker :: !SpendersMarker,
    -- | What the step cost. 'Nothing' when the files of this chain were
    -- there, complete, and nothing was done.
    cost :: !(Maybe SpendersCost)
  }
  deriving (Eq, Show)

-- | What a run of step 3 cost. The times are in seconds. Those of the
-- tasks are summed over the threads, so their sum is above the time
-- that the step took.
data SpendersCost = SpendersCost
  { -- | the bytes read from the files of step 2
    bytesRead :: !Int,
    -- | the bytes written: the table of blocks, the file of spenders
    -- and the bits
    bytesWritten :: !Int,
    -- | the time of the reads of the files of step 2
    reading :: !Double,
    -- | the time of the indexes of the transactions
    indexing :: !Double,
    -- | the time of the join of the spend records, with the fill of
    -- the parts of the file of spenders before it
    joining :: !Double,
    -- | the time of the bits of the unspent outputs
    packing :: !Double,
    -- | the time of the writes of the parts of the file of spenders
    writing :: !Double,
    -- | The time, not summed, of the table of blocks, which is written
    -- to the drive while the tasks run.
    tabling :: !Double,
    -- | The time, not summed, of the end of the step: the last writes
    -- to the drive, the bits and the marker.
    finishing :: !Double,
    -- | The transactions that share the first 8 bytes of their id with
    -- a transaction before them in their block.
    twins :: !Int,
    -- | the spend records whose transaction was found by its whole id,
    -- in the node's files
    twinSpends :: !Int,
    -- | the ranges of heights: the tasks of the step
    ranges :: !Int,
    -- | the memory, in bytes, that the tasks shared
    -- ('Haskoin.Store.Settled.Build.SpendersPlan.sharedMemory')
    shared :: !Int,
    -- | the memory, in bytes, of the task that held the most
    largestTask :: !Int,
    -- | the most tasks that ran at once
    mostAtOnce :: !Int
  }
  deriving (Eq, Show)

-- | The costs of two parts of a run.
instance Semigroup SpendersCost where
  a <> b =
    SpendersCost
      { bytesRead = a.bytesRead + b.bytesRead,
        bytesWritten = a.bytesWritten + b.bytesWritten,
        reading = a.reading + b.reading,
        indexing = a.indexing + b.indexing,
        joining = a.joining + b.joining,
        packing = a.packing + b.packing,
        writing = a.writing + b.writing,
        tabling = a.tabling + b.tabling,
        finishing = a.finishing + b.finishing,
        twins = a.twins + b.twins,
        twinSpends = a.twinSpends + b.twinSpends,
        ranges = a.ranges + b.ranges,
        shared = max a.shared b.shared,
        largestTask = max a.largestTask b.largestTask,
        mostAtOnce = max a.mostAtOnce b.mostAtOnce
      }

-- | The cost of nothing.
instance Monoid SpendersCost where
  mempty = SpendersCost 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0

-- | Where a transaction is in the chain, for a message.
data TxPosition = TxPosition
  { -- | the height of its block
    height :: !BlockHeight,
    -- | its index in the block: 0 for the coinbase
    index :: !Int
  }
  deriving (Eq, Show)

-- | A spend record that the step refused.
data RefusedSpend = RefusedSpend
  { spend :: !SpendRecord,
    refusal :: !SpendRefusal,
    -- | Where the spender is. 'Nothing' when its number is not one of
    -- the chain.
    spender :: !(Maybe TxPosition),
    -- | where the transaction is that spends the output already, for an
    -- output that is spent twice
    earlier :: !(Maybe TxPosition)
  }
  deriving (Eq, Show)

-- | Why step 3 stopped.
data SpendersFailure
  = -- | Step 2 is not complete in these folders: it left no marker.
    ScanNotComplete
  | -- | The tip of the marker of step 2, this block, is not in the map
    -- of the node's files, or a block before it has no undo record
    -- there: the files of the node are not those that were scanned.
    TipNotInFiles !BlockHeight !BlockHash
  | -- | The chain that ends with this block is in the node's files, and
    -- a block or an undo record of it is at another place than when
    -- step 2 read it: the node was reindexed.
    BlocksMoved !BlockHeight !BlockHash
  | -- | The build deleted this part of the files of step 2, which the
    -- step reads, when a run of the step before was complete: step 2
    -- must run again.
    InputDeleted !ScanPart
  | -- | The files of step 2 are not what its marker says, or not those
    -- of the chain of the map: the text says what differs.
    ScanFilesDiffer !String
  | -- | a spend record does not fit the chain
    SpendRefused !RefusedSpend
  | -- | The block at this height could not be read again from the
    -- node's files, for the whole ids of its transactions: the text
    -- says why.
    BlockNotRead !BlockHeight !String
  deriving (Eq, Show)

instance Exception SpendersFailure

-- | A failure as a message for the user of the indexer.
describeSpendersFailure :: SpendersFailure -> String
describeSpendersFailure = \case
  ScanNotComplete -> "The scan of the blocks is not complete: its marker is not in the build folder."
  TipNotInFiles height hash ->
    printf
      "The files of the build describe the chain that ends with block %d (%s), and the files of the node do not hold that chain any more. The build must start again from the scan of the blocks."
      height
      (blockHashToHex hash)
  BlocksMoved height hash ->
    printf
      "The files of the build describe the chain that ends with block %d (%s), and the node's files hold its blocks or their undo data at other places now: the node was reindexed. The build must start again from the scan of the blocks."
      height
      (blockHashToHex hash)
  InputDeleted part -> describeDeleted part
  ScanFilesDiffer what -> "The files of the build are not what the scan of the blocks left: " <> what
  BlockNotRead height why -> printf "Block %d could not be read again from the files of the node: %s" height why
  SpendRefused refused -> case refused.refusal of
    HeightOutside ->
      printf "A spend record of an output of block %d is in the file of another range of heights. The files of the build are not what the scan of the blocks left." refused.spend.height
    UnknownSpender ->
      printf
        "A spend record of an output of block %d names transaction number %d as its spender, and the chain has fewer transactions. The files of the build are not what the scan of the blocks left."
        refused.spend.height
        refused.spend.spender
    NoTransaction -> spent refused "a" <> printf ", and block %d has no such transaction. " refused.spend.height <> undoWrong
    NoOutput -> spent refused "the" <> printf ", and that transaction has no output %d. " refused.spend.output <> undoWrong
    SpentTwice number -> spent refused "the" <> ", which " <> maybe (printf "transaction number %d" number) position refused.earlier <> " spends too. " <> undoWrong
  where
    spent :: RefusedSpend -> String -> String
    spent refused article =
      printf
        "%s spends output %d of %s transaction of block %d whose id ends with %s"
        (capital (maybe (printf "transaction number %d" refused.spend.spender) position refused.spender))
        refused.spend.output
        article
        refused.spend.height
        (idEnd refused.spend.txid)
    position :: TxPosition -> String
    position at = printf "the transaction at index %d of block %d" at.index at.height
    capital = \case
      't' : rest -> 'T' : rest
      text -> text
    undoWrong = "The undo data of the node does not fit its blocks: run the node once with -reindex, which writes its undo files again, then start the indexer again."
    -- The node prints an id as the reverse of its bytes, so the start
    -- of the bytes is the end of the id
    idEnd (IdPrefix bytes) = T.unpack (encodeHex (BS.reverse (fromShort bytes)))

-- | Step 3 of the first build, on the files of a complete step 2, with
-- the tree and the pairing of a survey of the node's files
-- ('Haskoin.Store.Settled.Node.BlocksFolder.Survey'). See the head of the
-- module.
--
-- The action is called with the rank of each range of heights when its
-- task is done, by one thread at a time: for a caller that shows
-- progress.
spendersToFiles :: Settings -> BlocksFolder -> BlockTree -> Pairing -> (Int -> IO ()) -> IO (Either SpendersFailure Spent)
spendersToFiles settings node tree pairing report =
  readMarker settings.folders >>= \case
    Nothing -> pure (Left ScanNotComplete)
    Just scanned ->
      readSpendersMarker settings.folders >>= \case
        Just marker | marker.tipHeight == scanned.tipHeight && marker.tipHash == scanned.tipHash -> pure (Right (Spent marker Nothing))
        _ -> try $ do
          -- Before anything is deleted: a step that cannot run leaves
          -- the folders as they are
          chain <- either (throwIO . gone scanned) pure (markedChain scanned tree pairing)
          forM_ (deletedInput SpendersStep scanned) (throwIO . InputDeleted)
          maybe (pure ()) (throwIO . ScanFilesDiffer) =<< sizesDiffer (inputFiles settings.folders scanned)
          inputs <- readInputs settings.folders scanned chain
          startOver settings.folders SpendersStep
          (marker, cost) <- spendersFromNothing settings node scanned chain inputs report
          pure (Spent marker (Just cost))
  where
    gone scanned = \case
      TipGone _ -> TipNotInFiles scanned.tipHeight scanned.tipHash
      PlacesMoved -> BlocksMoved scanned.tipHeight scanned.tipHash

-- | The files of step 2 that step 3 reads, each with the count of its
-- bytes, which the marker of step 2 gives: the places of the
-- transactions, the totals of the blocks, the starts of the ids and the
-- spend records of each range of heights.
inputFiles :: ScanFolders -> Marker -> [(FilePath, Int)]
inputFiles folders scanned =
  [ (txsFile folders, sizeOf (undefined :: TxPlace) * scanned.transactions),
    (totalsFile folders, sizeOf (undefined :: BlockResult) * (fromIntegral scanned.tipHeight + 1))
  ]
    <> concatMap (partFiles folders scanned) [IdStarts, SpendRecords]

-- | What step 3 reads of step 2 in memory, before it writes anything.
data Inputs = Inputs
  { -- | the totals of each block, by height
    totals :: !(VS.Vector BlockResult),
    -- | the record of each block of the table of blocks, built as it is
    -- read
    entries :: [BlockEntry],
    -- | the number of the first transaction and of the first output of
    -- each block, by height, and the count of the chain
    firstTxs :: !(VU.Vector Int),
    firstOutputs :: !(VU.Vector Int),
    -- | the work of each range of heights
    works :: ![RangeWork]
  }

-- | Reads the totals of the blocks and the undo records of the blocks
-- of doubts, and checks them against the chain and the marker of step
-- 2. Throws 'ScanFilesDiffer' with what differs.
readInputs :: ScanFolders -> Marker -> ChainMap -> IO Inputs
readInputs folders scanned chain = do
  totals <- maybe (differ "the file of the totals does not hold whole records") pure . storedRecords =<< BS.readFile (totalsFile folders)
  settled <- either (differ . ("the undo records of the blocks of doubts: " <>)) pure =<< readSettled folders
  entries <- either differ pure (blockEntries chain settled totals)
  let firstTxs = runningCounts (.txCount) totals
      firstOutputs = runningCounts (.outputCount) totals
  forM_ [("transactions", VU.last firstTxs, scanned.transactions), ("outputs", VU.last firstOutputs, scanned.outputs), ("spend records", VS.foldl' (\total block -> total + block.spendCount) 0 totals, VU.sum scanned.spendCounts)] $ \(what, summed, marked) ->
    unless (summed == marked) . differ $ printf "the totals of the blocks have %d %s, and the marker of the scan %d" summed (what :: String) marked
  works <- either differ pure (rangeWorks scanned.heightRanges scanned.spendCounts firstTxs firstOutputs)
  pure Inputs {totals, entries, firstTxs, firstOutputs, works}
  where
    differ :: String -> IO a
    differ = throwIO . ScanFilesDiffer

-- | What the tasks of a run share.
data Run = Run
  { folders :: !ScanFolders,
    node :: !BlocksFolder,
    -- | the chain of the build, for the place of a block
    chain :: !ChainMap,
    -- | the count of the transactions of the chain
    chainTxs :: !Word32,
    -- | the number of the first transaction of each block, by height,
    -- and the count of the chain
    firstTxs :: !(VU.Vector Int),
    -- | the same for the outputs
    firstOutputs :: !(VU.Vector Int),
    -- | the bits of the unspent outputs of the chain
    bits :: !(Ptr Word8),
    -- | held by the task that sets bits at the border of its range
    borders :: !(MVar ()),
    -- | the memory that the tasks share, in bytes, and how much is free
    shared :: !Int,
    room :: !Room
  }

-- | Step 3 for the chain of the marker of step 2, with what it read of
-- step 2, in folders that hold nothing of the step: its marker, which
-- is on the drive, and what it cost.
spendersFromNothing :: Settings -> BlocksFolder -> Marker -> ChainMap -> Inputs -> (Int -> IO ()) -> IO (SpendersMarker, SpendersCost)
spendersFromNothing settings node scanned chain Inputs {totals, entries, firstTxs, firstOutputs, works} report = do
  let blocks = VS.length totals
      outputs = VU.last firstOutputs
      spends = VU.sum scanned.spendCounts
  let writeTable = writeDurablyWith (blocksFile folders) $ \file ->
        forM_ entries (either (differ . ("a block has no record in the table of blocks: " <>)) (BS.hPut file) . encodeEntry)
  createFlat (spendersFile folders) (4 * outputs)
  bracket (callocBytes (max 1 (unspentBytes outputs))) free $ \bits -> do
    borders <- newMVar ()
    let shared = sharedMemory settings.machine outputs blocks
    gate <- newRoom shared
    let run = Run {folders, node, chain, chainTxs = fromIntegral (VU.last firstTxs), firstTxs, firstOutputs, bits, borders, shared, room = gate}
    -- A failure of one of the two stops the other
    (((), tabling), (unspent, cost)) <- concurrently (timed writeTable) (runTasks run (max 1 (min settings.machine.processors (length works))) works report)
    let marker = SpendersMarker {tipHeight = scanned.tipHeight, tipHash = scanned.tipHash, outputs, spent = spends, unspent}
    unless (unspent + spends == outputs) . differ $
      printf "%d outputs have no spender and %d have one, of %d outputs" unspent spends outputs
    ((), finishing) <- timed $ do
      syncFile (spendersFile folders)
      bracket (openFd (unspentFile folders) WriteOnly defaultFileFlags {creat = Just 0o644, exclusive = True}) closeFd $ \descriptor -> do
        writeAt (unspentFile folders) descriptor 0 bits (unspentBytes outputs)
        fileSynchronise descriptor
      mapM_ syncFolder [folders.index, spendersFolder folders]
      writeDurably (spendersMarkerFile folders) (encodeSpendersMarker marker)
    pure (marker, cost <> mempty {bytesWritten = entrySize * blocks + unspentBytes outputs, tabling, finishing, shared})
  where
    folders = settings.folders
    differ :: String -> IO a
    differ = throwIO . ScanFilesDiffer

-- | Runs the tasks of the ranges, this count of them at once at most,
-- and gives the count of the outputs with no spender and what the tasks
-- cost.
--
-- Each thread takes the next range, waits until the memory of its task
-- is free, and gives it back when the task ends, however it ends.
runTasks :: Run -> Int -> [RangeWork] -> (Int -> IO ()) -> IO (Int, SpendersCost)
runTasks run threads works report = do
  running <- newIORef (0 :: Int)
  reporting <- newMVar ()
  let counted change = atomicModifyIORef' running (\tasks -> (tasks + change, tasks + change))
      task () work = do
        let share = taskShare run.shared work
        (mostAtOnce, (found, spent)) <- withRoom run.room share $
          bracket (counted 1) (const (counted (-1))) (\tasks -> (tasks,) <$> rangeTask run work)
        withMVar reporting (const (report work.range))
        pure (Sum found, spent <> mempty {ranges = 1, largestTask = rangeMemory work, mostAtOnce})
  -- The ranges need no order: a thread waits for its memory inside its
  -- task, and a smaller range can pass a larger one that waits
  (Sum unspent, cost) <- inThreads threads works (const (pure ())) ($ ()) task
  pure (unspent, cost)

-- | The task of one range: see the head of the module. Gives the count
-- of the outputs of the range that have no spender, and what the task
-- cost. Throws the t'SpendersFailure' of the first record that is
-- refused.
rangeTask :: Run -> RangeWork -> IO (Int, SpendersCost)
rangeTask run work =
  withMemory (slotSize * slots) $ \table -> do
    cost <- newIORef mempty
    indexRange run work blocks table slots cost
    withMemory (4 * work.outputs) $ \part -> do
      -- Every byte of an output with no spender is ff
      ((), filling) <- timed (fillBytes part 0xff (4 * work.outputs))
      modifyIORef' cost (<> mempty {joining = filling})
      joinRange run work blocks table slots (castPtr part) cost
      (unspent, packing) <- timed $ do
        whole <- packUnspent (castPtr part) work.firstOutput work.outputs run.bits
        border <- withMVar run.borders (const (markUnspent (castPtr part) work.firstOutput work.outputs run.bits))
        pure (whole + border)
      ((), writing) <- timed . withFd path WriteOnly $ \descriptor ->
        writeAt path descriptor (4 * work.firstOutput) part (4 * work.outputs)
      spent <- readIORef cost
      pure (unspent, spent <> mempty {bytesWritten = 4 * work.outputs, packing, writing})
  where
    blocks = blocksOfRange run.firstTxs run.firstOutputs work
    slots = slotCount work.txs
    path = spendersFile run.folders

-- | Loads the starts of the ids and the places of the transactions of a
-- range and fills its index. The two arrays are freed when the index
-- is made.
indexRange :: Run -> RangeWork -> RangeBlocks -> Ptr Word8 -> Int -> IORef SpendersCost -> IO ()
indexRange run work blocks table slots cost =
  withMemory size $ \ids -> withMemory size $ \places -> do
    ((), reading) <- timed $ do
      load (txIdsFile run.folders) ids
      load (txsFile run.folders) places
    (indexed, indexing) <- timed (indexTxs blocks ids places slots table)
    twins <- either (throwIO . ScanFilesDiffer . unindexed) pure indexed
    modifyIORef' cost (<> mempty {bytesRead = 2 * size, reading, indexing, twins})
  where
    size = 8 * work.txs
    load path memory = withFd path ReadOnly (\descriptor -> readAt path descriptor (8 * work.firstTx) memory size)
    unindexed :: IndexError -> String
    unindexed why = printf "the transactions of the range of heights %d could not be indexed: %s" work.range (show why)

-- | Reads the spend records of a range, a piece at a time, and joins
-- each piece with the index of the range.
joinRange :: Run -> RangeWork -> RangeBlocks -> Ptr Word8 -> Int -> Ptr Word32 -> IORef SpendersCost -> IO ()
joinRange run work blocks table slots part cost =
  withFd path ReadOnly $ \descriptor ->
    withMemory (spendSize * pieceRecords) $ \piece ->
      forM_ [0, pieceRecords .. work.spends - 1] $ \from -> do
        let count = min pieceRecords (work.spends - from)
        ((), reading) <- timed (readAt path descriptor (spendSize * from) piece (spendSize * count))
        (twinSpends, joining) <- timed (joinPiece piece count 0 0)
        modifyIORef' cost (<> mempty {bytesRead = spendSize * count, reading, joining, twinSpends})
  where
    path = bucketFile run.folders Spends work.range
    -- Joins the records of a piece from a rank, and gives the count of
    -- those that the whole ids settled
    joinPiece :: Ptr Word8 -> Int -> Int -> Int -> IO Int
    joinPiece piece count from settled = do
      (placed, stop) <- joinSpends blocks run.chainTxs table slots (piece `plusPtr` (spendSize * from)) (count - from) part
      case stop of
        Nothing -> pure settled
        Just stopped -> do
          spend <- peekByteOff piece (spendSize * (from + placed)) :: IO SpendRecord
          case stopped of
            Refused refusal -> refuse run spend refusal
            Twins -> do
              settleTwins run blocks part spend
              joinPiece piece count (from + placed + 1) (settled + 1)

-- | Places the spender of a record that names twins: reads the block
-- that made the output and the block of the spender in the node's
-- files, and takes the first transaction that the whole ids allow
-- ("Haskoin.Store.Settled.Build.Twins") and that has no spender yet.
settleTwins :: Run -> RangeBlocks -> Ptr Word32 -> SpendRecord -> IO ()
settleTwins run blocks part spend = do
  made <- nodeBlock run spend.height
  let at = positionOf run.firstTxs spend.spender
  spending <- nodeBlock run at.height
  spender <- case drop at.index spending.txs of
    tx : _ -> pure tx
    [] -> throwIO (BlockNotRead at.height ("it has no transaction at index " <> show at.index))
  let base = fromIntegral (blocks.outputStarts VS.! fromIntegral (spend.height - blocks.firstHeight)) :: Int
      slot twin = base + twin.position + fromIntegral spend.output
  -- A twin without the output has no slot of it to read
  twins <- forM (twinsNamed spend made spender) $ \twin ->
    (twin,) <$> if hasOutput spend.output twin then spenderAt part (slot twin) else pure Nothing
  either (refuse run spend) (\twin -> void (placeSpender part (slot twin) spend.spender)) (spentTwin spend.output twins)

-- | The block at a height, read again from the node's files at the
-- place that the map of the chain gives it, and decoded. Throws when
-- the bytes there are not that block.
nodeBlock :: Run -> BlockHeight -> IO Block
nodeBlock run height = do
  mapped <- maybe (unread "the chain of the build has no block at this height") pure (chainBlock run.chain height)
  block <- either unread pure . decode =<< readBlock run.node mapped.block.place
  unless (block.header == mapped.block.header) (unread "the node's file holds another block at its place")
  pure block
  where
    unread :: String -> IO a
    unread = throwIO . BlockNotRead height

-- | Stops the build with a spend record that is refused.
refuse :: Run -> SpendRecord -> SpendRefusal -> IO a
refuse run spend refusal =
  throwIO . SpendRefused $
    RefusedSpend
      { spend,
        refusal,
        spender = if spend.spender < run.chainTxs then Just (positionOf run.firstTxs spend.spender) else Nothing,
        earlier = case refusal of
          SpentTwice number | number < run.chainTxs -> Just (positionOf run.firstTxs number)
          _ -> Nothing
      }

-- | Where a transaction number of the chain is: the last block whose
-- first transaction is not above it, by a search by halves in the
-- numbers of the first transactions.
positionOf :: VU.Vector Int -> Word32 -> TxPosition
positionOf firstTxs number = TxPosition {height = fromIntegral block, index = tx - firstTxs VU.! block}
  where
    tx = fromIntegral number
    block = search 0 (VU.length firstTxs - 1)
    -- The block is from low, whose first transaction is not above the
    -- number, to before high
    search low high
      | high - low <= 1 = low
      | firstTxs VU.! middle <= tx = search middle high
      | otherwise = search low middle
      where
        middle = (low + high) `div` 2
