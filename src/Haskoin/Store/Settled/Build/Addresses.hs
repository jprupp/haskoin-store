{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.Addresses
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Step 4 of the first build: the base address file and its table of
-- first keys, from the funding records and the history records of step
-- 2 and the bits of the unspent outputs of step 3.
--
-- == What the step makes
--
-- 'addressesToFiles' writes @addresses@ of the index, one record for
-- each address key of the chain, sorted by key, in the format of
-- "Haskoin.Store.Settled.Files.Address.Record", and its table of first keys
-- @addresses.keys@ ("Haskoin.Store.Settled.Files.Sorted"). The record of an
-- address holds what it received, its balance, its unspent outputs and
-- the numbers of its transactions.
--
-- == The problem
--
-- Mainnet has 3.7 billion funding records and 3.6 billion history
-- records, 162 GB, in the bucket files of step 2: a bucket has the
-- records of a range of keys, in the order of the scan. The address
-- records are 48.8 GB, for 1.57 billion address keys. The smallest
-- machine has 4 cores and 8 GB, of which the build gets 5 GB.
--
-- == The work of a bucket
--
-- The task of a bucket reads its two files into memory, whole. Then:
--
-- 1. The mark kernel marks each funding record whose output is unspent
--    ("Haskoin.Store.Settled.Kernel.Mark"). A funding record names its output
--    by its transaction and its position in its block, and the bits of
--    step 3 are by output number, so each record needs its block. The
--    records are still in the order of the scan there: the block of a
--    record is the block of the record before it, or one near it, and
--    the bits that are read are near each other. After the sort, each
--    record would cost a search among a million blocks and a bit at a
--    place of half a gigabyte that the processor cannot guess.
-- 2. The sort kernel sorts the funding records by key, transaction and
--    position, and the history records by key and transaction
--    ("Haskoin.Store.Settled.Kernel.Sort"). The mark is in the amount, which
--    is not in the key: it moves with its record.
-- 3. "Haskoin.Store.Settled.Files.Address.Pack" writes the address records
--    into memory, in Haskell: a kernel knows no format of the index.
--
-- == One file, written by all the tasks
--
-- The buckets are in the order of the keys, so the file is the records
-- of the buckets one after the other. The place of a bucket is the sum
-- of the sizes of those before it, which are known when they are
-- encoded. The tasks pass a turn from bucket to bucket: a task that has
-- its records waits for the turn, learns its place, passes the turn
-- on, and then writes its records at their place through a descriptor
-- of its own. So the writes of several buckets run at once, and no
-- thread is the only one that writes.
--
-- The table of first keys is made in the turn. Where a block of the
-- table starts depends on the records before it, so the task walks its
-- records from the state that the bucket before left
-- ('Haskoin.Store.Settled.Files.Sorted.partKeys') and appends its entries to
-- the file of the table. This is the one part of the step that a single
-- thread does at a time: 0.04 seconds for a bucket of mainnet, 17
-- seconds in all, which is 1% to 2% of the time of the threads.
--
-- == The same bytes on every machine
--
-- The file of the records does not depend on the buckets, the tasks or
-- the memory: an address has one record, the records are in the order
-- of the keys, and the sort and the encoding of a bucket give one
-- result. The table of first keys is the same too, because it is the
-- one that a single pass over the whole file would give: the state of
-- that pass goes from bucket to bucket. Step 5 starts a block of its
-- table at each bucket, and its table depends on the count of the
-- buckets: here that would have saved the walk in the turn, and the
-- table would differ from one machine to the next.
--
-- == Memory
--
-- "Haskoin.Store.Settled.Build.AddressesPlan" says what the step holds once,
-- what the task of a bucket takes, and what is refused. The buckets
-- are admitted in their order, one at a time
-- ("Haskoin.Store.Settled.Build.Tasks"): a bucket has its memory before any
-- bucket after it. So the task that holds the turn, or waits for it,
-- never waits for the memory of a later bucket, and a bucket that
-- waits for memory waits for tasks that run. A task gives the memory
-- of its two files back when its records are encoded, before it waits
-- for its turn.
--
-- == The outputs that a later transaction replaced
--
-- An output of a transaction whose whole id a later transaction has is
-- not unspent, though step 3 found no spender for it. The step takes
-- these outputs out of its copy of the bits before any bucket is
-- marked: "Haskoin.Store.Settled.Build.Replaced" has the rule and the reason.
-- The transaction stays in the history of the addresses that it paid,
-- and its outputs in what they received.
--
-- Mainnet has two such transactions, with one output each. Both pay to
-- a public key, which has no address key, so the address file of
-- mainnet is the same with the rule and without it.
--
-- == A step that stops and starts again
--
-- The marker of "Haskoin.Store.Settled.Build.AddressesFiles" is written last.
-- A run that finds it, for the tip of the marker of step 2, does
-- nothing. Any other run starts the step from nothing: it deletes the
-- manifest of the index and its own marker first, then the folder
-- @addresses@ of the build folder, and @addresses@ and @addresses.keys@
-- of the index ('Haskoin.Store.Settled.Build.Step.startOver'). It changes
-- nothing of the steps before it: the first build deletes their
-- temporary files when the index is complete.
--
-- Before it deletes anything, the step looks at each file that it
-- reads whole: one that is not there, or that has not the bytes that
-- the markers give it, stops the step, and the folders stay as they
-- are.
--
-- == The chain
--
-- The step reads no map of the node's files. Its chain is the one of
-- the marker of step 2 ("Haskoin.Store.Settled.Build.Tip"): the markers of
-- steps 3 and 5 must name the same tip, and the table of blocks of
-- step 3 gives the first transaction and the first output of each
-- block, and the place of the few blocks that are read again.
--
-- == Speed
--
-- Mainnet at height 978,169, with the files of step 2 out of the
-- memory of the system. The step reads 162 GB and writes 49 GB: 60
-- seconds with 24 cores and a budget of 19 GB, at a peak of 11.3 GB of
-- resident memory, and 185 seconds inside 4 cores and 8 GB with a
-- budget of 5 GB, at a peak of 3.3 GB. Both write the same bytes.
--
-- Of the time of the threads inside 4 cores: 49% in the sort kernel,
-- 21% in the reads, 18% in the encoding, 5% in the mark kernel, and 2%
-- to 3% each in the wait for the turn, the table and the writes. With
-- 24 cores the drive limits the step, at 2.7 GB a second: 25% in the
-- reads, 40% in the sort, 13% in the encoding, and 13% in the wait for
-- the turn, where a task has its records before a bucket before it
-- has.
--
-- Rejected for now: a task that leaves its records to the task that
-- has the turn and takes the next bucket, so that no thread waits. It
-- gives back at most that 13%, on a machine that its drive limits
-- anyway, and 3% inside 4 cores. Rejected too: more tasks than
-- processors, to fill the time of the reads. Six tasks inside 4 cores
-- took 158 seconds, at 1 GB more of memory, but the drive of that
-- machine is encrypted and its decryption ran on cores that the test
-- does not count: a machine of 4 cores would not see that gain.
module Haskoin.Store.Settled.Build.Addresses
  ( -- * The step
    addressesToFiles,

    -- * The step with parts that a test replaces
    Custom (..),
    usual,
    addressesWith,

    -- * What it gives
    Written (..),
    AddressesCost (..),
    AddressesFailure (..),
    describeAddressesFailure,
  )
where

import Control.Concurrent.MVar (newMVar, withMVar)
import Control.Concurrent.STM (TVar, atomically, check, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (Exception, finally, mask, onException, throwIO, try)
import Control.Monad (foldM, forM_, unless)
import Data.ByteString (ByteString)
import Data.ByteString.Short (toShort)
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Data.List (sort)
import Data.Bifunctor (first)
import Data.Bits (clearBit, shiftR, testBit, (.&.))
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Alloc (free)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Store.Settled.Build.AddressesFiles
import Haskoin.Store.Settled.Build.AddressesPlan (bucketNeed, grownRoom, recordsRoom, sharedMemory, taskCount, tooLarge)
import Haskoin.Store.Settled.Build.Drive (createFlat, readAt, sizesDiffer, syncFile, syncFolder, timed, withFd, withMemory, writeAt, writeDurably, writeDurablyWith)
import Haskoin.Store.Settled.Build.Replaced (ChainTx (..), nodeTx, replacedTxs, twinTxs)
import Haskoin.Store.Settled.Build.ScanFiles (Marker (..), RecordKind (..), ScanFolders (..), bucketFile, bucketFileSizes, readMarker)
import Haskoin.Store.Settled.Build.Step (Settings (..), Step (AddressesStep), startOver)
import Haskoin.Store.Settled.Build.SpendersFiles (SpendersMarker (..), blocksFile, readSpendersMarker, unspentBytes, unspentFile)
import Haskoin.Store.Settled.Build.Tasks (Room, borrowRoom, giveRoom, inThreads, newRoom, takeRoom)
import Haskoin.Store.Settled.Build.TxidsFiles (TxidsMarker (..), readSameStarts, readTxidsMarker)
import Haskoin.Store.Settled.Build.UnspentMark (ChainBlocks (..), MarkRefusal (..), wellFormed)
import Haskoin.Store.Settled.Files.Address.Build (fundingSize, historySize)
import Haskoin.Store.Settled.Files.Address.Pack (Bucket (..), Packed (..), packWhole)
import Haskoin.Store.Settled.Files.Address.Record (recordSizeAt)
import Haskoin.Store.Settled.Files.Blocks (Blocks, blocksTable, entrySize, firstOutputs, firstTxs, heightOfHash, settledOutputCount, settledTxCount)
import Haskoin.Store.Settled.Files.Sorted (Seam, fileStart, partKeys, seamEnd)
import Haskoin.Store.Settled.Kernel.Mark (markUnspent)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Transaction.Common (TxHash)
import System.IO (Handle)
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.IO (OpenMode (ReadOnly, WriteOnly))
import System.Posix.Types (Fd)
import Text.Printf (printf)

-- | A step 4 that is complete.
data Written = Written
  { -- | what the step says of its files
    marker :: !AddressesMarker,
    -- | What the step cost. 'Nothing' when the files of this chain were
    -- there, complete, and nothing was done.
    cost :: !(Maybe AddressesCost)
  }
  deriving (Eq, Show)

-- | What a run of step 4 cost. The times are in seconds. Those of the
-- tasks are summed over the threads, so their sum is above the time
-- that the step took.
data AddressesCost = AddressesCost
  { -- | the bytes read from the files of step 2
    bytesRead :: !Int,
    -- | the bytes written: the file and its table
    bytesWritten :: !Int,
    -- | the time of the reads of the bucket files
    reading :: !Double,
    -- | the time of the marks of the unspent outputs
    marking :: !Double,
    -- | the time of the sorts
    sorting :: !Double,
    -- | the time of the encoding of the address records
    packing :: !Double,
    -- | the time that tasks with their records waited for their turn
    waiting :: !Double,
    -- | the time of the table of first keys, which one task at a time
    -- makes
    tabling :: !Double,
    -- | the time of the writes of the records
    writing :: !Double,
    -- | The time, not summed, of the start of the step: the table of
    -- blocks, the bits, and the whole ids that are read in the node's
    -- files.
    starting :: !Double,
    -- | The time, not summed, of the end of the step: the last writes
    -- to the drive, and the marker.
    finishing :: !Double,
    -- | the buckets: the tasks of the step
    buckets :: !Int,
    -- | the memory, in bytes, that the tasks shared
    -- ('Haskoin.Store.Settled.Build.AddressesPlan.sharedMemory')
    shared :: !Int,
    -- | the memory, in bytes, that the largest bucket took
    largestBucket :: !Int,
    -- | the most buckets that had memory at once
    mostAtOnce :: !Int,
    -- | the buckets whose address records took more than the room that
    -- was kept for them
    grown :: !Int,
    -- | the transactions whose whole id was read in the node's files
    idsRead :: !Int
  }
  deriving (Eq, Show)

-- | The costs of two parts of a run.
instance Semigroup AddressesCost where
  a <> b =
    AddressesCost
      { bytesRead = a.bytesRead + b.bytesRead,
        bytesWritten = a.bytesWritten + b.bytesWritten,
        reading = a.reading + b.reading,
        marking = a.marking + b.marking,
        sorting = a.sorting + b.sorting,
        packing = a.packing + b.packing,
        waiting = a.waiting + b.waiting,
        tabling = a.tabling + b.tabling,
        writing = a.writing + b.writing,
        starting = a.starting + b.starting,
        finishing = a.finishing + b.finishing,
        buckets = a.buckets + b.buckets,
        shared = max a.shared b.shared,
        largestBucket = max a.largestBucket b.largestBucket,
        mostAtOnce = max a.mostAtOnce b.mostAtOnce,
        grown = a.grown + b.grown,
        idsRead = a.idsRead + b.idsRead
      }

-- | The cost of nothing.
instance Monoid AddressesCost where
  mempty = AddressesCost 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0

-- | Why step 4 stopped.
data AddressesFailure
  = -- | Step 2 is not complete in these folders: it left no marker.
    ScanNotComplete
  | -- | Step 3 left no marker for the chain of the marker of step 2.
    SpendersNotComplete
  | -- | Step 5 left no marker for the chain of the marker of step 2.
    TxidsNotComplete
  | -- | The files of the steps before are not what their markers say:
    -- the text says what differs.
    BuildFilesDiffer !String
  | -- | This bucket needs this count of bytes of memory, and the tasks
    -- of the step share the last count only.
    BucketTooLarge !Int !Int !Int
  | -- | The transaction with this number could not be read again from
    -- the node's files, for its whole id: the text says why.
    TxNotRead !Word32 !String
  deriving (Eq, Show)

instance Exception AddressesFailure

-- | A failure as a message for the user of the indexer.
describeAddressesFailure :: AddressesFailure -> String
describeAddressesFailure = \case
  ScanNotComplete -> "The scan of the blocks is not complete: its marker is not in the build folder."
  SpendersNotComplete -> "The file of spenders is not complete for the chain of the scan: its marker is not in the build folder."
  TxidsNotComplete -> "The file of transaction ids is not complete for the chain of the scan: its marker is not in the build folder."
  BuildFilesDiffer what -> "The files of the build are not what the steps before left: " <> what
  BucketTooLarge bucket need shared ->
    printf
      "Bucket %d of the address records needs %d bytes of memory, and the build has %d bytes for it. Give the build %d bytes more of memory. If one address has most of the records of the bucket, it has more records than this machine can sort."
      bucket
      need
      shared
      (need - shared)
  TxNotRead number why -> printf "Transaction number %d could not be read again from the files of the node: %s" number why

-- | The two parts of the step that a test replaces, to make cases that
-- the files of a node do not give.
data Custom = Custom
  { -- | The whole id of a transaction number of the chain of a table
    -- of blocks, or why it cannot be read. No node makes two
    -- transactions with one id any more.
    wholeId :: !(Blocks -> Word32 -> IO (Either String TxHash)),
    -- | The room that a task takes for the address records of a
    -- bucket, from the bytes of its two files. A room that is too
    -- small makes the task borrow.
    room :: !(Int -> Int)
  }

-- | The parts of the step as the indexer runs it: the whole ids from
-- the node's files, and the room of
-- 'Haskoin.Store.Settled.Build.AddressesPlan.recordsRoom'.
usual :: BlocksFolder -> Custom
usual node = Custom {wholeId = \blocks number -> fmap (.txid) <$> nodeTx node blocks number, room = recordsRoom}

-- | Step 4 of the first build, on the files of complete steps 2, 3 and
-- 5, with the node's files for the whole ids of the few transactions
-- that share the start of their id. See the head of the module.
--
-- The action is called with the rank of each bucket when its task is
-- done, by one thread at a time: for a caller that shows progress.
addressesToFiles :: Settings -> BlocksFolder -> (Int -> IO ()) -> IO (Either AddressesFailure Written)
addressesToFiles settings node = addressesWith (usual node) settings node

-- | The same step with parts of a test.
addressesWith :: Custom -> Settings -> BlocksFolder -> (Int -> IO ()) -> IO (Either AddressesFailure Written)
addressesWith custom settings node report =
  readMarker settings.folders >>= \case
    Nothing -> pure (Left ScanNotComplete)
    Just scanned ->
      readAddressesMarker settings.folders >>= \case
        Just marker | sameTip scanned marker.tipHeight marker.tipHash -> pure (Right (Written marker Nothing))
        _ -> do
          spenders <- readSpendersMarker settings.folders
          txids <- readTxidsMarker settings.folders
          case (spenders, txids) of
            (Just spent, Just ids)
              | not (sameTip scanned spent.tipHeight spent.tipHash) -> pure (Left SpendersNotComplete)
              | not (sameTip scanned ids.tipHeight ids.tipHash) -> pure (Left TxidsNotComplete)
              | otherwise -> try $ do
                  -- Before anything is deleted: a step that cannot run
                  -- leaves the folders as they are
                  maybe (pure ()) differ =<< sizesDiffer (inputFiles settings.folders scanned)
                  startOver settings.folders AddressesStep
                  (marker, cost) <- fromNothing custom settings node scanned ids report
                  pure (Written marker (Just cost))
            (Nothing, _) -> pure (Left SpendersNotComplete)
            (_, Nothing) -> pure (Left TxidsNotComplete)

-- | Whether a marker names the tip of the marker of step 2.
sameTip :: Marker -> BlockHeight -> BlockHash -> Bool
sameTip scanned height hash = scanned.tipHeight == height && scanned.tipHash == hash

-- | Stops the build: its files are not what the steps before left.
differ :: String -> IO a
differ = throwIO . BuildFilesDiffer

-- | What the tasks of a run share.
data Run = Run
  { folders :: !ScanFolders,
    -- | where each block starts among the transactions and the outputs
    chain :: !ChainBlocks,
    -- | the bits of the unspent outputs of the chain, without the
    -- outputs that were replaced
    bits :: !(Ptr Word8),
    -- | the records in the two files of each bucket
    fundingCounts :: !(VU.Vector Int),
    historyCounts :: !(VU.Vector Int),
    -- | the room of the address records of a bucket, from the bytes of
    -- its files
    recordsRoom :: !(Int -> Int),
    -- | the memory that the tasks share
    room :: !Room,
    -- | which bucket places its records next, and where
    turn :: !(TVar Turn),
    -- | the file of the table of first keys, which the task that has
    -- the turn appends to
    keys :: !Handle,
    -- | the buckets that have memory
    running :: !(IORef Int),
    -- | the numbers of the transactions that share their id with another
    twins :: !IntSet
  }

-- | The turn to place records in the file: see the head of the module.
data Turn = Turn
  { -- | the bucket whose records come next in the file
    bucket :: !Int,
    -- | where the file and its table are after the buckets before
    seam :: !Seam,
    -- | the bytes of the table so far
    keysBytes :: !Int
  }

-- | What the address records of some buckets hold.
data Sums = Sums
  { addresses :: !Int,
    bytes :: !Int,
    transactions :: !Int,
    unspent :: !Int,
    received :: !Word64,
    balance :: !Word64,
    -- | the keys of the exact path, as the records start
    exactKeys :: ![ByteString]
  }

instance Semigroup Sums where
  a <> b =
    Sums
      (a.addresses + b.addresses)
      (a.bytes + b.bytes)
      (a.transactions + b.transactions)
      (a.unspent + b.unspent)
      (a.received + b.received)
      (a.balance + b.balance)
      (a.exactKeys <> b.exactKeys)

instance Monoid Sums where
  mempty = Sums 0 0 0 0 0 0 []

-- | Step 4 for the chain of the marker of step 2, in folders that hold
-- nothing of the step: its marker, which is on the drive, and what it
-- cost.
fromNothing :: Custom -> Settings -> BlocksFolder -> Marker -> TxidsMarker -> (Int -> IO ()) -> IO (AddressesMarker, AddressesCost)
fromNothing custom settings node scanned ids report = do
  (blocks, loading) <- timed (chainTable folders scanned)
  let chain = ChainBlocks {firstTxs = firstTxs blocks, txCount = scanned.transactions, firstOutputs = firstOutputs blocks}
      bucketCount = VU.length scanned.fundingCounts
      shared = sharedMemory settings.machine scanned.outputs (fromIntegral scanned.tipHeight + 1)
  unless (wellFormed chain) (differ "the table of blocks does not count the transactions and the outputs of a chain")
  unless (VU.length scanned.historyCounts == bucketCount) (differ "the marker of the scan has not as many buckets of history records as of funding records")
  forM_ (tooLarge custom.room shared scanned.fundingCounts scanned.historyCounts) $ \(bucket, need) ->
    throwIO (BucketTooLarge bucket need shared)
  withMemory (unspentBytes scanned.outputs) $ \bits -> do
    ((replaced, idsRead, twins), replacing) <- timed $ do
      loadWhole (unspentFile folders) bits (unspentBytes scanned.outputs)
      clearReplaced custom node folders blocks ids bits
    createFlat (addressesFile folders) 0
    room <- newRoom shared
    turn <- newTVarIO (Turn 0 fileStart 0)
    running <- newIORef 0
    reporting <- newMVar ()
    (sums, cost) <- writeDurablyWith (addressKeysFile folders) $ \keys -> do
      let run =
            Run
              { folders,
                chain,
                bits,
                recordsRoom = custom.room,
                fundingCounts = scanned.fundingCounts,
                historyCounts = scanned.historyCounts,
                room,
                turn,
                keys,
                running,
                twins = IntSet.fromList (map fromIntegral twins)
              }
      inThreads
        (taskCount settings.machine bucketCount)
        [0 .. bucketCount - 1]
        (takeRoom room . needOf run)
        (withFd (addressesFile folders) WriteOnly)
        (\output bucket -> bucketTask run output bucket <* withMVar reporting (const (report bucket)))
    end <- readTVarIO turn
    unless (end.bucket == bucketCount && seamEnd end.seam == sums.bytes) . differ $
      printf "the address records end at byte %d of a file of %d bytes" (seamEnd end.seam) sums.bytes
    let marker =
          AddressesMarker
            { tipHeight = scanned.tipHeight,
              tipHash = scanned.tipHash,
              addresses = sums.addresses,
              bytes = sums.bytes,
              keysBytes = end.keysBytes,
              transactions = sums.transactions,
              unspent = sums.unspent,
              received = sums.received,
              balance = sums.balance,
              replaced,
              exactKeys = sort (map (AddressKey . toShort) sums.exactKeys)
            }
    ((), finishing) <- timed $ do
      syncFile (addressesFile folders)
      mapM_ syncFolder [folders.index, addressesFolder folders]
      writeDurably (addressesMarkerFile folders) (encodeAddressesMarker marker)
    pure (marker, cost <> mempty {bytesWritten = end.keysBytes, starting = loading + replacing, finishing, shared, idsRead})
  where
    folders = settings.folders

-- | The table of blocks of step 3, which must be the one of the chain
-- of the marker of step 2: as many blocks, the same tip, and the same
-- counts of transactions and of outputs.
chainTable :: ScanFolders -> Marker -> IO Blocks
chainTable folders scanned = do
  bytes <- BS.readFile (blocksFile folders)
  unless (BS.length bytes == entrySize * count) . differ $
    printf "the table of blocks has %d bytes, and %d blocks have %d" (BS.length bytes) count (entrySize * count)
  blocks <- either differ pure (blocksTable count bytes)
  unless (heightOfHash blocks scanned.tipHash == Just scanned.tipHeight) (differ "the table of blocks does not end with the tip of the scan")
  forM_ [("transactions", fromIntegral (settledTxCount blocks), scanned.transactions), ("outputs", fromIntegral (settledOutputCount blocks), scanned.outputs)] $ \(what, tabled, marked) ->
    unless (tabled == marked) . differ $ printf "the table of blocks has %d %s, and the marker of the scan %d" tabled (what :: String) marked
  pure blocks
  where
    count = fromIntegral scanned.tipHeight + 1

-- | The files of steps 2 and 3 that the step reads whole, each with
-- the count of its bytes, which the marker of step 2 gives: the bits of
-- the unspent outputs, the table of blocks and the two files of each
-- bucket.
inputFiles :: ScanFolders -> Marker -> [(FilePath, Int)]
inputFiles folders scanned =
  [(unspentFile folders, unspentBytes scanned.outputs), (blocksFile folders, entrySize * (fromIntegral scanned.tipHeight + 1))]
    <> bucketFileSizes folders Fundings scanned.fundingCounts
    <> bucketFileSizes folders Histories scanned.historyCounts

-- | Stops the build unless a file has the count of bytes that the
-- markers give it.
same :: FilePath -> Int -> Int -> IO ()
same path found size = unless (found == size) . differ $ printf "%s has %d bytes, and the markers of the build say %d" path found size

-- | Reads a file of exactly this count of bytes into memory.
loadWhole :: FilePath -> Ptr Word8 -> Int -> IO ()
loadWhole path memory size = withFd path ReadOnly $ \descriptor -> do
  found <- fromIntegral . fileSize <$> getFdStatus descriptor
  same path found size
  readAt path descriptor 0 memory size

-- | Takes the outputs of the replaced transactions out of the bits:
-- "Haskoin.Store.Settled.Build.Replaced". Gives the count of the outputs that
-- it took out, of the whole ids that it read, and the numbers of the
-- transactions that share their id with another ('twinTxs').
clearReplaced ::
  Custom -> BlocksFolder -> ScanFolders -> Blocks -> TxidsMarker -> Ptr Word8 -> IO (Int, Int, [Word32])
clearReplaced custom node folders blocks ids bits = do
  groups <- either (differ . ("the transactions that share the start of their id: " <>)) pure =<< readSameStarts folders
  let idsRead = sum (map length groups)
  unless (idsRead == ids.sameStarts) . differ $
    printf "%d transactions share the start of their id, and the marker of the file of transaction ids says %d" idsRead ids.sameStarts
  let wholeId number = first (TxNotRead number) <$> custom.wholeId blocks number
  replaced <- either throwIO pure =<< replacedTxs wholeId groups
  cleared <- foldM (\count number -> (count +) <$> clearOutputs number) 0 replaced
  twins <- either throwIO pure =<< twinTxs wholeId groups
  pure (cleared, idsRead, twins)
  where
    clearOutputs number = do
      tx <- either (throwIO . TxNotRead number) pure =<< nodeTx node blocks number
      unless (tx.firstOutput + fromIntegral tx.outputs <= settledOutputCount blocks) . throwIO $
        TxNotRead number "its block has more outputs than the table of blocks says"
      length . filter id <$> mapM (clearUnspent bits) (take tx.outputs [tx.firstOutput ..])

-- | Clears the bit of an output in the bits of the unspent outputs, and
-- says whether it was set.
clearUnspent :: Ptr Word8 -> Word64 -> IO Bool
clearUnspent bits output = do
  byte <- peekByteOff bits at :: IO Word8
  pokeByteOff bits at (clearBit byte bit)
  pure (testBit byte bit)
  where
    at = fromIntegral (output `shiftR` 3)
    bit = fromIntegral (output .&. 7)

-- | What the task of a bucket takes of the shared memory.
needOf :: Run -> Int -> Int
needOf run bucket = bucketNeed run.recordsRoom (run.fundingCounts VU.! bucket) (run.historyCounts VU.! bucket)

-- | The task of a bucket, which has its memory: encodes the address
-- records of the bucket, places them in the file in its turn, and gives
-- its memory back, however it ends. See the head of the module.
bucketTask :: Run -> Fd -> Int -> IO (Sums, AddressesCost)
bucketTask run output bucket = do
  atOnce <- counted 1
  held <- newIORef (needOf run bucket)
  let giveBack = counted (-1) >> readIORef held >>= giveRoom run.room
      borrow bytes = borrowRoom run.room bytes >> atomicModifyIORef' held (\had -> (had + bytes, ()))
  (`finally` giveBack) $ do
    (packed, encoding, placing) <- mask $ \restore -> do
      (buffer, packed, encoding) <- restore (encodeBucket run bucket borrow)
      (`finally` free buffer) . restore $ do
        -- The two files of the bucket are out of memory: the task
        -- keeps the bytes of its records only
        spare <- atomicModifyIORef' held (\had -> (packed.bytes, had - packed.bytes))
        giveRoom run.room spare
        (packed,encoding,) <$> placeRecords run output bucket buffer packed.bytes
    pure
      ( Sums
          packed.addresses
          packed.bytes
          packed.transactions
          packed.unspent
          packed.received
          packed.balance
          packed.exactKeys,
        encoding <> placing <> mempty {buckets = 1, largestBucket = needOf run bucket, mostAtOnce = atOnce}
      )
  where
    counted change = atomicModifyIORef' run.running (\tasks -> (tasks + change, tasks + change))

-- | Reads the two files of a bucket, marks, sorts and encodes: the
-- address records of the bucket in memory of the C heap, which the
-- caller frees, what they hold, and what it cost. The action takes
-- more bytes of the shared memory, for records that need more room
-- than was kept for them.
encodeBucket :: Run -> Int -> (Int -> IO ()) -> IO (Ptr Word8, Packed, AddressesCost)
encodeBucket run bucket borrow =
  withMemory fundingBytes $ \fundings -> withMemory historyBytes $ \histories -> do
    ((), reading) <- timed $ do
      loadWhole (bucketFile run.folders Fundings bucket) fundings fundingBytes
      loadWhole (bucketFile run.folders Histories bucket) histories historyBytes
    ((marked, stop), marking) <- timed (markUnspent run.chain run.bits fundings fundingCount)
    forM_ stop $ \(rank, refusal) -> wrong (printf "its funding record %d %s" rank (refused refusal))
    ((), sorting) <- timed $ do
      sorted (Layout fundingSize 0 (addressKeySize + 8)) fundings fundingBytes
      sorted (Layout historySize 0 historySize) histories historyBytes
    grown <- newIORef (0 :: Int)
    let larger had packed = do
          let more = grownRoom had packed.bytes packed.fundingsDone fundingCount
          borrow (more - had)
          atomicModifyIORef' grown (const (1, ()))
          pure more
    let records = Bucket fundings fundingCount histories historyCount run.twins
    (result, packing) <- timed (packWhole records (run.recordsRoom (fundingBytes + historyBytes)) larger)
    (buffer, packed) <- either wrong pure result
    unless (packed.unspent == marked) . (`onException` free buffer) . wrong $
      printf "%d funding records have the mark of an unspent output, and its address records have %d unspent outputs" marked packed.unspent
    grew <- readIORef grown
    pure (buffer, packed, mempty {bytesRead = fundingBytes + historyBytes, reading, marking, sorting, packing, grown = grew})
  where
    fundingCount = run.fundingCounts VU.! bucket
    historyCount = run.historyCounts VU.! bucket
    fundingBytes = fundingSize * fundingCount
    historyBytes = historySize * historyCount
    wrong :: String -> IO a
    wrong what = differ (printf "bucket %d: %s" bucket what)
    sorted layout records size = either (wrong . ("its records could not be sorted: " <>) . show) pure =<< sortBuffer layout records size
    refused :: MarkRefusal -> String
    refused = \case
      NoTransaction -> "names a transaction that the chain does not have"
      NoOutput -> "names an output that its block does not have"
      Marked -> "has an amount above 2^63 satoshis"

-- | Places the address records of a bucket in the file: waits for the
-- turn of the bucket, adds its entries to the table of first keys,
-- passes the turn on, and then writes the records at their place. Gives
-- what it cost.
placeRecords :: Run -> Fd -> Int -> Ptr Word8 -> Int -> IO AddressesCost
placeRecords run output bucket buffer size = do
  (turn, waiting) <- timed . atomically $ do
    turn <- readTVar run.turn
    check (turn.bucket == bucket)
    pure turn
  ((seam, keysBytes), tabling) <- timed $ do
    records <- unsafePackCStringLen (castPtr buffer, size)
    (entries, seam) <- either (differ . printf "bucket %d: its address records: %s" bucket) pure (partKeys addressKeySize recordSizeAt turn.seam records)
    BS.hPut run.keys entries
    pure (seam, BS.length entries)
  atomically (writeTVar run.turn (Turn (bucket + 1) seam (turn.keysBytes + keysBytes)))
  ((), writing) <- timed (writeAt (addressesFile run.folders) output (seamEnd turn.seam) buffer size)
  pure mempty {bytesWritten = size, waiting, tabling, writing}
