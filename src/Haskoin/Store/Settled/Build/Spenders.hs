-- |
-- Module      : Haskoin.Store.Settled.Build.Spenders
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Step 3 of the first build: the table of blocks, the file of spenders,
-- and one bit for each output that says whether it is unspent. This is
-- the input and output of the step. Its files are in
-- "Haskoin.Store.Settled.Build.SpendersFiles", its ranges and their memory in
-- "Haskoin.Store.Settled.Build.SpendersPlan", and the work for each spend
-- record in the spend kernel, "Haskoin.Store.Settled.Kernel.Spend", by the
-- rules of "Haskoin.Store.Settled.Build.SpendJoin".
--
-- == What it does
--
-- 'spendersToFiles' reads what step 2 left, and the chain. It
-- reads blocks of the node's files only for a spend of twins (below).
-- It writes the table of blocks
-- ("Haskoin.Store.Settled.Build.BlocksFile") while its tasks run: they work
-- from the same counts, in memory, and not from the file. For each
-- range of heights of step 2, a task:
--
-- * takes the start of the id and the place of each transaction of the
--   range from the rows that step 2 wrote, and makes an index of them;
-- * reads the spend records of the range, some pieces at a time, and writes
--   each spender, with its input, at the place of its output, in a part
--   of the file of spenders that it holds in memory;
-- * sets the bits of the outputs of the range that have no spender;
-- * writes its part of the file of spenders, in one piece, with the most
--   significant byte of each number first, as the table of the database
--   has it.
--
-- The outputs of a range of heights follow each other in the files, so
-- the parts of the tasks do not overlap, and no write is at a random
-- place. As many tasks run at once as the processors and the memory
-- allow, by the true counts of each range.
--
-- == The chain
--
-- The step is given the chain that step 2 scanned, with what step 2
-- left. It never takes the best chain of a map: the node has new blocks
-- since step 2, and the files of step 2 know nothing of them.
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
-- ("Haskoin.Store.Settled.Build.Twins"), and goes on.
--
-- Mainnet has two pairs of coinbase transactions with the same id, in
-- blocks 91,722 and 91,880, and in blocks 91,812 and 91,842. A spend of
-- such an output has the height of the later block in the undo data,
-- so the later output gets the spender. The earlier output of each
-- pair can never have one, and its bit says unspent for ever, though
-- the node does not count it among its unspent outputs: a reader of
-- the bits that sums what an address holds must know these two
-- outputs.
--
-- == The order of a run
--
-- A run first reads what it needs of step 2: the totals of the blocks
-- and the undo records of the doubts, whole. Then it writes its files in
-- a folder that the bootstrap emptied when it started: a bootstrap that
-- stops is not resumed ("Haskoin.Store.Bootstrap").
--
-- == A spend that is refused
--
-- Every spend record is checked against the transactions of the chain,
-- by the rules of "Haskoin.Store.Settled.Build.SpendJoin". The first one that
-- is refused stops the build with a t'SpendersFailure' that names it:
-- an index with a wrong spender answers wrong. The files that were
-- written stay, for the next run to delete.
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
import Control.Monad (forM, forM_, unless, void, when)
import Data.ByteString qualified as BS
import Data.ByteString.Short (fromShort)
import Data.Bytewise (decode)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.Monoid (Sum (..))
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word8)
import Foreign.Marshal.Alloc (callocBytes, free)
import Foreign.Marshal.Utils (copyBytes, fillBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekByteOff)
import Haskoin.Block.Common (Block (..), BlockHeight)
import Haskoin.Network.Kind (KnownChain, Net)
import Haskoin.Store.BlockFiles (BlockReader, Kind (..), notHeld, readBlockBytes)
import Haskoin.Store.Database.Records (txRecordSize)
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), ChainMap, LinkedBlock (..), chainBlock)
import Haskoin.Store.Settled.Build.BlocksFile (blockEntries, runningCounts)
import Haskoin.Store.Settled.Build.Drive
  ( createFlat,
    readAt,
    timed,
    withFd,
    withMemory,
    writeAt,
  )
import Haskoin.Store.Settled.Build.Numbers (peekBE32, pokeLE32, turnNumbers)
import Haskoin.Store.Settled.Build.Packed (PackedBlock (..), blockAt, spendForm, unpackBlock)
import Haskoin.Store.Settled.Build.ScanFiles
  ( Marker (..),
    Piece (..),
    ScanFolders (..),
    ScanSettings (..),
    readSettled,
    spendsFile,
    storedRecords,
    totalsFile,
    txRecordsFile,
  )
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..))
import Haskoin.Store.Settled.Build.SpendJoin (IndexError, RangeBlocks (..), SpendRefusal (..), Stop (..))
import Haskoin.Store.Settled.Build.SpendersFiles
import Haskoin.Store.Settled.Build.SpendersPlan
  ( RangeWork (..),
    blocksOfRange,
    packedBytes,
    pieceRecords,
    rangeMemory,
    rangeWorks,
    rowsRead,
    sharedMemory,
    taskShare,
  )
import Haskoin.Store.Settled.Build.Tasks (Room, inThreads, newRoom, withRoom)
import Haskoin.Store.Settled.Build.Twins (Twin (..), hasOutput, spentTwin, twinsNamed)
import Haskoin.Store.Settled.Build.UnspentBits (markUnspent, packUnspent)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry, encodeEntry, entrySize)
import Haskoin.Store.Settled.Files.Spenders (Spender (..), spenderSize)
import Haskoin.Store.Settled.Kernel.Spend
  ( indexTxs,
    joinSpends,
    placeSpender,
    slotCount,
    slotSize,
    spendSize,
    spenderAt,
  )
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..), IdPrefix (..), SpendRecord (..))
import Haskoin.Util (encodeHex)
import System.Directory (createDirectoryIfMissing)
import System.IO (IOMode (WriteMode), withBinaryFile)
import System.Posix.IO (OpenFileFlags (..), OpenMode (ReadOnly, WriteOnly), closeFd, defaultFileFlags, openFd)
import Text.Printf (printf)

-- | A step 3 that is complete.
data Spent = Spent
  { -- | what the step leaves for the steps after it
    marker :: !SpendersMarker,
    -- | what the step cost
    cost :: !(Maybe SpendersCost)
  }
  deriving (Eq, Show)

-- | What a run of step 3 cost. The times are in seconds. Those of the
-- tasks are summed over the threads, so their sum is above the time
-- that the step took.
data SpendersCost = SpendersCost
  { -- | the bytes read from the files of step 2
    bytesRead :: !Int,
    -- | the bytes written: the table of blocks, the file of spenders and
    -- the bits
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
  = -- | The files of step 2 are not what its marker says, or not those
    -- of the chain: the text says what differs.
    ScanFilesDiffer !String
  | -- | a spend record does not fit the chain
    SpendRefused !RefusedSpend
  | -- | The block at this height could not be read again from the
    -- node's files, for the whole ids of its transactions: the text
    -- says why.
    BlockNotRead !BlockHeight !String
  deriving (Eq, Show)

instance Exception SpendersFailure

-- | A failure as a message for the user of the bootstrap.
describeSpendersFailure :: SpendersFailure -> String
describeSpendersFailure = \case
  ScanFilesDiffer what -> "The files of the build are not what the scan of the blocks left: " <> what
  BlockNotRead height why -> printf "Block %d could not be read again from the files of the node: %s" height why
  SpendRefused refused -> case refused.refusal of
    HeightOutside ->
      printf
        "A spend record of an output of block %d is in the file of another range of heights. \
        \The files of the build are not what the scan of the blocks left."
        refused.spend.height
    UnknownSpender ->
      printf
        "A spend record of an output of block %d names transaction number %d as its spender, \
        \and the chain has fewer transactions. The files of the build are not what the scan of the blocks left."
        refused.spend.height
        refused.spend.spender
    NoTransaction ->
      spent refused "a" <> printf ", and block %d has no such transaction. " refused.spend.height <> undoWrong
    NoOutput ->
      spent refused "the" <> printf ", and that transaction has no output %d. " refused.spend.output <> undoWrong
    SpentTwice number ->
      spent refused "the"
        <> ", which "
        <> maybe (printf "transaction number %d" number) position refused.earlier
        <> " spends too. "
        <> undoWrong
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
    undoWrong =
      "The undo data of the node does not fit its blocks: run the node once with -reindex, \
      \which writes its undo files again, then start the bootstrap again."
    -- The node prints an id as the reverse of its bytes, so the start
    -- of the bytes is the end of the id
    idEnd (IdPrefix bytes) = T.unpack (encodeHex (BS.reverse (fromShort bytes)))

-- | Step 3 of the first build, on the files of a complete step 2, with
-- what it left and the chain that it scanned. See the head of the
-- module.
spendersToFiles ::
  (KnownChain n) =>
  ScanSettings ->
  BlockReader n ->
  Marker ->
  ChainMap ->
  IO (Either SpendersFailure Spent)
spendersToFiles settings node scanned chain = try $ do
  inputs <- readInputs settings.folders scanned chain
  mapM_ (createDirectoryIfMissing True) [settings.folders.index, spendersFolder settings.folders]
  (marker, cost) <- spendersFromNothing settings node scanned chain inputs
  pure (Spent marker (Just cost))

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
  totals <-
    maybe (differ "the file of the totals does not hold whole records") pure . storedRecords
      =<< BS.readFile (totalsFile folders)
  settled <- either (differ . ("the undo records of the blocks of doubts: " <>)) pure =<< readSettled folders
  entries <- either differ pure (blockEntries chain settled totals)
  let firstTxs = runningCounts (.txCount) totals
      firstOutputs = runningCounts (.outputCount) totals
  forM_
    [ ("transactions", VU.last firstTxs, scanned.transactions),
      ("outputs", VU.last firstOutputs, scanned.outputs),
      ("spend records", VS.foldl' (\total block -> total + block.spendCount) 0 totals, VU.sum scanned.spendCounts)
    ]
    $ \(what, summed, marked) ->
      unless (summed == marked) . differ $
        printf "the totals of the blocks have %d %s, and the marker of the scan %d" summed (what :: String) marked
  works <- either differ pure (rangeWorks scanned.heightRanges scanned.spendCounts firstTxs firstOutputs)
  pure Inputs {totals, entries, firstTxs, firstOutputs, works}
  where
    differ :: String -> IO a
    differ = throwIO . ScanFilesDiffer

-- | What the tasks of a run share.
data Run (n :: Net) = Run
  { folders :: !ScanFolders,
    node :: !(BlockReader n),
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
    -- | the pieces of the files of spend records that hold those of each
    -- range
    pieces :: !(V.Vector [Piece]),
    -- | held by the task that sets bits at the border of its range
    borders :: !(MVar ()),
    -- | the memory that the tasks share, in bytes, and how much is free
    shared :: !Int,
    room :: !Room
  }

-- | Step 3 for the chain of the marker of step 2, with what it read of
-- step 2, in folders that hold nothing of the step: its marker, which
-- is on the drive, and what it cost.
spendersFromNothing ::
  (KnownChain n) =>
  ScanSettings ->
  BlockReader n ->
  Marker ->
  ChainMap ->
  Inputs ->
  IO (SpendersMarker, SpendersCost)
spendersFromNothing settings node scanned chain Inputs {totals, entries, firstTxs, firstOutputs, works} = do
  let blocks = VS.length totals
      outputs = VU.last firstOutputs
      spends = VU.sum scanned.spendCounts
  let writeTable = withBinaryFile (blocksFile folders) WriteMode $ \file ->
        forM_
          entries
          (either (differ . ("a block has no record in the table of blocks: " <>)) (BS.hPut file) . encodeEntry)
  createFlat (spendersFile folders) (spenderSize * outputs)
  bracket (callocBytes (max 1 (unspentBytes outputs))) free $ \bits -> do
    borders <- newMVar ()
    let shared = sharedMemory settings.machine outputs blocks
    gate <- newRoom shared
    let run =
          Run
            { folders,
              node,
              chain,
              chainTxs = fromIntegral (VU.last firstTxs),
              firstTxs,
              firstOutputs,
              bits,
              pieces = scanned.spendPieces,
              borders,
              shared,
              room = gate
            }
    -- A failure of one of the two stops the other
    (((), tabling), (unspent, cost)) <-
      concurrently
        (timed writeTable)
        (runTasks run (max 1 (min settings.machine.processors (length works))) works)
    let marker =
          SpendersMarker
            { tipHeight = scanned.tipHeight,
              tipHash = scanned.tipHash,
              outputs,
              spent = spends,
              unspent
            }
    unless (unspent + spends == outputs) . differ $
      printf "%d outputs have no spender and %d have one, of %d outputs" unspent spends outputs
    ((), finishing) <- timed $ do
      let unspentFlags = defaultFileFlags {creat = Just 0o644, exclusive = True}
      bracket (openFd (unspentFile folders) WriteOnly unspentFlags) closeFd $ \descriptor ->
        writeAt (unspentFile folders) descriptor 0 bits (unspentBytes outputs)
    pure
      ( marker,
        cost <> mempty {bytesWritten = entrySize * blocks + unspentBytes outputs, tabling, finishing, shared}
      )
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
runTasks :: (KnownChain n) => Run n -> Int -> [RangeWork] -> IO (Int, SpendersCost)
runTasks run threads works = do
  running <- newIORef (0 :: Int)
  let counted change = atomicModifyIORef' running (\tasks -> (tasks + change, tasks + change))
      task () work = do
        let share = taskShare run.shared work
        (mostAtOnce, (found, spent)) <-
          withRoom run.room share $
            bracket (counted 1) (const (counted (-1))) (\tasks -> (tasks,) <$> rangeTask run work)
        pure (Sum found, spent <> mempty {ranges = 1, largestTask = rangeMemory work, mostAtOnce})
  -- The ranges need no order: a thread waits for its memory inside its
  -- task, and a smaller range can pass a larger one that waits
  (Sum unspent, cost) <- inThreads threads works (const (pure ())) ($ ()) task
  pure (unspent, cost)

-- | The task of one range: see the head of the module. Gives the count
-- of the outputs of the range that have no spender, and what the task
-- cost. Throws the t'SpendersFailure' of the first record that is
-- refused.
rangeTask :: (KnownChain n) => Run n -> RangeWork -> IO (Int, SpendersCost)
rangeTask run work =
  withMemory (slotSize * slots) $ \table -> do
    cost <- newIORef mempty
    indexRange run work blocks table slots cost
    withMemory size $ \part -> do
      -- Every byte of an output with no spender is ff
      ((), filling) <- timed (fillBytes part 0xff size)
      joinRange run work blocks table slots (castPtr part) cost
      (unspent, packing) <- timed $ do
        whole <- packUnspent (castPtr part) work.firstOutput work.outputs run.bits
        border <- withMVar run.borders (const (markUnspent (castPtr part) work.firstOutput work.outputs run.bits))
        pure (whole + border)
      ((), writing) <- timed . withFd path WriteOnly $ \descriptor -> do
        turnNumbers part size
        writeAt path descriptor (spenderSize * work.firstOutput) part size
      spent <- readIORef cost
      pure (unspent, spent <> mempty {bytesWritten = size, joining = filling, packing, writing})
  where
    path = spendersFile run.folders
    size = spenderSize * work.outputs
    blocks = blocksOfRange run.firstTxs run.firstOutputs work
    slots = slotCount work.txs

-- | Takes the starts of the ids and the places of the transactions of a
-- range from their rows, and fills its index. The two arrays are freed when
-- the index is made.
indexRange :: Run n -> RangeWork -> RangeBlocks -> Ptr Word8 -> Int -> IORef SpendersCost -> IO ()
indexRange run work blocks table slots cost =
  withMemory size $ \ids -> withMemory size $ \places -> do
    ((), reading) <- timed . withFd path ReadOnly $ \descriptor ->
      withMemory (txRecordSize * min rowsRead work.txs) $ \rows ->
        forM_ [0, rowsRead .. work.txs - 1] $ \done -> do
          let count = min rowsRead (work.txs - done)
          readAt path descriptor (txRecordSize * (work.firstTx + done)) rows (txRecordSize * count)
          takeRows rows count (ids `plusPtr` (8 * done)) (places `plusPtr` (8 * done))
    (indexed, indexing) <- timed (indexTxs blocks ids places slots table)
    twins <- either (throwIO . ScanFilesDiffer . unindexed) pure indexed
    modifyIORef' cost (<> mempty {bytesRead = txRecordSize * work.txs, reading, indexing, twins})
  where
    size = 8 * work.txs
    path = txRecordsFile run.folders
    unindexed :: IndexError -> String
    unindexed why = printf "the transactions of the range of heights %d could not be indexed: %s" work.range (show why)

-- | Takes from this many rows of the table of transactions the start of
-- each id, 8 bytes, and the place of the transaction as a
-- t'Haskoin.Store.Settled.Scan.BuildRecord.TxPlace'. There are millions in
-- a range, so no value is made for any of them.
takeRows :: Ptr Word8 -> Int -> Ptr Word8 -> Ptr Word8 -> IO ()
takeRows rows count ids places = go 0
  where
    go i = when (i < count) $ do
      let row = rows `plusPtr` (txRecordSize * i)
          place = places `plusPtr` (8 * i)
      copyBytes (ids `plusPtr` (8 * i)) row 8
      -- A row is the id, the offset in the block, that in the undo data, and
      -- the first output
      peekBE32 row 32 >>= pokeLE32 place 0
      peekBE32 row 40 >>= pokeLE32 place 4
      go (i + 1)

-- | Reads the spend records of a range, as many pieces at a time as the
-- memory for them holds, unpacks them, and joins them with the index of the
-- range.
joinRange ::
  (KnownChain n) =>
  Run n ->
  RangeWork ->
  RangeBlocks ->
  Ptr Word8 ->
  Int ->
  Ptr Spender ->
  IORef SpendersCost ->
  IO ()
joinRange run work blocks table slots part cost =
  withMemory (min packedBytes (sum (map (.size) pieces))) $ \packed ->
    withMemory (spendSize * pieceRecords) $ \records -> do
      let -- Reads and joins these pieces, with this count of records in
          -- memory, and gives the count of all of them
          readFrom [] waiting joined = joinNow waiting >> pure (joined + waiting)
          readFrom left waiting joined = do
            ((count, later), reading) <- timed (load packed 0 left)
            modifyIORef' cost (<> mempty {bytesRead = count, reading})
            (waiting', joined') <- unpackFrom packed count 0 waiting joined
            readFrom later waiting' joined'
          -- Unpacks the blocks of what was read, from an offset on
          unpackFrom from count used waiting joined
            | used == count = pure (waiting, joined)
            | otherwise =
                blockAt (from `plusPtr` used) (count - used) >>= \case
                  Nothing -> differ "a piece of the spend records is not a whole block"
                  Just block
                    | waiting > 0 && waiting + block.records > pieceRecords -> do
                        joinNow waiting
                        unpackFrom from count used 0 (joined + waiting)
                    | otherwise -> do
                        ((), unpacking) <-
                          timed (unpackBlock spendForm block (records `plusPtr` (spendSize * waiting)))
                        modifyIORef' cost (<> mempty {joining = unpacking})
                        unpackFrom from count (used + block.bytes) (waiting + block.records) joined
          joinNow count = do
            (twinSpends, joining) <- timed (joinPiece records count 0 0)
            modifyIORef' cost (<> mempty {joining, twinSpends})
      found <- readFrom pieces 0 0
      unless (found == work.spends) . differ $
        printf "the pieces of the range of heights %d have %d spend records, not %d" work.range found work.spends
  where
    differ :: String -> IO a
    differ = throwIO . ScanFilesDiffer
    pieces = run.pieces V.! work.range
    -- Reads pieces one after the other into the memory for them until the
    -- next one does not fit: the bytes read, and the pieces left
    load :: Ptr Word8 -> Int -> [Piece] -> IO (Int, [Piece])
    load packed held (piece : later)
      | held + piece.size <= packedBytes = do
          let path = spendsFile run.folders piece.file
          -- A descriptor of its own: 'readAt' moves the place of it, and other
          -- ranges read the same file at once
          withFd path ReadOnly $ \descriptor -> readAt path descriptor piece.offset (packed `plusPtr` held) piece.size
          load packed (held + piece.size) later
    load _ held left = pure (held, left)
    -- Joins the records of a piece from a rank, and gives the count of
    -- those that the whole ids settled
    joinPiece :: Ptr Word8 -> Int -> Int -> Int -> IO Int
    joinPiece piece count from settled = do
      (placed, stop) <-
        joinSpends blocks run.chainTxs table slots (piece `plusPtr` (spendSize * from)) (count - from) part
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
settleTwins :: (KnownChain n) => Run n -> RangeBlocks -> Ptr Spender -> SpendRecord -> IO ()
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
  let place twin = void (placeSpender part (slot twin) (Spender spend.spender spend.input))
  either (refuse run spend) place (spentTwin spend.output twins)

-- | The block at a height, read again from the node's files at the
-- place that the map of the chain gives it, and decoded. Throws when
-- the bytes there are not that block.
nodeBlock :: (KnownChain n) => Run n -> BlockHeight -> IO (Block n)
nodeBlock run height = do
  mapped <- maybe (unread "the chain of the build has no block at this height") pure (chainBlock run.chain height)
  raw <- readBlockBytes run.node mapped.block.place >>= maybe (unread (notHeld BlockFile mapped.block.place)) pure
  block <- either unread pure (decode raw)
  unless (block.header == mapped.block.header) (unread "the node's file holds another block at its place")
  pure block
  where
    unread :: String -> IO a
    unread = throwIO . BlockNotRead height

-- | Stops the build with a spend record that is refused.
refuse :: Run n -> SpendRecord -> SpendRefusal -> IO a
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
