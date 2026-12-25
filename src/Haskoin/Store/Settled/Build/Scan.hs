-- |
-- Module      : Haskoin.Store.Settled.Build.Scan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The scan of a bootstrap ("Haskoin.Store.Bootstrap"): every block of the
-- main chain, with its records written to files. The plan is in
-- "Haskoin.Store.Settled.Build.ScanPlan", and the files in
-- "Haskoin.Store.Settled.Build.ScanFiles".
--
-- == What it does
--
-- 'scanToFiles' takes the map of a chain and leaves, on the drive, all
-- that the later steps need from the blocks: the place and the start of
-- the id of each transaction in two flat files, the spend records in a
-- file for each range of heights, the outputs with an address and the
-- facts of the blocks in two files for each block file, and the totals of
-- each block. The join reads a block again in one rare case only: two blocks
-- for each spend of a transaction of a block that has another
-- transaction with the same first 8 bytes of id (none on mainnet).
--
-- == How
--
-- Readers load a block file and its undo file whole, into memory of the
-- C heap, ahead of the scans. Each scan takes a file that is ready and
-- gives it to the scanner kernel, which fills arrays with the records of
-- as many blocks as the arrays hold. The scan then empties the arrays:
--
-- * the router kernel copies each spend record to the buffer of its range
--   of heights, and a buffer that is full is packed and written at the end
--   of the file of its range ("Haskoin.Store.Settled.Build.Packed",
--   "Haskoin.Store.Settled.Build.BucketFiles");
-- * the address records, packed too, the kept outputs with their scripts,
--   and the facts of the blocks are appended to the files of the block file;
-- * the places and the starts of the ids are written as they are, at 8
--   times the number of their first transaction. The blocks of a file
--   are scanned in the order of their heights, so that those of many
--   blocks are one write;
-- * the totals of each block go to an array in memory, 56 bytes for each
--   block of the chain, which is written once at the end.
--
-- Haskell works for each file, each batch of the kernel, each block and
-- each full buffer, and for a record only where it packs it.
-- The two flat files get their whole size when they are created, so that
-- the file system lays them out in one piece where it can, and a drive
-- that is too small is seen at the start.
--
-- == A block that fails
--
-- A block that the scanner kernel refuses stops the build, with a
-- t'ScanFailure' that names the block, its file and the refusal: an
-- index with a block missing answers wrong. The bootstrap deletes what
-- was written and is not resumed. Undo data that
-- Bitcoin Core wrote before version 0.15 is such a refusal, with a
-- message of its own ('describeFailure').
--
-- A block of a 'Haskoin.Store.NodeFiles.ChainMap.Doubt' is scanned alone
-- first, with each record of the doubt, and gets the one that fits it
-- ("Haskoin.Store.Settled.Build.Doubt"). The step leaves the record of each
-- such block in a file of its own, for the table of blocks of the join:
-- a t'Haskoin.Store.Settled.Build.ScanFiles.SettledUndo'.
--
-- An 'IOError', such as a drive that is full, is thrown as it is.
module Haskoin.Store.Settled.Build.Scan
  ( -- * The step
    scanToFiles,
    scanWithPlan,
    planOf,
    Scanned (..),
    ScanCost (..),
    describePlan,
    describeCost,

    -- * A build that stops
    ScanFailure (..),
    FailedBlock (..),
    describeFailure,
  )
where

import Control.Concurrent.Async (concurrently, replicateConcurrently)
import Control.Concurrent.Chan (newChan, readChan, writeChan)
import Control.Concurrent.MVar (newMVar, withMVar)
import Control.Concurrent.QSem (newQSem, signalQSem, waitQSem)
import Control.Exception (Exception, bracket, finally, throwIO, try)
import Control.Monad (filterM, forM_, replicateM_, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (unsafeCreate)
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.Bytewise (decode, runPut)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word8)
import Foreign.Marshal.Array (advancePtr)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (sizeOf)
import Haskoin.Block.Common (Block, BlockHash, BlockHeight, blockHashToHex)
import Haskoin.Network.Data (Network)
import Haskoin.Network.Kind (KnownChain, Net)
import Haskoin.Store.BlockFiles (BlockReader (..), Kind (..), checksumSize, fileName, notHeld, readBlockBytes)
import Haskoin.Store.Bootstrap.Blocks (BlockFacts (..), putFacts)
import Haskoin.Store.Database.Records (txPlaceSize)
import Haskoin.Store.NodeFiles (Place (..), decodeUndo)
import Haskoin.Store.NodeFiles.ChainMap
  ( ChainBlock (..),
    ChainMap,
    Doubt (..),
    LinkedBlock (..),
    chainBlock,
    chainByFile,
    chainLength,
  )
import Haskoin.Store.Settled.Build.BucketFiles
import Haskoin.Store.Settled.Build.Doubt (Claim (..), Settled (..), claims, holdsClaims, settleUndo)
import Haskoin.Store.Settled.Build.Drive
  ( Arena,
    createFlat,
    readStart,
    release,
    timed,
    withArena,
    withMemory,
    writeAt,
  )
import Haskoin.Store.Settled.Build.Numbers (pokeBE32)
import Haskoin.Store.Settled.Build.Packed (Form (..), fundingForm, packBlocks, packBufferBytes, spendForm)
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Build.ScanPlan
import Haskoin.Store.Settled.Kernel.Route (Buckets, RouteError, drain, route, withBuckets)
import Haskoin.Store.Settled.Kernel.Scan (BlockPlace (..), Refusal (..), ScanError (..), unmask, unmaskInPlace)
import Haskoin.Store.Settled.Kernel.ScanRecords
  ( AddressKinds,
    Batch (..),
    BlockJob (..),
    UndoPlace (..),
    addressKinds,
    batchBlocks,
    scanBlockRecords,
    withRecordScans,
  )
import Haskoin.Store.Settled.Kernel.Spend (spendSize)
import Haskoin.Store.Settled.Scan.BuildRecord
  ( BlockRecords (..),
    BlockResult (..),
    KeptOutput (..),
    TxPlace (..),
    TxRow (..),
    UndoOffset (..),
  )
import Haskoin.Store.Settled.Scan.Plan
  ( FileBlocks (..),
    chainEnd,
    fileBlocks,
    fileJobs,
    filesOfChain,
    firstTxNumbers,
    recordCapacity,
    recordsEnd,
    undoEnd,
  )
import System.Directory (createDirectoryIfMissing, getFileSize)
import System.FilePath (takeDirectory, (</>))
import System.IO (Handle, IOMode (WriteMode), hPutBuf, withBinaryFile)
import System.Posix.IO (OpenFileFlags (..), OpenMode (WriteOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd)
import Text.Printf (printf)

-- | A step 2 that is complete.
data Scanned = Scanned
  { -- | what the step leaves for the steps after it
    marker :: !Marker,
    -- | What the step cost.
    cost :: !(Maybe ScanCost)
  }
  deriving (Eq, Show)

-- | What a run of step 2 cost. The times are in seconds, summed over the
-- threads, so their sum is above the time that the step took.
data ScanCost = ScanCost
  { -- | the bytes read from the block files
    blocksRead :: !Int,
    -- | the bytes read from the undo files
    undoRead :: !Int,
    -- | the bytes written to the files of the spend records
    bucketsWritten :: !Int,
    -- | the bytes written to the two flat files and to the file of the
    -- totals
    flatWritten :: !Int,
    -- | the time of the reads of the node's files
    reading :: !Double,
    -- | the time of the unmasking
    unmasking :: !Double,
    -- | the time of the scanner kernel, with the work for each block
    scanning :: !Double,
    -- | the time of the router kernel
    routing :: !Double,
    -- | the time of the writes, with the packing: the full buffers and the
    -- files of the block files, and the flat files
    writing :: !Double,
    -- | The time, not summed, that the end of the step took: the last
    -- writes to the drive, and the marker.
    finishing :: !Double
  }
  deriving (Eq, Show)

-- | The costs of two parts of a run.
instance Semigroup ScanCost where
  a <> b =
    ScanCost
      { blocksRead = a.blocksRead + b.blocksRead,
        undoRead = a.undoRead + b.undoRead,
        bucketsWritten = a.bucketsWritten + b.bucketsWritten,
        flatWritten = a.flatWritten + b.flatWritten,
        reading = a.reading + b.reading,
        unmasking = a.unmasking + b.unmasking,
        scanning = a.scanning + b.scanning,
        routing = a.routing + b.routing,
        writing = a.writing + b.writing,
        finishing = a.finishing + b.finishing
      }

-- | The cost of nothing.
instance Monoid ScanCost where
  mempty = ScanCost 0 0 0 0 0 0 0 0 0 0

-- | A plan as a line for the log.
describePlan :: Plan -> Text
describePlan plan =
  T.pack $
    printf
      "%d scans at once, %d readers, %d files in memory, %d ranges of heights with buffers of %d KiB"
      plan.scanners
      plan.readers
      plan.filesInMemory
      (VU.length plan.heightRanges)
      (plan.bufferBytes `div` 1024)

-- | A cost as a line for the log.
describeCost :: ScanCost -> Text
describeCost cost =
  T.pack $
    printf
      "scanned %d MB of blocks and %d MB of undo data; seconds of all the threads together: \
      \reading %.0f, unmasking %.0f, scanning %.0f, routing %.0f, writing %.0f; finishing %.1f"
      (cost.blocksRead `div` 1000000)
      (cost.undoRead `div` 1000000)
      cost.reading
      cost.unmasking
      cost.scanning
      cost.routing
      cost.writing
      cost.finishing

-- | A block of the main chain whose scan is not right.
data FailedBlock = FailedBlock
  { height :: !BlockHeight,
    hash :: !BlockHash,
    -- | where the block is in the block files
    place :: !Place,
    failure :: !ScanError
  }
  deriving (Eq, Show)

-- | Why step 2 stopped.
data ScanFailure
  = -- | the scanner kernel refused a block of the chain
    BlockFailed !FailedBlock
  | -- | The block at this height, with this hash, is in a doubt, and
    -- several undo records are accepted for it and give records that
    -- differ: the number of the undo file, and the records. See
    -- "Haskoin.Store.Settled.Build.Doubt".
    DoubtUnsettled !BlockHeight !BlockHash !Int ![UndoPlace]
  | -- | The files do not hold what the scan gave, which is a mistake in
    -- this program: the text says what differs.
    FilesDiffer !String
  deriving (Eq, Show)

instance Exception ScanFailure

-- | A failure as a message for the user of the bootstrap: the block, its
-- file and the refusal.
describeFailure :: ScanFailure -> String
describeFailure = \case
  BlockFailed failed -> case failed.failure of
    ScanError UndoNoHeight _ ->
      printf
        "Block %d (%s) spends an output for which %s gives no height: Bitcoin Core wrote this undo data \
        \before version 0.15. The bootstrap needs the height of every spent output. Run the node once with \
        \-reindex, which writes its block and undo files again, then start the bootstrap again."
        failed.height
        (blockHashToHex failed.hash)
        (fileName UndoFile failed.place.file)
    refused
      | fromEnum refused.refusal >= fromEnum UndoOutsideBuffer
          && fromEnum refused.refusal <= fromEnum UndoAmountOverflow ->
          printf
            "The undo record of block %d (%s), in %s, was refused: %s at byte %d of its undo data. \
            \The block is at byte %d of %s."
            failed.height
            (blockHashToHex failed.hash)
            (fileName UndoFile failed.place.file)
            (show refused.refusal)
            refused.offset
            failed.place.offset
            (fileName BlockFile failed.place.file)
      | otherwise -> block failed (printf "%s at byte %d of the block" (show refused.refusal) refused.offset)
  DoubtUnsettled height hash file places ->
    printf
      "Block %d (%s) has a rival block with the same parent, and %d undo records of %s fit it. \
      \The bootstrap cannot tell which one is its own."
      height
      (blockHashToHex hash)
      (length places)
      (fileName UndoFile file)
  FilesDiffer what -> "The files of the scan are not what the scan gave: " <> what
  where
    block :: FailedBlock -> String -> String
    block failed =
      printf
        "Block %d (%s), at byte %d of %s, was refused: %s."
        failed.height
        (blockHashToHex failed.hash)
        failed.place.offset
        (fileName BlockFile failed.place.file)

-- | The plan of step 2 for these settings and this chain.
planOf :: ScanSettings -> ChainMap -> Plan
planOf settings chain = planScan settings.machine (chainSize firstTxs (filesOfChain chain)) firstTxs
  where
    firstTxs = firstTxNumbers chain

-- | Step 2 of the first build, for the chain of a map and the doubts of
-- its pairing ('Haskoin.Store.NodeFiles.ChainMap.doubts'), with the plan of
-- 'planOf'. See the head of the module.
--
-- The chain must be the one that the index is built for: a caller that
-- indexes the settled blocks only gives the map that ends at the last of
-- them ('Haskoin.Store.NodeFiles.ChainMap.chainTo').
--
-- The action is called with the number of each block file when its scan
-- is done, by one thread at a time: for a caller that shows progress.
scanToFiles ::
  (KnownChain n) =>
  ScanSettings ->
  BlockReader n ->
  ChainMap ->
  [Doubt] ->
  (Int -> IO ()) ->
  IO (Either ScanFailure Scanned)
scanToFiles settings node chain = scanWithPlan (planOf settings chain) settings.folders node chain

-- | Step 2 with a plan that the caller gives: for a test, and for a
-- measure of plans that 'planScan' does not make.
scanWithPlan ::
  (KnownChain n) =>
  Plan ->
  ScanFolders ->
  BlockReader n ->
  ChainMap ->
  [Doubt] ->
  (Int -> IO ()) ->
  IO (Either ScanFailure Scanned)
scanWithPlan plan folders node chain doubts report = try $ do
  mapM_ (createDirectoryIfMissing True) [folders.index, scanFolder folders]
  (marker, cost) <- scanFromNothing plan folders node chain doubts (filesOfChain chain) report
  pure (Scanned marker (Just cost))

-- | What the tasks of a run share.
data Run (n :: Net) = Run
  { plan :: !Plan,
    folders :: !ScanFolders,
    node :: !(BlockReader n),
    chain :: !ChainMap,
    -- | the number of the first transaction of each block
    firstTxs :: !(VU.Vector Int),
    addresses :: !AddressKinds,
    -- | the range of each height
    ranges :: !(VS.Vector Word32),
    -- | the undo records that each block of a doubt can have
    doubtful :: !(Map BlockHash [UndoPlace]),
    -- | where the records of the doubts end in each undo file that has
    -- some
    doubtEnds :: !(IntMap Int),
    spends :: !BucketFiles,
    -- | the spend records written to the file of each range
    spendCounts :: !(V.Vector (IORef Int)),
    -- | the fundings written, of all the block files
    fundingCount :: !(IORef Int),
    -- | the totals of each block, by height
    totals :: !(VSM.IOVector BlockResult),
    -- | the undo record that each block of a doubt got
    settled :: !(IORef [SettledUndo]),
    -- | the memory of the files that are loaded
    arena :: !Arena
  }

-- | Step 2 for these files of a chain, in folders that hold nothing of
-- it: what it wrote, and what it cost.
scanFromNothing ::
  (KnownChain n) =>
  Plan ->
  ScanFolders ->
  BlockReader n ->
  ChainMap ->
  [Doubt] ->
  [FileBlocks] ->
  (Int -> IO ()) ->
  IO (Marker, ScanCost)
scanFromNothing plan folders node chain doubts files report = do
  totals <- VSM.new blocks
  settled <- newIORef []
  spendCounts <- V.replicateM (VU.length plan.heightRanges) (newIORef 0)
  fundingCount <- newIORef 0
  createFlat (txsFile folders) (8 * transactions)
  createFlat (txIdsFile folders) (8 * transactions)
  forM_ [fundingsFile, keptFile, scriptsFile, factsFile] $ \path ->
    createDirectoryIfMissing True (takeDirectory (path folders 0))
  withSpendFiles $ \spends -> withArena $ \arena -> do
    let run =
          Run
            { plan,
              folders,
              node,
              chain,
              firstTxs,
              addresses = addressKinds node.network,
              ranges = rangeTable blocks plan.heightRanges,
              doubtful =
                Map.fromListWith (<>) [(hash, map undoData doubt.records) | doubt <- doubts, hash <- doubt.blocks],
              doubtEnds =
                IntMap.fromListWith
                  max
                  [ (place.file, place.offset + place.size + checksumSize)
                  | doubt <- doubts,
                    place <- doubt.records
                  ],
              spends,
              spendCounts,
              fundingCount,
              totals,
              settled,
              arena
            }
    scanCost <- runTasks run files report
    (marker, finishing) <- timed (finish run (sum [b.txCount | file <- files, b <- fileBlocks file]))
    bucketsWritten <- VU.sum <$> bucketSizes spends
    let totalsBytes = sizeOf (undefined :: BlockResult) * blocks
        flatWritten = 16 * marker.transactions + totalsBytes
    pure (marker, scanCost <> mempty {bucketsWritten, flatWritten, finishing})
  where
    blocks = chainLength chain
    firstTxs = firstTxNumbers chain
    transactions = VU.last firstTxs
    undoData place = UndoPlace place.offset place.size
    withSpendFiles =
      bracket
        (createBuckets (spendsFolder folders) (map (spendsFile folders) [0 .. VU.length plan.heightRanges - 1]))
        closeBuckets

-- | Runs the readers and the scans of a plan over these files, and gives
-- what they cost.
--
-- A reader takes the next file of the list when the memory has room for
-- one more, loads it and puts it in the queue. A scan takes a file of
-- the queue, and makes room when it is done. When the readers are done,
-- each scan finds the end of the queue.
runTasks :: (KnownChain n) => Run n -> [FileBlocks] -> (Int -> IO ()) -> IO ScanCost
runTasks run files report = do
  waiting <- newIORef files
  ready <- newChan
  room <- newQSem (max 1 run.plan.filesInMemory)
  reporting <- newMVar ()
  let next = atomicModifyIORef' waiting (\case [] -> ([], Nothing); file : rest -> (rest, Just file))
      reader cost =
        next >>= \case
          Nothing -> pure cost
          Just blocks -> do
            waitQSem room
            loaded <- loadFile run blocks
            writeChan ready (Just loaded)
            reader $! cost <> loaded.cost
      readers = do
        costs <- replicateConcurrently (max 1 run.plan.readers) (reader mempty)
        replicateM_ scans (writeChan ready Nothing)
        pure costs
      scans = max 1 run.plan.scanners
      -- The memory of a file is freed when its scan ends, however it
      -- ends, and the caller is told of a file that was scanned
      freed loaded = mapM_ (release run.arena) loaded.memory >> signalQSem room
      told loaded = withMVar reporting (const (report loaded.blocks.file))
      scan = scanner run (readChan ready) freed told
  (loaded, scanned) <- concurrently readers (replicateConcurrently scans scan)
  pure (mconcat loaded <> mconcat scanned)

-- | A block file and its undo file in memory, unmasked.
data Loaded = Loaded
  { blocks :: !FileBlocks,
    blockBytes :: !ByteString,
    undoBytes :: !ByteString,
    -- | the memory of the arena that the bytes of the two files are in
    memory :: ![Ptr Word8],
    -- | the cost of the reads and of the unmasking
    cost :: !ScanCost
  }

-- | Loads a block file up to its last block of the chain, and its undo
-- file up to the last undo record of these blocks, or of their doubts.
loadFile :: Run n -> FileBlocks -> IO Loaded
loadFile run blocks = do
  (blockMemory, blockBytes, blockCost) <- start BlockFile (recordsEnd blocks)
  (undoMemory, undoBytes, undoCost) <-
    start UndoFile (max (undoEnd blocks) (IntMap.findWithDefault 0 blocks.file run.doubtEnds))
  pure
    Loaded
      { blocks,
        blockBytes,
        undoBytes,
        memory = [blockMemory, undoMemory],
        cost = blockCost {blocksRead = BS.length blockBytes} <> undoCost {undoRead = BS.length undoBytes}
      }
  where
    -- A folder with no key masks nothing
    masked = BS.any (/= 0) (unmask run.node.key 0 (BS.replicate 8 0))
    start kind wanted = do
      let path = run.node.path </> fileName kind blocks.file
      ((memory, got), reading) <- timed (readStart run.arena path wanted)
      ((), unmasking) <- timed (when masked (unmaskInPlace run.node.key 0 memory got))
      -- No copy: the bytes stay in the memory of the arena
      bytes <- unsafePackCStringLen (castPtr memory, got)
      pure (memory, bytes, mempty {reading, unmasking})

-- | One scan: takes loaded files until there is none, scans each, and
-- then writes out what its buffers still hold. The second action is
-- called for each file when its scan ends, or fails, and the third one
-- after it for a file that was scanned.
scanner :: (KnownChain n) => Run n -> IO (Maybe Loaded) -> (Loaded -> IO ()) -> (Loaded -> IO ()) -> IO ScanCost
scanner run nextLoaded freed told =
  withBuckets (VU.length run.plan.heightRanges) run.plan.bufferBytes $ \spendBuffers ->
    withMemory packBufferBytes $ \packed ->
      withFlat (txsFile run.folders) $ \txs ->
        withFlat (txIdsFile run.folders) $ \txIds -> do
          cost <- newIORef mempty
          let task = Task {spendBuffers, packed, txs, txIds, cost}
              go =
                nextLoaded >>= \case
                  Nothing -> pure ()
                  Just loaded -> do
                    scanLoaded run task loaded `finally` freed loaded
                    told loaded
                    go
          go
          ((), writing) <- timed (drain spendBuffers (appendSpends run task))
          (<> mempty {writing}) <$> readIORef cost
  where
    withFlat path = bracket (openFd path WriteOnly defaultFileFlags) closeFd . (. (path,))

-- | Packs the spend records of a range of heights and writes them at the
-- end of the file of the range: this count of bytes of whole records.
appendSpends :: Run n -> Task -> Int -> Ptr Word8 -> Int -> IO ()
appendSpends run task range records size = do
  packBlocks spendForm task.packed records count (appendTo run.spends range)
  atomicModifyIORef' (run.spendCounts V.! range) (\before -> (before + count, ()))
  where
    count = size `div` spendForm.recordBytes

-- | What one scan holds: its buffers for the ranges of heights, the memory
-- that it packs in, its own descriptors of the two flat files, and its cost
-- so far.
data Task = Task
  { spendBuffers :: !Buckets,
    -- | the memory that records are packed in, 'packBufferBytes'
    packed :: !(Ptr Word8),
    txs :: !(FilePath, Fd),
    txIds :: !(FilePath, Fd),
    cost :: !(IORef ScanCost)
  }

-- | Scans the blocks of the chain in a loaded file, in the order of
-- their heights, and puts their records where they go. Throws the
-- t'ScanFailure' of the first block that is refused.
scanLoaded :: (KnownChain n) => Run n -> Task -> Loaded -> IO ()
scanLoaded run task loaded = do
  jobs <- settleDoubts run loaded (sortOn (.height) (fileJobs run.firstTxs loaded.blocks))
  left <- newIORef jobs
  spent <- newIORef (mempty :: ScanCost)
  let scans = withRecordScans run.addresses (recordCapacity loaded.blocks) loaded.blockBytes loaded.undoBytes jobs
      file = loaded.blocks.file
      open path = withBinaryFile (path run.folders file) WriteMode
  ((), whole) <- timed . open fundingsFile $ \fundings -> open keptFile $ \kept ->
    open scriptsFile $ \scripts -> open factsFile $ \facts -> void . scans $ \batch -> do
      these <-
        atomicModifyIORef' left (\waiting -> let (now, later) = splitAt (length batch.blocks) waiting in (later, now))
      results <- mapM (uncurry (accepted run)) (zip these batch.blocks)
      let parts = FileParts {fundings, kept, scripts, facts}
      cost <- storeBatch run task parts loaded.blockBytes (zip these results) batch
      modifyIORef' spent (<> cost)
  -- The kernel had the time that the storing did not take
  stored <- readIORef spent
  modifyIORef' task.cost (<> stored {scanning = whole - stored.routing - stored.writing})

-- | The totals of a block that the kernel scanned, or the failure of the
-- build for a block that it refused.
accepted :: Run n -> BlockJob -> Either ScanError BlockResult -> IO BlockResult
accepted run job = either (\refused -> throwIO . BlockFailed =<< failedBlock refused) pure
  where
    failedBlock refused = case chainBlock run.chain job.height of
      Just b -> pure (FailedBlock b.block.height b.block.hash b.block.place refused)
      -- Never: the jobs are those of the chain
      Nothing -> throwIO (FilesDiffer ("no block at height " <> show job.height))

-- | The files of a block file that is scanned
-- ("Haskoin.Store.Settled.Build.ScanFiles").
data FileParts = FileParts
  { fundings :: !Handle,
    kept :: !Handle,
    scripts :: !Handle,
    facts :: !Handle
  }

-- | Puts the records of a batch of the kernel where they go: the blocks
-- of the batch with their totals, in the order of the arrays. The
-- fundings, packed, the kept outputs and the facts of each block go to the
-- files of its block file, and the scripts of the kept outputs are
-- taken from the bytes of the block file. Gives the time of the routing and
-- of the writes.
storeBatch :: Run n -> Task -> FileParts -> ByteString -> [(BlockJob, BlockResult)] -> Batch -> IO ScanCost
storeBatch run task files blockBytes blocks batch = do
  writes <- newIORef 0
  let -- A full buffer, written at the end of its bucket file
      flush bucket bytes size = do
        ((), time) <- timed (appendSpends run task bucket bytes size)
        modifyIORef' writes (+ time)
  ((), routes) <- timed . VS.unsafeWith batch.spends $ \spends ->
    route run.ranges task.spendBuffers spendSize (castPtr spends) (VS.length batch.spends) flush
      >>= either unrouted pure
  ((), placed) <- timed $ do
    VS.unsafeWith batch.addresses $ \records ->
      packBlocks fundingForm task.packed (castPtr records) (VS.length batch.addresses) (hPutBuf files.fundings)
    atomicModifyIORef' run.fundingCount (\before -> (before + VS.length batch.addresses, ()))
    VS.unsafeWith batch.kept $ \bytes ->
      hPutBuf files.kept bytes (sizeOf (undefined :: KeptOutput) * VS.length batch.kept)
    forM_ (zip blocks (batchBlocks batch)) $ \((job, result), records) ->
      case (records, chainBlock run.chain job.height) of
        (Right these, Just b) -> do
          BS.hPut files.facts (runPut (putFacts (factsOf run.node.network b.block.hash job result these)))
          -- Only Bitcoin Cash has token prefixes, and no other network has
          -- its kept outputs read here
          when (isJust run.node.network.cashAddrPrefix) $
            mapM_ (BS.hPut files.scripts) (keptScripts blockBytes job these.kept)
        -- Never: a refused block stopped the scan, and the jobs are those
        -- of the chain
        _ -> throwIO (FilesDiffer ("no facts for the block at height " <> show job.height))
    forM_ (placedRuns blocks) $ \(firstTx, from, count) -> do
      VS.unsafeWith batch.txPlaces $ \places ->
        uncurry writeAt task.txs (8 * firstTx) (places `plusPtr` (8 * from)) (8 * count)
      VS.unsafeWith batch.txIds $ \ids ->
        uncurry writeAt task.txIds (8 * firstTx) (ids `plusPtr` (8 * from)) (8 * count)
    forM_ blocks $ \(job, result) -> VSM.write run.totals (fromIntegral job.height) result
  flushed <- readIORef writes
  pure mempty {routing = routes - flushed, writing = flushed + placed}
  where
    unrouted :: RouteError -> IO ()
    unrouted why = throwIO (FilesDiffer ("a record has no bucket: " <> show why))

-- | The scripts that the kept outputs of a block name, in their order,
-- from the bytes of the block file.
keptScripts :: ByteString -> BlockJob -> VS.Vector KeptOutput -> [ByteString]
keptScripts blockBytes job kept =
  [ BS.take (fromIntegral k.scriptSize) (BS.drop (job.block.offset + fromIntegral k.scriptOffset) blockBytes)
  | k <- VS.toList kept,
    k.scriptSize > 0
  ]

-- | What the rows of the blocks need of a block that was scanned
-- ("Haskoin.Store.Bootstrap.Blocks"), as the import writes it
-- ("Haskoin.Store.Database.Logic"): its weight on a network with witnesses only,
-- the outputs of its transactions but the coinbase, the ids of its
-- transactions, and their places in the block and in its undo data, with
-- the position of the first output of each.
factsOf :: Network n -> BlockHash -> BlockJob -> BlockResult -> BlockRecords -> BlockFacts
factsOf net hash job result records =
  BlockFacts
    { hash,
      height = job.height,
      size = fromIntegral job.block.size,
      weight = if net.segWit then fromIntegral (3 * result.baseSize + job.block.size) else 0,
      outputs = result.amount - result.coinbaseAmount,
      fee = result.fees,
      txids = perTransaction 32 $ \to i ->
        -- a record starts with the id, in the byte order of the hash
        VS.unsafeWith records.txs $ \rows -> copyBytes to (castPtr (rows `advancePtr` i)) 32,
      places = perTransaction txPlaceSize $ \to i -> do
        let place = VS.unsafeIndex records.txPlaces i
            UndoOffset undo = VS.unsafeIndex records.undoOffsets i
        pokeBE32 to 0 place.offset
        pokeBE32 to 4 undo
        pokeBE32 to 8 place.firstOutput
    }
  where
    count = VS.length records.txs
    -- So many bytes for each transaction, which the action writes from the
    -- index of the transaction. A busy block has thousands, so no value is
    -- made for any of them
    perTransaction size write = unsafeCreate (size * count) (\to -> go to 0)
      where
        go to i = when (i < count) $ write to i >> go (to `plusPtr` size) (i + 1)

-- | The transactions of the blocks of a batch as runs that are written
-- at once: the number of the first transaction of a run, its index in
-- the arrays of the batch, and its count. Blocks that follow each other
-- in the chain and in the batch are one run.
placedRuns :: [(BlockJob, BlockResult)] -> [(Int, Int, Int)]
placedRuns = joined . snd . foldl' place (0, [])
  where
    -- The index of the next record, and the runs so far, last first
    place (from, runs) (job, result) = (from + result.txCount, (job.firstTx, from, result.txCount) : runs)
    joined = foldl' join []
    join ((firstTx, from, count) : later) (before, start, size)
      | before + size == firstTx && start + size == from = (before, start, size + count) : later
    join later run = run : later

-- | The jobs of a file, where each block of a doubt has the undo record
-- that fits it. Throws when a doubt cannot be settled.
settleDoubts :: (KnownChain n) => Run n -> Loaded -> [BlockJob] -> IO [BlockJob]
settleDoubts run loaded jobs
  | Map.null run.doubtful = pure jobs
  | otherwise = mapM settle jobs
  where
    hashes = Map.fromList [(b.height, b.hash) | b <- fileBlocks loaded.blocks]
    settle job = case Map.lookup job.height hashes >>= \hash -> (hash,) <$> Map.lookup hash run.doubtful of
      Nothing -> pure job
      Just (hash, places) ->
        let scanWith place =
              either
                (const Nothing)
                Just
                (scanBlockRecords run.addresses (withUndo job place) loaded.blockBytes loaded.undoBytes)
         in case settleUndo scanWith (maybe id (:) job.undo places) of
              Settled place -> chosen job place
              -- The scan of the file refuses the block, with the reason
              NoneAccepted -> pure job
              Unsettled fitting ->
                settleByChain run loaded job fitting >>= \case
                  Just place -> chosen job place
                  Nothing -> throwIO (DoubtUnsettled job.height hash loaded.blocks.file fitting)

    -- The job with the record of its block, which the run keeps for
    -- the file of the settled undo records
    chosen job place = do
      atomicModifyIORef' run.settled (\others -> (SettledUndo job.height place.offset place.size : others, ()))
      pure (withUndo job place)

-- | The undo record of a block among records that the scan accepts for
-- it and that differ: the one whose every claim the chain holds, if
-- there is one such record, or several that claim the same.
settleByChain :: forall n. (KnownChain n) => Run n -> Loaded -> BlockJob -> [UndoPlace] -> IO (Maybe UndoPlace)
settleByChain run loaded job places = case decode (slice job.block.offset job.block.size loaded.blockBytes) of
  Left _ -> pure Nothing
  Right (block :: Block n) -> do
    let claimed =
          [ (place, made)
          | place <- places,
            Right undo <- [decodeUndo run.node.network (slice place.offset place.size loaded.undoBytes)],
            Just made <- [claims block undo]
          ]
    held <- filterM (holds . snd) claimed
    pure $ case held of
      (place, made) : others | all ((== made) . snd) others -> Just place
      _ -> Nothing
  where
    slice offset size = BS.take size . BS.drop offset
    -- Whether the chain has the outputs of these claims: the block at
    -- each height that they name is read once
    holds made =
      and
        <$> mapM
          (\(height, there) -> maybe False (`holdsClaims` there) <$> blockAt height)
          (Map.toList byHeight)
      where
        byHeight = Map.fromListWith (<>) [(claim.height, [claim]) | claim <- made]
    blockAt :: BlockHeight -> IO (Maybe (Block n))
    blockAt height = case chainBlock run.chain height of
      Nothing -> pure Nothing
      Just found ->
        either (const Nothing) Just . decode
          <$> (readBlockBytes run.node found.block.place >>= whole height found.block.place)
    -- a block that the scan read and that is gone throws, as a failure of
    -- the system
    whole height place =
      maybe (ioError (userError (printf "Block %d could not be read again: %s" height (notHeld BlockFile place)))) pure

-- | A job with another undo record.
withUndo :: BlockJob -> UndoPlace -> BlockJob
withUndo job place = BlockJob job.block (Just place) job.height job.firstTx job.previous job.merkleRoot

-- | The end of a run whose every file is scanned: checks that the scan
-- counted this many transactions, those of its blocks, and that as many
-- records were written as the kernel counted, writes the totals, the
-- undo records of the blocks of doubts, has every file written to the
-- drive, and gives the marker to write.
finish :: Run n -> Int -> IO Marker
finish run transactions = do
  totals <- VS.unsafeFreeze run.totals
  let summed field = VS.foldl' (\total block -> total + field block) 0 totals
  spendCounts <- VU.fromList <$> mapM readIORef (V.toList run.spendCounts)
  fundings <- readIORef run.fundingCount
  keptBytes <- sum <$> mapM (getFileSize . keptFile run.folders . fst) (chainByFile run.chain)
  let checked =
        [ ("transactions", summed (.txCount), transactions),
          ("spend records", summed (.spendCount), VU.sum spendCounts),
          ("fundings", summed (.addressCount), fundings),
          ("kept outputs", summed (.keptCount), fromIntegral keptBytes `div` sizeOf (undefined :: KeptOutput))
        ]
  forM_ checked $ \(what, scanned, written) ->
    unless (scanned == written) . throwIO . FilesDiffer $
      printf "%d %s were scanned, and the files hold %d" scanned (what :: String) written
  bracket (openFd path WriteOnly defaultFileFlags {creat = Just 0o644, exclusive = True}) closeFd $ \descriptor -> do
    VS.unsafeWith totals $ \bytes ->
      writeWhole path descriptor (castPtr bytes) (sizeOf (undefined :: BlockResult) * VS.length totals)
  settled <- sortOn (.height) <$> readIORef run.settled
  unless (null settled) (BS.writeFile (settledFile run.folders) (encodeSettled settled))
  pure
    Marker
      { tipHeight,
        tipHash,
        transactions,
        inputs = summed (.inputCount),
        outputs = summed (.outputCount),
        fundings,
        heightRanges = run.plan.heightRanges,
        spendCounts
      }
  where
    (tipHeight, tipHash) = chainEnd run.node.network run.chain
    path = totalsFile run.folders
