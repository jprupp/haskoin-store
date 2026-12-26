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
-- that the later steps need from the blocks: the row and the index record of
-- each transaction in two flat files, the spend records in a file for each
-- scan, with the pieces that each range of heights has in them, the address
-- records in a file for each bucket of the addresses, the kept outputs in
-- files for each block file, and the totals of each block. The join reads a
-- block again in one rare case only: two blocks
-- for each spend of a transaction of a block that has another
-- transaction with the same first 8 bytes of id (none on mainnet).
--
-- == How
--
-- There are more scans than processors, and each takes the next block file
-- until there is none. It reads the file and its undo file whole, into
-- memory of the C heap that it keeps from one file to the next, unmasks
-- them, and gives them to the scanner kernel, which fills arrays with the
-- records of as many blocks as the arrays hold. The scan then empties the
-- arrays:
--
-- * the router kernel copies each spend record to the buffer of its range
--   of heights, and a buffer that is full is packed
--   ("Haskoin.Store.Settled.Build.Packed") and written at the end of the file
--   of the scan. Each scan has one file of its own and writes it from start
--   to end, which a drive takes several times faster than writes to a file
--   for each range. Which range a piece of a file is of stays in memory, for
--   the join: a t'Haskoin.Store.Settled.Build.ScanFiles.Piece';
-- * the router copies each address record to the buffer of the bucket that
--   the key of its address is in, and a buffer that is full is packed and
--   written at the end of the file of the bucket. The scans share these
--   files, each with a lock: a file for each scan and each bucket would be
--   too many to hold open;
-- * the kept outputs with their scripts are appended to the files of the
--   block file;
-- * the row and the index record of each transaction are written at the
--   place of its number. The blocks of a file are scanned in the order of
--   their heights, so that those of many blocks are one write;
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
-- such block in a file of its own, for the chain that the join gives:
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

import Control.Concurrent.Async (forConcurrently)
import Control.Concurrent.MVar (newMVar, withMVar)
import Control.Exception (Exception, bracket, throwIO, try)
import Control.Monad (filterM, forM_, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.Bytewise (decode)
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
import Haskoin.Network.Kind (KnownChain, Net)
import Haskoin.Store.BlockFiles (BlockReader (..), Kind (..), checksumSize, fileName, notHeld, readBlockBytes)
import Haskoin.Store.Database.Records (pokeTxidKey, txRecordSize)
import Haskoin.Store.Database.Schema (txidKeySize)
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
import Haskoin.Store.Settled.Build.Doubt (Claim (..), Settled (..), claims, holdsClaims, settleUndo)
import Haskoin.Store.Settled.Build.Drive
  ( Appender,
    SharedAppenders,
    appendTo,
    createFlat,
    readStart,
    timed,
    withAppender,
    withAppenders,
    withMemory,
    withReadMemory,
    writeAt,
    writeNext,
  )
import Haskoin.Store.Settled.Build.Numbers (pokeBE32)
import Haskoin.Store.Settled.Build.Packed (Form (..), addressForm, packBlocks, packBufferBytes, spendForm)
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Build.ScanPlan
import Haskoin.Store.Settled.Kernel.Route (Buckets, RouteError, drain, route, routeEvenly, withBuckets)
import Haskoin.Store.Settled.Kernel.Scan (BlockPlace (..), Refusal (..), ScanError (..), unmask, unmaskInPlace)
import Haskoin.Store.Settled.Kernel.ScanRecords
  ( AddressKeys,
    Batch (..),
    BlockJob (..),
    ScanArrays,
    UndoPlace (..),
    addressKeys,
    batchBlocks,
    scanBlockRecords,
    withRecordScans,
    withScanArrays,
  )
import Haskoin.Store.Settled.Kernel.Spend (spendSize)
import Haskoin.Store.Settled.Scan.BuildRecord
  ( BlockRecords (..),
    BlockResult (..),
    KeptOutput (..),
    TxPlace (..),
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
import Sediment.Seeded (Seed)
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
    spendsWritten :: !Int,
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
        spendsWritten = a.spendsWritten + b.spendsWritten,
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
      "%d files at once, %d ranges of heights and %d buckets of addresses with buffers of %d KiB"
      plan.scanners
      (VU.length plan.heightRanges)
      plan.addressBuckets
      (plan.bufferBytes `div` 1024)

-- | A cost as a line for the log.
describeCost :: ScanCost -> Text
describeCost cost =
  T.pack $
    printf
      "done with the scan of %d MB of blocks and %d MB of undo data; seconds of all the threads together: \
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
-- The seed is that of the database, for the keys of the addresses.
--
-- The action is called with the number of each block file when its scan
-- is done, by one thread at a time: for a caller that shows progress.
scanToFiles ::
  (KnownChain n) =>
  ScanSettings ->
  Seed ->
  BlockReader n ->
  ChainMap ->
  [Doubt] ->
  (Int -> IO ()) ->
  IO (Either ScanFailure Scanned)
scanToFiles settings seed node chain = scanWithPlan (planOf settings chain) settings.folders seed node chain

-- | Step 2 with a plan that the caller gives: for a test, and for a
-- measure of plans that 'planScan' does not make.
scanWithPlan ::
  (KnownChain n) =>
  Plan ->
  ScanFolders ->
  Seed ->
  BlockReader n ->
  ChainMap ->
  [Doubt] ->
  (Int -> IO ()) ->
  IO (Either ScanFailure Scanned)
scanWithPlan plan folders seed node chain doubts report = try $ do
  mapM_ (createDirectoryIfMissing True) [folders.index, scanFolder folders]
  (marker, cost) <- scanFromNothing plan folders seed node chain doubts (filesOfChain chain) report
  pure (Scanned marker (Just cost))

-- | What the tasks of a run share.
data Run (n :: Net) = Run
  { plan :: !Plan,
    folders :: !ScanFolders,
    node :: !(BlockReader n),
    chain :: !ChainMap,
    -- | the number of the first transaction of each block
    firstTxs :: !(VU.Vector Int),
    addresses :: !AddressKeys,
    -- | the range of each height
    ranges :: !(VS.Vector Word32),
    -- | the undo records that each block of a doubt can have
    doubtful :: !(Map BlockHash [UndoPlace]),
    -- | where the records of the doubts end in each undo file that has
    -- some
    doubtEnds :: !(IntMap Int),
    -- | the spend records written of each range of heights, and the pieces
    -- of the files that hold them, the last one first
    spends :: !(V.Vector (IORef (Int, [Piece]))),
    -- | the files of the buckets of the address records, and the records
    -- written of each
    addressFiles :: !SharedAppenders,
    addressCounts :: !(V.Vector (IORef Int)),
    -- | the totals of each block, by height
    totals :: !(VSM.IOVector BlockResult),
    -- | the undo record that each block of a doubt got
    settled :: !(IORef [SettledUndo])
  }

-- | Step 2 for these files of a chain, in folders that hold nothing of
-- it: what it wrote, and what it cost.
scanFromNothing ::
  (KnownChain n) =>
  Plan ->
  ScanFolders ->
  Seed ->
  BlockReader n ->
  ChainMap ->
  [Doubt] ->
  [FileBlocks] ->
  (Int -> IO ()) ->
  IO (Marker, ScanCost)
scanFromNothing plan folders seed node chain doubts files report = do
  totals <- VSM.new blocks
  settled <- newIORef []
  spends <- V.replicateM (VU.length plan.heightRanges) (newIORef (0, []))
  addressCounts <- V.replicateM plan.addressBuckets (newIORef 0)
  createFlat (txRecordsFile folders) (txRecordSize * transactions)
  createFlat (idRecordsFile folders) (idRecordSize * transactions)
  forM_ [addressesFile, keptFile, scriptsFile, spendsFile] $ \path ->
    createDirectoryIfMissing True (takeDirectory (path folders 0))
  let runWith addressFiles =
        Run
          { plan,
            folders,
            node,
            chain,
            firstTxs,
            addresses = addressKeys node.network seed,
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
            addressFiles,
            addressCounts,
            totals,
            settled
          }
  (run, scanCost) <-
    withAppenders [addressesFile folders n | n <- [0 .. plan.addressBuckets - 1]] $ \addressFiles -> do
      let run = runWith addressFiles
      (run,) <$> runTasks run files report
  (marker, finishing) <- timed (finish run (sum [b.txCount | file <- files, b <- fileBlocks file]))
  let totalsBytes = sizeOf (undefined :: BlockResult) * blocks
      spendsWritten = sum [piece.size | pieces <- V.toList marker.spendPieces, piece <- pieces]
      flatWritten = (txRecordSize + idRecordSize) * marker.transactions + totalsBytes
  pure (marker, scanCost <> mempty {spendsWritten, flatWritten, finishing})
  where
    blocks = chainLength chain
    firstTxs = firstTxNumbers chain
    transactions = VU.last firstTxs
    undoData place = UndoPlace place.offset place.size

-- | Runs the scans of a plan over these files, and gives what they cost.
-- Each scan takes the next file of the list until there is none, and the
-- caller is told of each file that was scanned.
runTasks :: (KnownChain n) => Run n -> [FileBlocks] -> (Int -> IO ()) -> IO ScanCost
runTasks run files report = do
  waiting <- newIORef files
  reporting <- newMVar ()
  let next = atomicModifyIORef' waiting (\case [] -> ([], Nothing); file : rest -> (rest, Just file))
      told blocks = withMVar reporting (const (report blocks.file))
  mconcat <$> forConcurrently [0 .. max 1 run.plan.scanners - 1] (scanner run files next told)

-- | A block file and its undo file in the memory of a scan, unmasked. The
-- bytes are valid until the scan loads its next file.
data Loaded = Loaded
  { blocks :: !FileBlocks,
    blockBytes :: !ByteString,
    undoBytes :: !ByteString,
    -- | the cost of the reads and of the unmasking
    cost :: !ScanCost
  }

-- | Loads a block file up to its last block of the chain, and its undo
-- file up to the last undo record of these blocks, or of their doubts,
-- into the memory of a scan.
loadFile :: Run n -> Task -> FileBlocks -> IO Loaded
loadFile run task blocks = do
  (blockBytes, blockCost) <- start BlockFile task.blockMemory (recordsEnd blocks)
  (undoBytes, undoCost) <- start UndoFile task.undoMemory (undoWanted run blocks)
  pure
    Loaded
      { blocks,
        blockBytes,
        undoBytes,
        cost = blockCost {blocksRead = BS.length blockBytes} <> undoCost {undoRead = BS.length undoBytes}
      }
  where
    -- A folder with no key masks nothing
    masked = BS.any (/= 0) (unmask run.node.key 0 (BS.replicate 8 0))
    start kind memory wanted = do
      (got, reading) <- timed (readStart memory (run.node.path </> fileName kind blocks.file) wanted)
      ((), unmasking) <- timed (when masked (unmaskInPlace run.node.key 0 memory got))
      -- No copy: the bytes stay in the memory of the scan
      bytes <- unsafePackCStringLen (castPtr memory, got)
      pure (bytes, mempty {reading, unmasking})

-- | The bytes that the scan of a file wants of its undo file.
undoWanted :: Run n -> FileBlocks -> Int
undoWanted run blocks = max (undoEnd blocks) (IntMap.findWithDefault 0 blocks.file run.doubtEnds)

-- | One scan: takes files until there is none, reads and scans each, and
-- then writes out what its buffers still hold. The action is called for
-- each file that was scanned. The memory of the scan has the room of the
-- largest of all these files. The rank of the scan names its file of spend
-- records.
scanner ::
  (KnownChain n) => Run n -> [FileBlocks] -> IO (Maybe FileBlocks) -> (FileBlocks -> IO ()) -> Int -> IO ScanCost
scanner run files next told rank =
  withBuckets (VU.length run.plan.heightRanges) run.plan.bufferBytes $ \spendBuffers ->
    withBuckets run.plan.addressBuckets run.plan.bufferBytes $ \addressBuffers ->
      withMemory packBufferBytes $ \packed ->
        withReadMemory (largest recordsEnd) $ \blockMemory ->
          withReadMemory (largest (undoWanted run)) $ \undoMemory ->
            withScanArrays (recordCapacity files) $ \arrays ->
              withAppender (spendsFile run.folders rank) $ \spendsOut ->
                withFlat (txRecordsFile run.folders) $ \txRecords ->
                  withFlat (idRecordsFile run.folders) $ \idRecords -> do
                    cost <- newIORef mempty
                    let task =
                          Task
                            { spendBuffers,
                              addressBuffers,
                              packed,
                              rank,
                              spendsOut,
                              txRecords,
                              idRecords,
                              cost,
                              blockMemory,
                              undoMemory,
                              arrays
                            }
                        go =
                          next >>= \case
                            Nothing -> pure ()
                            Just blocks -> do
                              loaded <- loadFile run task blocks
                              modifyIORef' cost (<> loaded.cost)
                              scanLoaded run task loaded
                              told blocks
                              go
                    go
                    ((), writing) <- timed $ do
                      drain spendBuffers (appendSpends run task)
                      drain addressBuffers (appendAddresses run task)
                    (<> mempty {writing}) <$> readIORef cost
  where
    largest size = maximum (0 : map size files)
    withFlat path = bracket (openFd path WriteOnly defaultFileFlags) closeFd . (. (path,))

-- | Packs the spend records of a range of heights and writes them at the
-- end of the file of the scan: this count of bytes of whole records. A
-- piece of the file is one block of packed records.
appendSpends :: Run n -> Task -> Int -> Ptr Word8 -> Int -> IO ()
appendSpends run task range records size = do
  packBlocks spendForm task.packed records count $ \block bytes -> do
    at <- writeNext task.spendsOut block bytes
    let !piece = Piece {file = task.rank, offset = at, size = bytes}
    changed (\(written, pieces) -> (written, piece : pieces))
  changed (\(written, pieces) -> let !after = written + count in (after, pieces))
  where
    count = size `div` spendForm.recordBytes
    changed change = atomicModifyIORef' (run.spends V.! range) (\before -> (change before, ()))

-- | Packs the address records of a bucket and writes them at the end of its
-- file: this count of bytes of whole records.
appendAddresses :: Run n -> Task -> Int -> Ptr Word8 -> Int -> IO ()
appendAddresses run task bucket records size = do
  packBlocks addressForm task.packed records count (appendTo run.addressFiles bucket)
  atomicModifyIORef' (run.addressCounts V.! bucket) (\before -> (before + count, ()))
  where
    count = size `div` addressForm.recordBytes

-- | What one scan holds: its buffers for the ranges of heights and for the
-- buckets of the addresses, the memory
-- that it packs in, its file of spend records, its own descriptors of the
-- flat files of the transactions, and its cost so far.
data Task = Task
  { spendBuffers :: !Buckets,
    addressBuffers :: !Buckets,
    -- | the memory that records are packed in, 'packBufferBytes'
    packed :: !(Ptr Word8),
    -- | the rank of the scan, which names its file of spend records
    rank :: !Int,
    spendsOut :: !Appender,
    txRecords :: !(FilePath, Fd),
    idRecords :: !(FilePath, Fd),
    cost :: !(IORef ScanCost),
    -- | where a block file and its undo file are read to, one after the
    -- other
    blockMemory :: !(Ptr Word8),
    undoMemory :: !(Ptr Word8),
    arrays :: !ScanArrays
  }

-- | Scans the blocks of the chain in a loaded file, in the order of
-- their heights, and puts their records where they go. Throws the
-- t'ScanFailure' of the first block that is refused.
scanLoaded :: (KnownChain n) => Run n -> Task -> Loaded -> IO ()
scanLoaded run task loaded = do
  jobs <- settleDoubts run loaded (sortOn (.height) (fileJobs run.firstTxs loaded.blocks))
  left <- newIORef jobs
  spent <- newIORef (mempty :: ScanCost)
  let scans = withRecordScans run.addresses task.arrays loaded.blockBytes loaded.undoBytes jobs
      file = loaded.blocks.file
      open path = withBinaryFile (path run.folders file) WriteMode
  ((), whole) <- timed . open keptFile $ \kept ->
    open scriptsFile $ \scripts -> void . scans $ \batch -> do
      these <-
        atomicModifyIORef' left (\waiting -> let (now, later) = splitAt (length batch.blocks) waiting in (later, now))
      results <- mapM (uncurry (accepted run)) (zip these batch.blocks)
      let parts = FileParts {kept, scripts}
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
  { kept :: !Handle,
    scripts :: !Handle
  }

-- | Puts the records of a batch of the kernel where they go: the blocks
-- of the batch with their totals, in the order of the arrays. The
-- spends and the address records go to the buffers of their buckets, and the
-- kept outputs to the file of the block file,
-- and the scripts of the kept outputs are taken from its bytes. What a
-- transaction has in a flat file goes to the place of its number. Gives the
-- time of the routing and of the writes.
storeBatch :: Run n -> Task -> FileParts -> ByteString -> [(BlockJob, BlockResult)] -> Batch -> IO ScanCost
storeBatch run task files blockBytes blocks batch = do
  writes <- newIORef 0
  let -- A full buffer, written at the end of its file
      flush append bucket bytes size = do
        ((), time) <- timed (append run task bucket bytes size)
        modifyIORef' writes (+ time)
  ((), routes) <- timed $ do
    VS.unsafeWith batch.spends $ \spends ->
      route run.ranges task.spendBuffers spendSize (castPtr spends) (VS.length batch.spends) (flush appendSpends)
        >>= either unrouted pure
    VS.unsafeWith batch.addresses $ \records ->
      routeEvenly
        (fromIntegral run.plan.addressBuckets)
        task.addressBuffers
        addressForm.recordBytes
        (castPtr records)
        (VS.length batch.addresses)
        (flush appendAddresses)
        >>= either unrouted pure
  ((), placing) <- timed $ do
    VS.unsafeWith batch.kept $ \bytes ->
      hPutBuf files.kept bytes (sizeOf (undefined :: KeptOutput) * VS.length batch.kept)
    -- Only Bitcoin Cash has token prefixes, and no other network has its kept
    -- outputs read here. A refused block stopped the scan before
    when (isJust run.node.network.cashAddrPrefix) $
      forM_ (zip blocks (batchBlocks batch)) $ \((job, _), records) ->
        forM_ records $ \these -> mapM_ (BS.hPut files.scripts) (keptScripts blockBytes job these.kept)
    forM_ (placedRuns blocks) $ \(firstTx, from, count) -> do
      -- As many at a time as the memory of the task has room for
      let most = packBufferBytes `div` (txRecordSize + idRecordSize)
          ids = task.packed `plusPtr` (txRecordSize * most)
      forM_ [0, most .. count - 1] $ \done -> do
        let now = min most (count - done)
        pokeRecords batch (firstTx + done, from + done, now) task.packed ids
        uncurry writeAt task.txRecords (txRecordSize * (firstTx + done)) task.packed (txRecordSize * now)
        uncurry writeAt task.idRecords (idRecordSize * (firstTx + done)) ids (idRecordSize * now)
    forM_ blocks $ \(job, result) -> VSM.write run.totals (fromIntegral job.height) result
  flushed <- readIORef writes
  pure mempty {routing = routes - flushed, writing = flushed + placing}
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

-- | The bytes of a transaction in the index of the ids: its key, then its
-- number.
idRecordSize :: Int
idRecordSize = txidKeySize + 4

-- | Writes, for these transactions of a batch, given as in 'placedRuns',
-- their records of the table of the transactions and those of the index of
-- the ids ("Haskoin.Store.Database.Records"), as the import writes them: the
-- id with the place in the block, the place in its undo data and the position
-- of the first output, and the key of the id with the number. There are
-- millions in a file, so no value is made for any of them.
pokeRecords :: Batch -> (Int, Int, Int) -> Ptr Word8 -> Ptr Word8 -> IO ()
pokeRecords batch (firstTx, from, count) records ids =
  VS.unsafeWith batch.txs $ \rows ->
    let go i = when (i < count) $ do
          let -- a row starts with the id, in the byte order of the hash
              txid = castPtr (rows `advancePtr` (from + i))
              record = records `plusPtr` (txRecordSize * i)
              place = record `plusPtr` 32
              idRecord = ids `plusPtr` (idRecordSize * i)
              TxPlace {offset, firstOutput} = VS.unsafeIndex batch.txPlaces (from + i)
              UndoOffset undo = VS.unsafeIndex batch.undoOffsets (from + i)
          copyBytes record txid 32
          pokeBE32 place 0 offset
          pokeBE32 place 4 undo
          pokeBE32 place 8 firstOutput
          pokeTxidKey idRecord txid
          pokeBE32 idRecord txidKeySize (fromIntegral (firstTx + i))
          go (i + 1)
     in go 0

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
  spends <- mapM readIORef run.spends
  let spendCounts = V.convert (V.map fst spends)
  addressCounts <- V.convert <$> mapM readIORef run.addressCounts
  keptBytes <- sum <$> mapM (getFileSize . keptFile run.folders . fst) (chainByFile run.chain)
  let checked =
        [ ("transactions", summed (.txCount), transactions),
          ("spend records", summed (.spendCount), VU.sum spendCounts),
          ("address records", summed (.addressCount), VU.sum addressCounts),
          ("kept outputs", summed (.keptCount), fromIntegral keptBytes `div` sizeOf (undefined :: KeptOutput))
        ]
  forM_ checked $ \(what, scanned, written) ->
    unless (scanned == written) . throwIO . FilesDiffer $
      printf "%d %s were scanned, and the files hold %d" scanned (what :: String) written
  bracket (openFd path WriteOnly defaultFileFlags {creat = Just 0o644, exclusive = True}) closeFd $ \descriptor -> do
    VS.unsafeWith totals $ \bytes ->
      writeAt path descriptor 0 (castPtr bytes) (sizeOf (undefined :: BlockResult) * VS.length totals)
  settled <- sortOn (.height) <$> readIORef run.settled
  unless (null settled) (BS.writeFile (settledFile run.folders) (encodeSettled settled))
  pure
    Marker
      { tipHeight,
        tipHash,
        transactions,
        inputs = summed (.inputCount),
        outputs = summed (.outputCount),
        addressCounts,
        heightRanges = run.plan.heightRanges,
        spendCounts,
        spendPieces = V.map (reverse . snd) spends
      }
  where
    (tipHeight, tipHash) = chainEnd run.node.network run.chain
    path = totalsFile run.folders
