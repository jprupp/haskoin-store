{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.Txids
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Step 5 of the first build: the file of transaction ids, from the
-- starts of the ids that step 2 left in @txids.dat@. This is the input
-- and output of the step. The plan is in
-- "Haskoin.Store.Settled.Build.TxidsPlan", and the files and their marker in
-- "Haskoin.Store.Settled.Build.TxidsFiles".
--
-- == What it does
--
-- 'buildTxids' writes @txids@ of the index, one record of 12 bytes for
-- each transaction, sorted, and its table of first keys @txids.keys@, in
-- the format of "Haskoin.Store.Settled.Files.Txids". It also notes, for step
-- 4, the transactions that share the first 8 bytes of their id. The count of transactions
-- comes from the marker of step 2 and from nowhere else: @txids.dat@ must
-- have 8 bytes for each.
--
-- == How
--
-- The records go to buckets by the first 4 bytes of the id, which the
-- plan cuts into groups that fit in memory. The step makes no temporary
-- file:
--
-- 1. A first pass reads @txids.dat@ in chunks, on all the threads, and
--    the id kernel ("Haskoin.Store.Settled.Kernel.Ids") counts the starts of
--    each bucket in each chunk. So the place of each bucket in the file
--    is known, and the place of the records of each chunk inside it.
-- 2. For each group, a pass reads every chunk again, and the kernel
--    writes the record of each start of the group at its place in one
--    array: the starts and their numbers become records where they are
--    read, with no copy between. The threads spread chunks at once into
--    the same array, each at places of its own.
-- 3. The threads then sort the buckets of the group, each bucket alone
--    by its 12 bytes ("Haskoin.Store.Settled.Kernel.Sort"), give each its
--    table of first keys ('Haskoin.Store.Settled.Files.Txids.txidKeys'), and
--    write it at its place in the file, which the counts give.
--
-- So the file comes out in the order of the keys although several
-- buckets sort at once: the place of a bucket is known before it is
-- sorted. The tables of the buckets join, in the order of the buckets,
-- into the table of the file ('Haskoin.Store.Settled.Files.Sorted.concatKeys').
-- The key of the sort is the whole record, so the file is the same
-- whatever the threads, the chunks and the groups: two transactions
-- whose ids start with the same 8 bytes are both in it, side by side,
-- by their numbers. Each bucket starts a block of the table, so the
-- table depends on the count of buckets too, which the plan takes from
-- the count of transactions alone (see "Haskoin.Store.Settled.Build.TxidsPlan").
-- Haskell works for each chunk, each bucket and each block of 4 kB of the
-- table, never for a record.
--
-- A sorted bucket has the transactions with the same first 8 bytes of
-- id side by side. The step notes them, for step 4, in the file
-- @same-starts@ ("Haskoin.Store.Settled.Build.TxidsFiles" says why): one more
-- look at each record of a bucket, while its table is made.
--
-- Rejected: one thread that writes the buckets in their order while the
-- others sort. With 24 cores it was the limit of the step: 8.5 seconds
-- for the sorts and the writes of mainnet, where the threads that write
-- their own buckets take 4.8.
--
-- == A build that stops
--
-- The marker is written last, after both files are on the drive, as
-- step 2 writes its own ("Haskoin.Store.Settled.Build.Drive.writeDurably"). A
-- run that finds the marker of the chain of the marker of step 2 does
-- nothing. Any other run first looks at @txids.dat@: the marker of step
-- 2 must not say that the build deleted it, and it must have 8 bytes
-- for each transaction. A step that cannot run stops there, and deletes
-- nothing. Then it starts from nothing: it deletes the manifest and the
-- marker of step 4, then its own marker, then the folder @txids@ of the
-- build folder, with @same-starts@, and @txids@ and @txids.keys@ of the
-- index ('Haskoin.Store.Settled.Build.Step.startOver'). It changes nothing of
-- step 2: the first build deletes @txids.dat@ when steps 3 and 5 are
-- both complete.
module Haskoin.Store.Settled.Build.Txids
  ( -- * The step
    buildTxids,
    buildTxidsWithPlan,
    Written (..),
    TxidsCost (..),

    -- * A build that stops
    TxidsFailure (..),
    describeTxidsFailure,
  )
where

import Control.Concurrent.MVar (newEmptyMVar, newMVar, putMVar, takeMVar, withMVar)
import Control.Concurrent.QSem (newQSem, signalQSem, waitQSem)
import Control.DeepSeq (force)
import Control.Exception (Exception, IOException, bracket, bracket_, displayException, evaluate, handle, throwIO, try)
import Control.Monad (forM, forM_, unless, when)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Haskoin.Store.Settled.Build.Drive
import Haskoin.Store.Settled.Build.ScanFiles (Marker (..), ScanFolders (..), ScanPart, readMarker, txIdsFile)
import Haskoin.Store.Settled.Build.Step (Settings (..), Step (TxidsStep), deletedInput, describeDeleted, startOver)
import Haskoin.Store.Settled.Build.Tasks (inThreads)
import Haskoin.Store.Settled.Build.TxidsFiles
import Haskoin.Store.Settled.Build.TxidsPlan
import Haskoin.Store.Settled.Files.Sorted (FirstKeys, concatKeys, keysEnd, storedKeys)
import Haskoin.Store.Settled.Files.Txids (sameStarts, txidKeySize, txidKeys, txidSize)
import Haskoin.Store.Settled.Kernel.Ids (Window (..), countStarts, spreadStarts)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import System.Directory (doesFileExist, getFileSize)
import System.Posix.IO (OpenMode (ReadOnly, WriteOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd)
import Text.Printf (printf)

-- | A step 5 that is complete.
data Written = Written
  { -- | what the marker of the step says
    marker :: !TxidsMarker,
    -- | What the step cost. 'Nothing' when the files of this chain were
    -- there, complete, and nothing was done.
    cost :: !(Maybe TxidsCost)
  }
  deriving (Eq, Show)

-- | What a run of step 5 cost. The times of the work are in seconds,
-- summed over the threads; the times of the passes are those of the
-- clock.
data TxidsCost = TxidsCost
  { -- | the groups of buckets, which are a pass each over @txids.dat@
    groups :: !Int,
    -- | the records of the smallest and of the largest bucket
    smallestBucket :: !Int,
    largestBucket :: !Int,
    -- | the bytes read from @txids.dat@, in all the passes
    bytesRead :: !Int,
    -- | the bytes written: the file and its table
    bytesWritten :: !Int,
    -- | the time of the reads of @txids.dat@
    reading :: !Double,
    -- | the time of the id kernel in the pass that counts
    counting :: !Double,
    -- | the time of the id kernel in the passes that make the records
    spreading :: !Double,
    -- | the time of the sort kernel
    sorting :: !Double,
    -- | the time of the tables of first keys of the buckets
    tabling :: !Double,
    -- | the time of the writes of the file
    writing :: !Double,
    -- | the time of the pass that counts
    countPass :: !Double,
    -- | the time of the passes that make the records of the groups
    spreadPasses :: !Double,
    -- | the time of the sorts and of the writes of the groups
    sortPasses :: !Double,
    -- | the time of the end: the table of the file, and the writes of
    -- both files to the drive
    finishing :: !Double
  }
  deriving (Eq, Show)

-- | The time that the threads took for each kind of work.
data Work = Work {readTime, countTime, spreadTime, sortTime, tableTime, writeTime :: !Double}

instance Semigroup Work where
  a <> b = Work (a.readTime + b.readTime) (a.countTime + b.countTime) (a.spreadTime + b.spreadTime) (a.sortTime + b.sortTime) (a.tableTime + b.tableTime) (a.writeTime + b.writeTime)

instance Monoid Work where
  mempty = Work 0 0 0 0 0 0

-- | Why step 5 stopped.
data TxidsFailure
  = -- | the build folder has no marker of step 2
    NoScan
  | -- | @txids.dat@ is not there
    NoStarts !FilePath
  | -- | @txids.dat@ has this many bytes, and the marker of step 2 this
    -- many transactions
    StartsDiffer !FilePath !Int !Int
  | -- | The marker of step 2 has this many transactions: more than the 4
    -- bytes of a number of the file count.
    TooManyTransactions !Int
  | -- | The build deleted this part of the files of step 2, which the
    -- step reads, when a run of the step before was complete: step 2
    -- must run again.
    InputDeleted !ScanPart
  | -- | The files do not hold what the step expects of them: @txids.dat@
    -- changed during the step, or this program has a mistake. The text
    -- says what differs.
    FilesDiffer !String
  deriving (Eq, Show)

instance Exception TxidsFailure

-- | A failure as a message for the user of the indexer.
describeTxidsFailure :: TxidsFailure -> String
describeTxidsFailure = \case
  NoScan -> "The file of transaction ids needs step 2 of the first build, which is not complete."
  NoStarts path -> printf "The file of transaction ids needs %s of step 2, which is not there. Delete the folder of the build to start the first build again." path
  StartsDiffer path size transactions ->
    printf "%s has %d bytes, where the %d transactions of the marker of step 2 need %d. Delete the folder of the build to start the first build again." path size transactions (8 * transactions)
  TooManyTransactions transactions -> printf "The chain has %d transactions, and the file of transaction ids numbers 4,294,967,296 at most." transactions
  InputDeleted part -> describeDeleted part
  FilesDiffer what -> "The file of transaction ids is not what its step expects: " <> what

-- | Step 5 of the first build, with the plan of 'planTxids' for the
-- machine of the settings and the transactions of the marker of step 2.
-- See the head of the module.
--
-- The action is called with the rank of each bucket when it is written,
-- by one thread at a time: for a caller that shows progress.
buildTxids :: Settings -> (Int -> IO ()) -> IO (Either TxidsFailure Written)
buildTxids settings = buildWith (planTxids settings.machine) settings

-- | Step 5 with a plan that the caller gives: for a test, and for a
-- measure of plans that 'planTxids' does not make. The machine of the
-- settings is not read.
buildTxidsWithPlan :: Plan -> Settings -> (Int -> IO ()) -> IO (Either TxidsFailure Written)
buildTxidsWithPlan plan = buildWith (const plan)

-- | Step 5 with the plan for the count of transactions of the marker of
-- step 2.
buildWith :: (Int -> Plan) -> Settings -> (Int -> IO ()) -> IO (Either TxidsFailure Written)
buildWith planFor settings report = try $ do
  scan <- maybe (throwIO NoScan) pure =<< readMarker folders
  found <- readTxidsMarker folders
  case found of
    Just marker | marker.tipHeight == scan.tipHeight && marker.tipHash == scan.tipHash && marker.transactions == scan.transactions -> pure (Written marker Nothing)
    _ -> do
      -- Before anything is deleted: a step that cannot run leaves the
      -- folders as they are
      checkStarts folders scan
      startOver folders TxidsStep
      (marker, cost) <- fromNothing (planFor scan.transactions) folders scan report
      writeDurably (txidsMarkerFile folders) (encodeTxidsMarker marker)
      pure (Written marker (Just cost))
  where
    folders = settings.folders

-- | Throws why the step cannot read the starts of the ids that the
-- marker of step 2 describes: too many of them, a file that the build
-- deleted, or a file that is not there or not of their size.
checkStarts :: ScanFolders -> Marker -> IO ()
checkStarts folders scan = do
  when (scan.transactions > 2 ^ (32 :: Int)) (throwIO (TooManyTransactions scan.transactions))
  forM_ (deletedInput TxidsStep scan) (throwIO . InputDeleted)
  there <- doesFileExist path
  unless there (throwIO (NoStarts path))
  size <- fromIntegral <$> getFileSize path
  unless (size == 8 * scan.transactions) (throwIO (StartsDiffer path size scan.transactions))
  where
    path = txIdsFile folders

-- | The file of the starts of the ids, as the passes read it.
data Input = Input
  { path :: !FilePath,
    -- | its starts, one for each transaction
    transactions :: !Int,
    -- | the starts of a chunk, which the last chunk has at most
    chunkStarts :: !Int
  }

-- | What the passes over the groups share.
data Run = Run
  { input :: !Input,
    -- | called with the rank of each bucket when it is written, by one
    -- thread at a time
    written :: !(Int -> IO ()),
    -- | the threads that work at once
    tasks :: !Int,
    buckets :: !Int,
    chunks :: !Int,
    -- | For each chunk, then each bucket, the starts of the chunk in the
    -- bucket.
    counts :: !(VS.Vector Word64),
    -- | For each chunk, then each bucket, the starts of the bucket in the
    -- chunks before it: where the records of the chunk start in the
    -- bucket.
    before :: !(VS.Vector Word64),
    -- | the records of each bucket
    totals :: !(VU.Vector Int)
  }

-- | Step 5 in folders that hold nothing of it, from starts that
-- 'checkStarts' accepts: the marker to write, and what the step cost.
-- The caller writes the marker.
fromNothing :: Plan -> ScanFolders -> Marker -> (Int -> IO ()) -> IO (TxidsMarker, TxidsCost)
fromNothing plan folders scan report = do
  ((counts, countWork), countPass) <- timed (countChunks input tasks buckets chunks)
  reporting <- newMVar ()
  let totals = VU.generate buckets (\b -> sum [fromIntegral (counts VS.! (c * buckets + b)) | c <- [0 .. chunks - 1]])
      written bucket = withMVar reporting (const (report bucket))
      run = Run {input, written, tasks, buckets, chunks, counts, before = placesBefore chunks buckets counts, totals}
      groups = groupsOf plan.groupBytes totals
      largest = maximum (0 : map (groupRecords run) groups)
  createFlat output (txidSize * transactions)
  passes <-
    bracket (mallocBytes (max 1 (txidSize * largest))) free $ \memory ->
      forM groups $ \group -> do
        (spreadWork, spreadClock) <- timed (spreadGroup run memory group)
        ((keys, sortWork), sortClock) <- timed (sortGroup run memory output group)
        pure (keys, spreadWork <> sortWork, spreadClock, sortClock)
  -- Two transactions with the same start are in one bucket, so the
  -- groups of the buckets are the groups of the file
  let same = concat [sharing | (sorted, _, _, _) <- passes, (_, sharing) <- sorted]
  (keysBytes, finishing) <- timed $ do
    keys <- either (throwIO . FilesDiffer) pure (concatKeys txidKeySize [keys | (sorted, _, _, _) <- passes, (keys, _) <- sorted])
    unless (keysEnd keys == txidSize * transactions) . throwIO . FilesDiffer $
      printf "its table of first keys ends at byte %d of a file of %d bytes" (keysEnd keys) (txidSize * transactions)
    writeDurably (txidKeysFile folders) (storedKeys keys)
    writeDurably (sameStartsFile folders) (encodeSameStarts same)
    syncFile output
    syncFolder folders.index
    pure (BS.length (storedKeys keys))
  let work = countWork <> mconcat [w | (_, w, _, _) <- passes]
      cost =
        TxidsCost
          { groups = length groups,
            smallestBucket = VU.minimum totals,
            largestBucket = VU.maximum totals,
            bytesRead = 8 * transactions * (1 + length groups),
            bytesWritten = txidSize * transactions + keysBytes,
            reading = work.readTime,
            counting = work.countTime,
            spreading = work.spreadTime,
            sorting = work.sortTime,
            tabling = work.tableTime,
            writing = work.writeTime,
            countPass,
            spreadPasses = sum [t | (_, _, t, _) <- passes],
            sortPasses = sum [t | (_, _, _, t) <- passes],
            finishing
          }
  pure (TxidsMarker {tipHeight = scan.tipHeight, tipHash = scan.tipHash, transactions, buckets, keysBytes, sameStarts = sum (map length same)}, cost)
  where
    transactions = scan.transactions
    input = Input {path = txIdsFile folders, transactions, chunkStarts = max 1 plan.chunkStarts}
    output = txidsFile folders
    tasks = max 1 plan.tasks
    buckets = max 1 plan.buckets
    chunks = chunkCount input.chunkStarts transactions

-- | The first pass: the starts of each bucket in each chunk, and the work
-- of the threads.
countChunks :: Input -> Int -> Int -> Int -> IO (VS.Vector Word64, Work)
countChunks input tasks buckets chunks = do
  counts <- VSM.replicate (chunks * buckets) 0
  work <- inThreads tasks [0 .. chunks - 1] unordered (withReader input) $ \reader chunk -> do
    (starts, reading) <- readChunk input reader chunk
    (counted, counting) <- timed (countStarts (snd reader) starts (VSM.slice (chunk * buckets) buckets counts))
    either (throwIO . FilesDiffer . printf "the id kernel refused to count: %s" . show) pure counted
    pure mempty {readTime = reading, countTime = counting}
  (,work) <$> VS.freeze counts

-- | For each chunk, then each bucket, the starts of the bucket in the
-- chunks before it.
placesBefore :: Int -> Int -> VS.Vector Word64 -> VS.Vector Word64
placesBefore chunks buckets counts = VS.fromList (concat (take chunks (scanl (zipWith (+)) (replicate buckets 0) rows)))
  where
    rows = [[counts VS.! (chunk * buckets + b) | b <- [0 .. buckets - 1]] | chunk <- [0 .. chunks - 1]]

-- | The records of a group of buckets.
groupRecords :: Run -> (Int, Int) -> Int
groupRecords run (first, end) = VU.sum (VU.slice first (end - first) run.totals)

-- | Where the records of each bucket of a group start in the array of
-- the group, counted in records.
groupPlaces :: Run -> (Int, Int) -> VU.Vector Int
groupPlaces run (first, end) = VU.prescanl (+) 0 (VU.slice first (end - first) run.totals)

-- | A pass that makes the records of a group, in the array of the group
-- at this pointer: each thread reads chunks, and the id kernel writes the
-- records of the starts of the group at the places that the counts give
-- the chunk.
spreadGroup :: Run -> Ptr Word8 -> (Int, Int) -> IO Work
spreadGroup run memory (first, end) =
  inThreads run.tasks [0 .. run.chunks - 1] unordered (withReader run.input) $ \reader chunk -> do
    (starts, reading) <- readChunk run.input reader chunk
    let at bucket = chunk * run.buckets + bucket
        cursorsFrom = VS.generate (end - first) (\i -> fromIntegral (places VU.! i) + run.before VS.! at (first + i))
        limits = VS.generate (end - first) (\i -> cursorsFrom VS.! i + run.counts VS.! at (first + i))
        window = Window {buckets = run.buckets, firstBucket = first, endBucket = end}
    cursors <- VS.thaw cursorsFrom
    (spread, spreading) <- timed (spreadStarts window (snd reader) starts (fromIntegral (chunk * run.input.chunkStarts)) memory cursors limits)
    either (throwIO . FilesDiffer . printf "the id kernel refused to spread chunk %d: %s" chunk . show) pure spread
    reached <- VS.freeze cursors
    unless (reached == limits) . throwIO . FilesDiffer $
      printf "chunk %d of %s has other starts than the pass that counted them: did the file change?" chunk run.input.path
    pure mempty {readTime = reading, spreadTime = spreading}
  where
    places = groupPlaces run (first, end)

-- | Sorts each bucket of a group in the array of the group, and writes
-- each bucket at its place in the file as soon as it is sorted: the
-- table of first keys of each bucket and its transactions that share
-- the start of their id, in the order of the buckets, and the work of
-- the threads.
--
-- Twice as many threads as the plan has work here: a thread that waits
-- for the drive leaves its processor to the sort of another bucket. In
-- 8 GB, with 4 processors, the sorts and the writes of mainnet took 18.5
-- seconds so, and 20.5 with one thread for each processor. Only as many
-- sorts as the plan has work run at once, though: the sort kernel runs
-- outside the cores of the runtime, and a build that may use 4 cores of
-- 24 would otherwise sort on 8.
sortGroup :: Run -> Ptr Word8 -> FilePath -> (Int, Int) -> IO ([(FirstKeys, [[Word32]])], Work)
sortGroup run memory output (first, end) = do
  tables <- V.replicateM (end - first) newEmptyMVar
  sorts <- newQSem (max 1 run.tasks)
  work <- inThreads (2 * run.tasks) [first .. end - 1] unordered withWriter $ \descriptor bucket -> do
    let at = memory `plusPtr` (txidSize * places VU.! (bucket - first))
        size = txidSize * run.totals VU.! bucket
    (done, sorting) <- bracket_ (waitQSem sorts) (signalQSem sorts) (timed (sortBuffer Layout {recordSize = txidSize, keyOffset = 0, keySize = txidSize} at size))
    either (throwIO . FilesDiffer . printf "the sort kernel refused bucket %d: %s" bucket . show) pure done
    -- The table and the groups are copies: the memory of the group is
    -- used again
    (keys, tabling) <- timed $ do
      sorted <- unsafePackCStringLen (castPtr at, size)
      table <- either (throwIO . FilesDiffer) evaluate (txidKeys sorted)
      (table,) <$> evaluate (force (sameStarts sorted))
    ((), writing) <- timed (writeAt output descriptor (txidSize * (start + places VU.! (bucket - first))) at size)
    putMVar (tables V.! (bucket - first)) keys
    run.written bucket
    pure mempty {sortTime = sorting, tableTime = tabling, writeTime = writing}
  keys <- mapM takeMVar (V.toList tables)
  pure (keys, work)
  where
    places = groupPlaces run (first, end)
    -- The records of the buckets before the group
    start = VU.sum (VU.take first run.totals)
    withWriter = bracket (openFd output WriteOnly defaultFileFlags) closeFd

-- | The admission of a job that waits for nothing: the chunks and the
-- buckets of this step need no order ("Haskoin.Store.Settled.Build.Tasks").
unordered :: job -> IO ()
unordered = const (pure ())

-- | Runs an action with a descriptor of the input of its own and the
-- memory of one chunk.
withReader :: Input -> ((Fd, Ptr Word8) -> IO a) -> IO a
withReader input action =
  bracket (openFd input.path ReadOnly defaultFileFlags) closeFd $ \descriptor ->
    bracket (mallocBytes (8 * max 1 (min input.chunkStarts input.transactions))) free $ \memory ->
      action (descriptor, memory)

-- | Reads a chunk of the input into the memory of a reader: the count of
-- its starts, and the time of the read.
readChunk :: Input -> (Fd, Ptr Word8) -> Int -> IO (Int, Double)
readChunk input (descriptor, memory) chunk = do
  let starts = min input.chunkStarts (input.transactions - chunk * input.chunkStarts)
  ((), reading) <- timed (handle changed (readAt input.path descriptor (8 * chunk * input.chunkStarts) memory (8 * starts)))
  pure (starts, reading)
  where
    -- The size was right when the step started, so a file that ends
    -- inside a chunk was changed since
    changed :: IOException -> IO ()
    changed failure = throwIO . FilesDiffer $ printf "%s (chunk %d): did the file change?" (displayException failure) chunk
