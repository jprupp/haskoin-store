{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.Scan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Step 2 of the first build: the scan of every block of the main chain,
-- with its records written to files. This is the input and output of the
-- step. The plan is in "Haskoin.Store.Settled.Build.ScanPlan", and the files
-- and their marker in "Haskoin.Store.Settled.Build.ScanFiles".
--
-- == What it does
--
-- 'scanToFiles' takes the map of a chain and leaves, on the drive, all
-- that the later steps need from the blocks: the place and the start of
-- the id of each transaction in two flat files, the spend records in a
-- file for each range of heights, the funding and the history records in
-- a file for each bucket of address keys, the totals of each block, and
-- a marker. The later steps read a block again in two rare cases only:
-- step 3 reads two blocks for each spend of a transaction of a block
-- that has another transaction with the same first 8 bytes of id (none
-- on mainnet), and step 4 reads the whole ids of the transactions that
-- share the first 8 bytes of their id (four on mainnet).
--
-- == How
--
-- Readers load a block file and its undo file whole, into memory of the
-- C heap, ahead of the scans. Each scan takes a file that is ready and
-- gives it to the scanner kernel, which fills arrays with the records of
-- as many blocks as the arrays hold. The scan then empties the arrays:
--
-- * the router kernel copies each spend, funding and history record to
--   the buffer of its bucket, and a buffer that is full is written at the
--   end of its bucket file ("Haskoin.Store.Settled.Build.BucketFiles");
-- * the places and the starts of the ids are written as they are, at 8
--   times the number of their first transaction. The blocks of a file
--   are scanned in the order of their heights, so that those of many
--   blocks are one write;
-- * the totals of each block go to an array in memory, 48 bytes for each
--   block of the chain, which is written once at the end.
--
-- Haskell works for each file, each batch of the kernel, each block and
-- each full buffer, and never for a record. The two flat files get their
-- whole size when they are created, so that the file system lays them
-- out in one piece where it can, and a drive that is too small is seen
-- at the start.
--
-- == A build that stops
--
-- The marker is written last: after every file was written to the drive
-- and not only given to the system (@fsync@), under another name, then
-- renamed. A marker is there whole or not at all, and says the truth
-- after a loss of power.
--
-- A run that finds the marker of the chain that it is asked to scan does
-- nothing. Any other run starts step 2 from nothing: it deletes the
-- manifest of the index and the markers of the later steps, then its
-- own marker, then the folder @scan@ of the build folder with all that
-- is in it, and @txs.dat@ of the index folder
-- ('Haskoin.Store.Settled.Build.Step.startOver'). Nothing of a run that
-- stopped is used again: a file that was half written has no record of
-- where it stopped, and the step is a few minutes.
--
-- The first build deletes the temporary files of the step when the
-- steps that read them are complete ('releaseParts'). The marker then
-- says which parts are gone, and a step that needs one of them refuses
-- to run: step 2 must run again.
--
-- == A block that fails
--
-- A block that the scanner kernel refuses stops the build, with a
-- t'ScanFailure' that names the block, its file and the refusal: an
-- index with a block missing answers wrong. The files that were written
-- stay, with no marker, for the next run to delete. Undo data that
-- Bitcoin Core wrote before version 0.15 is such a refusal, with a
-- message of its own ('describeFailure').
--
-- A block of a 'Haskoin.Validation.NodeFiles.ChainMap.Doubt' is scanned alone
-- first, with each record of the doubt, and gets the one that fits it
-- ("Haskoin.Store.Settled.Build.Doubt"). The step leaves the record of each
-- such block in a file of its own, for the table of blocks of step 3:
-- a t'Haskoin.Store.Settled.Build.ScanFiles.SettledUndo'.
--
-- An 'IOError', such as a drive that is full, is thrown as it is.
module Haskoin.Store.Settled.Build.Scan
  ( -- * The step
    scanToFiles,
    scanWithPlan,
    scanPart,
    planOf,
    Scanned (..),
    ScanCost (..),

    -- * A build that stops
    ScanFailure (..),
    describeFailure,

    -- * The parts that the build deletes
    releaseParts,

    -- * The digests of the outputs
    digestsFile,

  )
where

import Control.Concurrent.Async (concurrently, mapConcurrently_, replicateConcurrently)
import Control.Concurrent.Chan (newChan, readChan, writeChan)
import Control.Concurrent.MVar (newMVar, withMVar)
import Control.Concurrent.QSem (newQSem, signalQSem, waitQSem)
import Control.Exception (Exception, bracket, finally, mask_, throwIO, try)
import Control.Monad (filterM, forM_, replicateM_, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub, sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word8)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (Storable, sizeOf)
import Data.Serialize (decode)
import Haskoin.Block.Common (Block, BlockHash, BlockHeight, blockHashToHex)
import Haskoin.Store.Settled.Build.BucketFiles
import Haskoin.Store.Settled.Build.Doubt (Claim (..), Settled (..), claims, holdsClaims, settleUndo)
import Haskoin.Store.Settled.Build.Drive (createFlat, syncFile, syncFolder, timed, writeAt, writeDurably)
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Build.ScanPlan
import Haskoin.Store.Settled.Build.Step (Settings (..), Step (ScanStep), startOver)
import Haskoin.Store.Settled.Build.Tip (chainPlaces)
import Haskoin.Store.Settled.Kernel.Route (Buckets, RouteError, Selector (..), drain, route, withBuckets)
import Haskoin.Store.Settled.Kernel.Scan (BlockPlace (..), Refusal (..), ScanError (..), unmaskInPlace)
import Haskoin.Store.Settled.Kernel.ScanRecords (AddressKinds, Batch (..), BlockJob (..), UndoPlace (..), addressKinds, scanBlockRecords, withDigestScans)
import Haskoin.Store.Settled.Kernel.Digest (Digests, encodeSums, readSums, withDigests)
import Haskoin.Validation.NodeFiles (Place (..))
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder (..), Kind (..), fileName, readBlock)
import Haskoin.Validation.NodeFiles.ChainMap (ChainBlock (..), ChainMap, Doubt (..), LinkedBlock (..), chainBlock, chainLength)
import Haskoin.Store.Settled.Node.BlocksFolder (checksumSize)
import Haskoin.Validation.NodeFiles (decodeUndo)
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..))
import Haskoin.Store.Settled.Scan.Plan (chainEnd, FileBlocks (..), fileBlocks, fileJobs, filesOfChain, firstTxNumbers, recordCapacity, recordsEnd, undoEnd)
import Haskoin.Store.Settled.Scan.Totals (FailedBlock (..), Failure (..))
import System.Directory (removePathForcibly)
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode), withBinaryFile)
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.IO (OpenFileFlags (..), OpenMode (ReadOnly, WriteOnly), closeFd, defaultFileFlags, fdReadBuf, openFd)
import System.Posix.Types (Fd)
import System.Posix.Unistd (fileSynchronise)
import Text.Printf (printf)

-- | A step 2 that is complete.
data Scanned = Scanned
  { -- | what the step leaves for the steps after it
    marker :: !Marker,
    -- | What the step cost. 'Nothing' when the files of this chain were
    -- there, complete, and nothing was done.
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
    -- | the bytes written to the bucket files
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
    -- | the time of the writes: the full buffers and the flat files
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

-- | A failure as a message for the user of the indexer: the block, its
-- file and the refusal.
describeFailure :: ScanFailure -> String
describeFailure = \case
  BlockFailed failed -> case failed.failure of
    Refused (ScanError UndoNoHeight _) ->
      printf
        "Block %d (%s) spends an output for which %s gives no height: Bitcoin Core wrote this undo data before version 0.15. The indexer needs the height of every spent output. Run the node once with -reindex, which writes its block and undo files again, then start the indexer again."
        failed.height
        (blockHashToHex failed.hash)
        (fileName UndoFile failed.place.file)
    Refused refused
      | fromEnum refused.refusal >= fromEnum UndoOutsideBuffer && fromEnum refused.refusal <= fromEnum UndoAmountOverflow ->
          printf
            "The undo record of block %d (%s), in %s, was refused: %s at byte %d of its undo data. The block is at byte %d of %s."
            failed.height
            (blockHashToHex failed.hash)
            (fileName UndoFile failed.place.file)
            (show refused.refusal)
            refused.offset
            failed.place.offset
            (fileName BlockFile failed.place.file)
      | otherwise -> block failed (printf "%s at byte %d of the block" (show refused.refusal) refused.offset)
    RootDiffers root -> block failed ("its transactions have the merkle root " <> show root)
  DoubtUnsettled height hash file places ->
    printf
      "Block %d (%s) has a rival block with the same parent, and %d undo records of %s fit it. The indexer cannot tell which one is its own."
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
planOf :: Settings -> ChainMap -> Plan
planOf settings chain = planScan settings.machine (chainSize firstTxs (filesOfChain chain)) firstTxs
  where
    firstTxs = firstTxNumbers chain

-- | Step 2 of the first build, for the chain of a map and the doubts of
-- its pairing ('Haskoin.Validation.NodeFiles.ChainMap.doubts'), with the plan of
-- 'planOf'. See the head of the module.
--
-- The chain must be the one that the index is built for: a caller that
-- indexes the settled blocks only gives the map that ends at the last of
-- them ('Haskoin.Validation.NodeFiles.ChainMap.chainTo').
--
-- The action is called with the number of each block file when its scan
-- is done, by one thread at a time: for a caller that shows progress.
scanToFiles :: Settings -> BlocksFolder -> ChainMap -> [Doubt] -> (Int -> IO ()) -> IO (Either ScanFailure Scanned)
scanToFiles settings node chain = scanWithPlan (planOf settings chain) settings.folders node chain

-- | Step 2 with a plan that the caller gives: for a test, and for a
-- measure of plans that 'planScan' does not make.
scanWithPlan :: Plan -> ScanFolders -> BlocksFolder -> ChainMap -> [Doubt] -> (Int -> IO ()) -> IO (Either ScanFailure Scanned)
scanWithPlan plan folders node chain doubts report = do
  found <- readMarker folders
  case found of
    Just marker | (marker.tipHeight, marker.tipHash) == tip -> pure (Right (Scanned marker Nothing))
    _ -> try $ do
      startOver folders ScanStep
      (marker, cost) <- scanFromNothing plan folders node chain doubts (filesOfChain chain) (writeDurably (markerFile folders) . encodeMarker) report
      pure (Scanned marker (Just cost))
  where
    tip = chainEnd node.network chain

-- | Step 2 for some of the block files of a chain, from nothing: for a
-- measure on a part of a chain, which no later step can use. The files
-- are those of 'Haskoin.Store.Settled.Scan.Plan.filesOfChain' that are
-- wanted. The flat files have the size of the whole chain, and hold
-- zeros for the blocks of the other files.
--
-- It writes no marker, and gives the one that it would write: its
-- counts are those of the blocks that were scanned.
scanPart :: Plan -> ScanFolders -> BlocksFolder -> ChainMap -> [Doubt] -> [FileBlocks] -> (Int -> IO ()) -> IO (Either ScanFailure Scanned)
scanPart plan folders node chain doubts files report = try $ do
  startOver folders ScanStep
  (marker, cost) <- scanFromNothing plan folders node chain doubts files (const (pure ())) report
  pure (Scanned marker (Just cost))

-- | Deletes these parts of the temporary files of a complete step 2:
-- writes the marker again with the parts among those that are gone,
-- then deletes their files, and gives the parts that the marker did not
-- name yet. A part that is gone already is deleted again, which does
-- nothing when its files are gone too: a run that stopped between the
-- marker and the files leaves them, and the next one deletes them. Does
-- nothing without a marker.
releaseParts :: ScanFolders -> [ScanPart] -> IO [ScanPart]
releaseParts folders parts =
  readMarker folders >>= \case
    Nothing -> pure []
    Just marker -> do
      let released = sort (nub (marker.released <> parts))
      unless (released == marker.released) $
        writeDurably (markerFile folders) (encodeMarker marker {released})
      forM_ (concatMap (partPaths folders) parts) removePathForcibly
      syncFolder (scanFolder folders)
      pure (filter (`notElem` marker.released) (nub parts))

-- | The bucket files that a plan has for a kind of record.
bucketsOf :: Plan -> RecordKind -> Int
bucketsOf plan = \case
  Spends -> VU.length plan.heightRanges
  Fundings -> plan.keyBuckets
  Histories -> plan.keyBuckets

-- | What the tasks of a run share.
data Run = Run
  { plan :: !Plan,
    -- | the sums of the digests of the outputs, which every scan adds to
    digests :: !Digests,
    folders :: !ScanFolders,
    node :: !BlocksFolder,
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
    fundings :: !BucketFiles,
    histories :: !BucketFiles,
    -- | the totals of each block, by height
    totals :: !(VSM.IOVector BlockResult),
    -- | the undo record that each block of a doubt got
    settled :: !(IORef [SettledUndo]),
    -- | the memory of the files that are loaded
    arena :: !Arena
  }

-- | Step 2 for these files of a chain, in folders that hold nothing of
-- it: the marker of what it wrote, and what it cost. The action gets the
-- marker when every file is on the drive.
scanFromNothing :: Plan -> ScanFolders -> BlocksFolder -> ChainMap -> [Doubt] -> [FileBlocks] -> (Marker -> IO ()) -> (Int -> IO ()) -> IO (Marker, ScanCost)
scanFromNothing plan folders node chain doubts files seal report = do
  totals <- VSM.new blocks
  settled <- newIORef []
  createFlat (txsFile folders) (8 * transactions)
  createFlat (txIdsFile folders) (8 * transactions)
  withBucketFiles Spends $ \spends -> withBucketFiles Fundings $ \fundings -> withBucketFiles Histories $ \histories -> withArena $ \arena -> do
    key <- withBinaryFile "/dev/urandom" ReadMode (`BS.hGet` 16)
    withDigests key blocks $ \digests -> do
     let run =
          Run
            { plan,
              digests,
              folders,
              node,
              chain,
              firstTxs,
              addresses = addressKinds node.network,
              ranges = rangeTable blocks plan.heightRanges,
              doubtful = Map.fromListWith (<>) [(hash, map undoData doubt.records) | doubt <- doubts, hash <- doubt.blocks],
              doubtEnds = IntMap.fromListWith max [(place.file, place.offset + place.size + checksumSize) | doubt <- doubts, place <- doubt.records],
              spends,
              fundings,
              histories,
              totals,
              settled,
               arena
             }
     scanCost <- runTasks run files report
     (marker, finishing) <- timed $ do
       marker <- finish run (sum [b.txCount | file <- files, b <- fileBlocks file])
       seal marker
       pure marker
     let bucketsWritten = sum [recordSize kind * VU.sum counts | (kind, counts) <- [(Spends, marker.spendCounts), (Fundings, marker.fundingCounts), (Histories, marker.historyCounts)]]
     pure (marker, scanCost <> mempty {bucketsWritten, flatWritten = 16 * marker.transactions + 48 * blocks, finishing})
  where
    blocks = chainLength chain
    firstTxs = firstTxNumbers chain
    transactions = VU.last firstTxs
    undoData place = UndoPlace place.offset place.size
    withBucketFiles kind = bracket (createBuckets (kindFolder folders kind) (map (bucketFile folders kind) [0 .. bucketsOf plan kind - 1])) closeBuckets

-- | Runs the readers and the scans of a plan over these files, and gives
-- what they cost.
--
-- A reader takes the next file of the list when the memory has room for
-- one more, loads it and puts it in the queue. A scan takes a file of
-- the queue, and makes room when it is done. When the readers are done,
-- each scan finds the end of the queue.
runTasks :: Run -> [FileBlocks] -> (Int -> IO ()) -> IO ScanCost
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
loadFile :: Run -> FileBlocks -> IO Loaded
loadFile run blocks = do
  (blockMemory, blockBytes, blockCost) <- start BlockFile (recordsEnd blocks)
  (undoMemory, undoBytes, undoCost) <- start UndoFile (max (undoEnd blocks) (IntMap.findWithDefault 0 blocks.file run.doubtEnds))
  pure
    Loaded
      { blocks,
        blockBytes,
        undoBytes,
        memory = [blockMemory, undoMemory],
        cost = blockCost {blocksRead = BS.length blockBytes} <> undoCost {undoRead = BS.length undoBytes}
      }
  where
    start kind wanted = do
      ((memory, got), reading) <- timed (readStart run.arena (run.node.path </> fileName kind blocks.file) wanted)
      ((), unmasking) <- timed (unmaskInPlace run.node.key 0 memory got)
      -- No copy: the bytes stay in the memory of the arena
      bytes <- unsafePackCStringLen (castPtr memory, got)
      pure (memory, bytes, mempty {reading, unmasking})

-- | One scan: takes loaded files until there is none, scans each, and
-- then writes out what its buffers still hold. The second action is
-- called for each file when its scan ends, or fails, and the third one
-- after it for a file that was scanned.
scanner :: Run -> IO (Maybe Loaded) -> (Loaded -> IO ()) -> (Loaded -> IO ()) -> IO ScanCost
scanner run nextLoaded freed told =
  withBuckets (bucketsOf run.plan Spends) run.plan.bufferBytes $ \spendBuffers ->
    withBuckets (bucketsOf run.plan Fundings) run.plan.bufferBytes $ \fundingBuffers ->
      withBuckets (bucketsOf run.plan Histories) run.plan.bufferBytes $ \historyBuffers ->
        withFlat (txsFile run.folders) $ \txs ->
          withFlat (txIdsFile run.folders) $ \txIds -> do
            cost <- newIORef mempty
            let task = Task {spendBuffers, fundingBuffers, historyBuffers, txs, txIds, cost}
                go =
                  nextLoaded >>= \case
                    Nothing -> pure ()
                    Just loaded -> do
                      scanLoaded run task loaded `finally` freed loaded
                      told loaded
                      go
            go
            ((), writing) <- timed $ do
              drain spendBuffers (appendTo run.spends)
              drain fundingBuffers (appendTo run.fundings)
              drain historyBuffers (appendTo run.histories)
            (<> mempty {writing}) <$> readIORef cost
  where
    withFlat path = bracket (openFd path WriteOnly defaultFileFlags) closeFd . (. (path,))

-- | What one scan holds: its buffers for the buckets of each kind, its
-- own descriptors of the two flat files, and its cost so far.
data Task = Task
  { spendBuffers :: !Buckets,
    fundingBuffers :: !Buckets,
    historyBuffers :: !Buckets,
    txs :: !(FilePath, Fd),
    txIds :: !(FilePath, Fd),
    cost :: !(IORef ScanCost)
  }

-- | Scans the blocks of the chain in a loaded file, in the order of
-- their heights, and puts their records where they go. Throws the
-- t'ScanFailure' of the first block that is refused.
scanLoaded :: Run -> Task -> Loaded -> IO ()
scanLoaded run task loaded = do
  jobs <- settleDoubts run loaded (sortOn (.height) (fileJobs run.firstTxs loaded.blocks))
  left <- newIORef jobs
  spent <- newIORef (mempty :: ScanCost)
  ((), whole) <- timed . void . withDigestScans (Just run.digests) run.addresses (recordCapacity loaded.blocks) loaded.blockBytes loaded.undoBytes jobs $ \batch -> do
    these <- atomicModifyIORef' left (\waiting -> let (now, later) = splitAt (length batch.blocks) waiting in (later, now))
    results <- mapM (uncurry (accepted run)) (zip these batch.blocks)
    cost <- storeBatch run task (zip these results) batch
    modifyIORef' spent (<> cost)
  -- The kernel had the time that the storing did not take
  stored <- readIORef spent
  modifyIORef' task.cost (<> stored {scanning = whole - stored.routing - stored.writing})

-- | The totals of a block that the kernel scanned, or the failure of the
-- build for a block that it refused.
accepted :: Run -> BlockJob -> Either ScanError BlockResult -> IO BlockResult
accepted run job = either (\refused -> throwIO . BlockFailed =<< failedBlock refused) pure
  where
    failedBlock refused = case chainBlock run.chain job.height of
      Just b -> pure (FailedBlock b.block.height b.block.hash b.block.place (Refused refused))
      -- Never: the jobs are those of the chain
      Nothing -> throwIO (FilesDiffer ("no block at height " <> show job.height))

-- | Puts the records of a batch of the kernel where they go: the blocks
-- of the batch with their totals, in the order of the arrays. Gives the
-- time of the routing and of the writes.
storeBatch :: Run -> Task -> [(BlockJob, BlockResult)] -> Batch -> IO ScanCost
storeBatch run task blocks batch = do
  writes <- newIORef 0
  let -- A full buffer, written at the end of its bucket file
      flush files bucket bytes size = do
        ((), time) <- timed (appendTo files bucket bytes size)
        modifyIORef' writes (+ time)
      routed :: (Storable a) => Selector -> Buckets -> BucketFiles -> VS.Vector a -> IO ()
      routed selector buffers files records =
        VS.unsafeWith records $ \bytes ->
          route selector buffers (recordBytes records) (castPtr bytes) (VS.length records) (flush files) >>= either unrouted pure
  ((), routes) <- timed $ do
    routed (Table run.ranges) task.spendBuffers run.spends batch.spends
    routed Even task.fundingBuffers run.fundings batch.fundings
    routed Even task.historyBuffers run.histories batch.histories
  ((), placed) <- timed $ do
    forM_ (placedRuns blocks) $ \(firstTx, from, count) -> do
      VS.unsafeWith batch.txPlaces (\places -> uncurry writeAt task.txs (8 * firstTx) (places `plusPtr` (8 * from)) (8 * count))
      VS.unsafeWith batch.txIds (\ids -> uncurry writeAt task.txIds (8 * firstTx) (ids `plusPtr` (8 * from)) (8 * count))
    forM_ blocks $ \(job, result) -> VSM.write run.totals (fromIntegral job.height) result
  flushed <- readIORef writes
  pure mempty {routing = routes - flushed, writing = flushed + placed}
  where
    recordBytes :: forall a. (Storable a) => VS.Vector a -> Int
    recordBytes _ = sizeOf (undefined :: a)
    unrouted :: RouteError -> IO ()
    unrouted why = throwIO (FilesDiffer ("a record has no bucket: " <> show why))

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
    join ((firstTx, from, count) : later) (before, start, size) | before + size == firstTx && start + size == from = (before, start, size + count) : later
    join later run = run : later

-- | The jobs of a file, where each block of a doubt has the undo record
-- that fits it. Throws when a doubt cannot be settled.
settleDoubts :: Run -> Loaded -> [BlockJob] -> IO [BlockJob]
settleDoubts run loaded jobs
  | Map.null run.doubtful = pure jobs
  | otherwise = mapM settle jobs
  where
    hashes = Map.fromList [(b.height, b.hash) | b <- fileBlocks loaded.blocks]
    settle job = case Map.lookup job.height hashes >>= \hash -> (hash,) <$> Map.lookup hash run.doubtful of
      Nothing -> pure job
      Just (hash, places) ->
        let scanWith place = either (const Nothing) Just (scanBlockRecords run.addresses (withUndo job place) loaded.blockBytes loaded.undoBytes)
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
settleByChain :: Run -> Loaded -> BlockJob -> [UndoPlace] -> IO (Maybe UndoPlace)
settleByChain run loaded job places = case decode (slice job.block.offset job.block.size loaded.blockBytes) of
  Left _ -> pure Nothing
  Right block -> do
    let claimed = [(place, made) | place <- places, Right undo <- [decodeUndo run.node.network (slice place.offset place.size loaded.undoBytes)], Just made <- [claims block undo]]
    held <- filterM (holds . snd) claimed
    pure $ case held of
      (place, made) : others | all ((== made) . snd) others -> Just place
      _ -> Nothing
  where
    slice offset size = BS.take size . BS.drop offset
    -- Whether the chain has the outputs of these claims: the block at
    -- each height that they name is read once
    holds made = and <$> mapM (\(height, there) -> maybe False (`holdsClaims` there) <$> blockAt height) (Map.toList byHeight)
      where
        byHeight = Map.fromListWith (<>) [(claim.height, [claim]) | claim <- made]
    blockAt :: BlockHeight -> IO (Maybe Block)
    blockAt height = case chainBlock run.chain height of
      Nothing -> pure Nothing
      Just found -> either (const Nothing) Just . decode <$> readBlock run.node found.block.place

-- | A job with another undo record.
withUndo :: BlockJob -> UndoPlace -> BlockJob
withUndo job place = BlockJob job.block (Just place) job.height job.firstTx job.previous job.merkleRoot

-- | The end of a run whose every file is scanned: checks that the scan
-- counted this many transactions, those of its blocks, and that the
-- bucket files hold the records that the kernel counted, writes the
-- totals and the undo records of the blocks of doubts, has every file
-- written to the drive, and gives the marker to write.
finish :: Run -> Int -> IO Marker
finish run transactions = do
  totals <- VS.unsafeFreeze run.totals
  let summed field = VS.foldl' (\total block -> total + field block) 0 totals
  [spendCounts, fundingCounts, historyCounts] <- mapM counts [(Spends, run.spends), (Fundings, run.fundings), (Histories, run.histories)]
  forM_ [("transactions", summed (.txCount), transactions), ("spend records", summed (.spendCount), VU.sum spendCounts), ("funding records", summed (.fundingCount), VU.sum fundingCounts), ("history records", summed (.historyCount), VU.sum historyCounts)] $ \(what, scanned, written) ->
    unless (scanned == written) . throwIO . FilesDiffer $
      printf "%d %s were scanned, and the files hold %d" scanned (what :: String) written
  bracket (openFd path WriteOnly defaultFileFlags {creat = Just 0o644, exclusive = True}) closeFd $ \descriptor -> do
    VS.unsafeWith totals (\bytes -> writeWhole path descriptor (castPtr bytes) (48 * VS.length totals))
    fileSynchronise descriptor
  -- The sums of the digests, for the step that reads the unspent outputs
  writeDurably (digestsFile run.folders) . encodeSums =<< readSums run.digests
  settled <- sortOn (.height) <$> readIORef run.settled
  unless (null settled) (writeDurably (settledFile run.folders) (encodeSettled settled))
  mapConcurrently_ syncBuckets [run.spends, run.fundings, run.histories]
  mapConcurrently_ syncFile [txsFile run.folders, txIdsFile run.folders]
  mapM_ syncFolder (run.folders.index : scanFolder run.folders : map (kindFolder run.folders) kinds)
  pure
    Marker
      { tipHeight,
        tipHash,
        places = chainPlaces run.chain,
        transactions,
        inputs = summed (.inputCount),
        outputs = summed (.outputCount),
        heightRanges = run.plan.heightRanges,
        spendCounts,
        fundingCounts,
        historyCounts,
        idBuckets = run.plan.idBuckets,
        released = []
      }
  where
    (tipHeight, tipHash) = chainEnd run.node.network run.chain
    path = totalsFile run.folders
    -- The records of each file of a kind, from the sizes of the files
    counts (kind, files) = do
      sizes <- bucketSizes files
      unless (VU.all ((== 0) . (`mod` recordSize kind)) sizes) . throwIO . FilesDiffer $
        "a file of " <> show kind <> " does not hold whole records"
      pure (VU.map (`div` recordSize kind) sizes)

-- | Memory of the C heap that is freed when the run ends, however it
-- ends: the files that the readers load pass from thread to thread, and
-- a run that fails stops its threads wherever they are.
newtype Arena = Arena (IORef (Set.Set (Ptr Word8)))

-- | Runs an action with an arena, and frees what it still holds.
withArena :: (Arena -> IO a) -> IO a
withArena = bracket (Arena <$> newIORef Set.empty) (\(Arena live) -> readIORef live >>= mapM_ free)

-- | This count of bytes of an arena.
allocate :: Arena -> Int -> IO (Ptr Word8)
allocate (Arena live) size = mask_ $ do
  memory <- mallocBytes (max 1 size)
  atomicModifyIORef' live (\held -> (Set.insert memory held, ()))
  pure memory

-- | Frees memory of an arena. Nothing may read it after the call.
release :: Arena -> Ptr Word8 -> IO ()
release (Arena live) memory = mask_ $ do
  held <- atomicModifyIORef' live (\held -> (Set.delete memory held, Set.member memory held))
  when held (free memory)

-- | Reads the first bytes of a file, this count at most, into memory of
-- an arena: the memory and the count of the bytes read. A file that
-- nothing is wanted from is not opened: a chain of one block has no undo
-- record, and its folder may have no undo file.
--
-- The file is read through its descriptor, with calls that leave the
-- other threads of the program free: a read through a
-- 'System.IO.Handle' holds one of the few threads of the runtime for as
-- long as the drive takes.
readStart :: Arena -> FilePath -> Int -> IO (Ptr Word8, Int)
readStart arena path wanted
  | wanted <= 0 = (,0) <$> allocate arena 0
  | otherwise =
      bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \descriptor -> do
        size <- min wanted . fromIntegral . fileSize <$> getFdStatus descriptor
        memory <- allocate arena size
        -- A read may give fewer bytes than it was asked for before the
        -- end of the file: only a read that gives none says that the
        -- file ends
        let fill got
              | got >= size = pure got
              | otherwise =
                  fdReadBuf descriptor (memory `plusPtr` got) (fromIntegral (size - got)) >>= \case
                    0 -> pure got
                    more -> fill (got + fromIntegral more)
        (memory,) <$> fill 0

-- | The file of the sums of the digests of the outputs, which the scan
-- leaves in its folder ("Haskoin.Store.Settled.Kernel.Digest").
digestsFile :: ScanFolders -> FilePath
digestsFile folders = scanFolder folders </> "digests"
