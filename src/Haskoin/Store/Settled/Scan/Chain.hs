{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Scan.Chain
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The scan of every block of the main chain, one block file at a time,
-- several files at once: the input and output of the scan.
--
-- == One file
--
-- 'scanFile' reads the part of a block file that holds the blocks of the
-- chain into one buffer of the C heap, takes the mask off in place, scans
-- every block of the chain in the file in one call of the kernel, checks
-- each against the map of the chain, and reduces the result to
-- t'Totals'. The buffer and the records of the kernel are freed as soon
-- as the totals are evaluated, and the totals keep nothing of them.
--
-- The buffer is memory of the C heap, and not of the garbage collector,
-- for two reasons. The kernel is called with @safe@ calls, during which
-- the collector runs and moves what is not pinned. And a block file is up
-- to 134 MB: memory of the collector that was alive during a collection
-- is freed only by a major collection, which a program that holds the map
-- of the chain runs seldom, so the buffers of many files can add up.
--
-- == Several files at once
--
-- 'scanChain' runs a count of workers, which the caller chooses: see
-- 'Haskoin.Store.Settled.Scan.Plan.workerCount' for a count from the machine.
-- Each worker takes the next file of the list, so that a slow file does
-- not hold the others. The totals of the files combine in any order, and
-- give the same result whatever the count of workers.
--
-- == The scan with records
--
-- 'scanFileRecords' and 'scanChainRecords' are the same for the scan of
-- step 2 of the first build: a file is read with its undo file, and the
-- kernel fills arrays of records, one t'Batch' after the other. The
-- caller gives the action that takes each batch out of the arrays. This
-- module does not write the records anywhere: the step that puts them in
-- files is the caller.
--
-- == What is not here
--
-- The plan, the check of a block and the totals are pure, in
-- "Haskoin.Store.Settled.Scan.Plan" and "Haskoin.Store.Settled.Scan.Totals". Nothing
-- here prints: a caller that shows progress gets each file as it is done.
-- An 'IOError', such as a file that cannot be opened, stops the scan. A
-- block that fails does not: it is in 'failed' of the t'Totals'.
module Haskoin.Store.Settled.Scan.Chain
  ( FileScan (..),
    Cost (..),
    scanFile,
    scanChain,

    -- * The scan with records
    scanFileRecords,
    scanChainRecords,

    -- * Any work on each file
    scanFiles,
  )
where

import Control.Concurrent.Async (replicateConcurrently)
import Control.Concurrent.MVar (newMVar, withMVar)
import Control.DeepSeq (force)
import Control.Exception (bracket, evaluate)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.Vector.Unboxed qualified as VU
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Ptr (castPtr)
import GHC.Clock (getMonotonicTime)
import Haskoin.Store.Settled.Kernel.Scan (unmaskInPlace, withBlockScans)
import Haskoin.Store.Settled.Kernel.ScanRecords (Batch (..), addressKinds, withRecordScans)
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder (..), Kind (..), fileName)
import Haskoin.Store.Settled.Scan.Plan
import Haskoin.Store.Settled.Scan.Totals
import System.FilePath ((</>))
import System.IO (BufferMode (NoBuffering), IOMode (ReadMode), hFileSize, hGetBuf, hSetBuffering, withBinaryFile)

-- | The scan of one or more block files: what they hold, and what the
-- scan cost. The totals are t'Totals' for the scan of the ids, and
-- t'RecordTotals' for the scan with records.
data FileScan totals = FileScan
  { totals :: !totals,
    cost :: !Cost
  }
  deriving (Show)

-- | The scans of two sets of files.
instance (Semigroup totals) => Semigroup (FileScan totals) where
  a <> b = FileScan (a.totals <> b.totals) (a.cost <> b.cost)

-- | The scan of no file.
instance (Monoid totals) => Monoid (FileScan totals) where
  mempty = FileScan mempty mempty

-- | What the scan of files cost. The times are in seconds, summed over
-- the files: with several workers, their sum is above the time that the
-- scan took.
data Cost = Cost
  { -- | the bytes read from the block files
    bytesRead :: !Int,
    -- | The bytes read from the undo files: none for the scan of the ids.
    undoBytesRead :: !Int,
    -- | the time of the reads from the disk
    reading :: !Double,
    -- | the time of the unmasking
    unmasking :: !Double,
    -- | the time of the scans by the kernel, with the check of each block
    -- and the totals, and with the action that takes the records
    scanning :: !Double
  }
  deriving (Show)

-- | The costs of two sets of files.
instance Semigroup Cost where
  a <> b = Cost (a.bytesRead + b.bytesRead) (a.undoBytesRead + b.undoBytesRead) (a.reading + b.reading) (a.unmasking + b.unmasking) (a.scanning + b.scanning)

-- | The cost of no file.
instance Monoid Cost where
  mempty = Cost 0 0 0 0 0

-- | Scans the blocks of the chain in one block file. See the head of the
-- module.
--
-- A file that is now shorter than the places of its blocks is read up to
-- its end, and the blocks that pass that end are refused by the kernel:
-- 'Haskoin.Store.Settled.Kernel.Scan.OutsideBuffer'.
scanFile :: BlocksFolder -> FileBlocks -> IO (FileScan Totals)
scanFile folder blocks =
  withFileStart folder BlockFile blocks.file (recordsEnd blocks) $ \bytes got reading unmasking -> do
    (totals, scanning) <-
      timed . withBlockScans bytes (map blockPlace (fileBlocks blocks)) $
        evaluate . force . fileTotals (fileBlocks blocks)
    pure (FileScan totals (Cost got 0 reading unmasking scanning))

-- | Scans the blocks of the chain in one block file with their undo
-- records, which are in the undo file with the same number: the scan of
-- step 2 of the first build.
--
-- The numbers of the transactions are those of
-- 'Haskoin.Store.Settled.Scan.Plan.firstTxNumbers' for the chain of the file.
-- The action is given each t'Batch' of records as soon as the kernel has
-- filled it, and must take what it wants out of the arrays before it
-- ends: the next batch is written over them.
--
-- The two files are read whole, up to the last block and the last undo
-- record of the chain, as 'scanFile' reads a block file. A block or an
-- undo record that passes the end of what was read is refused by the
-- kernel.
scanFileRecords :: BlocksFolder -> VU.Vector Int -> FileBlocks -> (Batch -> IO ()) -> IO (FileScan RecordTotals)
scanFileRecords folder firstTxs blocks sink =
  withFileStart folder BlockFile blocks.file (recordsEnd blocks) $ \blockBytes got reading unmasking ->
    withFileStart folder UndoFile blocks.file (undoEnd blocks) $ \undoBytes undoGot undoReading undoUnmasking -> do
      (totals, scanning) <- timed $ do
        results <-
          withRecordScans (addressKinds folder.network) (recordCapacity blocks) blockBytes undoBytes (fileJobs firstTxs blocks) $ \batch ->
            batch.blocks <$ sink batch
        evaluate (force (fileRecordTotals (fileBlocks blocks) (concat results)))
      pure (FileScan totals (Cost got undoGot (reading + undoReading) (unmasking + undoUnmasking) scanning))

-- | Reads the first bytes of a file of the node, this count at most, into
-- one buffer of the C heap, takes the mask off in place, and runs an
-- action on the bytes: with the count of the bytes read, the time of the
-- read and the time of the unmasking, in seconds. The bytes are freed
-- when the action ends, which must keep nothing of them.
--
-- A file that nothing is wanted from is not opened: a chain of one block
-- has no undo record, and its folder may have no undo file.
withFileStart :: BlocksFolder -> Kind -> Int -> Int -> (ByteString -> Int -> Double -> Double -> IO a) -> IO a
withFileStart folder kind number wanted action
  | wanted <= 0 = action BS.empty 0 0 0
  | otherwise =
      withBinaryFile (folder.path </> fileName kind number) ReadMode $ \handle -> do
        -- One read of the whole part: a buffer of the handle would only
        -- be one more copy
        hSetBuffering handle NoBuffering
        size <- min wanted . fromIntegral <$> hFileSize handle
        bracket (mallocBytes size) free $ \buffer -> do
          (got, reading) <- timed (hGetBuf handle buffer size)
          ((), unmasking) <- timed (unmaskInPlace folder.key 0 buffer got)
          -- No copy: the bytes stay in the buffer, which outlives the
          -- action
          bytes <- unsafePackCStringLen (castPtr buffer, got)
          action bytes got reading unmasking

-- | Scans the blocks of the chain in each of these files, with this count
-- of workers, and gives the scan of all of them.
--
-- The action is called once for each file, as soon as it is done, with
-- its number and its scan: for a caller that shows progress. The calls
-- come from several threads, one at a time.
scanChain :: Int -> BlocksFolder -> [FileBlocks] -> (Int -> FileScan Totals -> IO ()) -> IO (FileScan Totals)
scanChain workers folder = scanFiles workers (scanFile folder)

-- | Scans the blocks of the chain in each of these files with their undo
-- records, with this count of workers: 'scanFileRecords' for each file,
-- as 'scanChain' is 'scanFile' for each.
--
-- The first action takes the records: it is given the number of the file
-- and each t'Batch' of it. Its calls come from the workers, several at
-- once, one batch at a time for each file. The second action is the one
-- of 'scanChain', for the progress.
scanChainRecords ::
  Int ->
  BlocksFolder ->
  -- | 'Haskoin.Store.Settled.Scan.Plan.firstTxNumbers' for the chain of the
  -- files
  VU.Vector Int ->
  [FileBlocks] ->
  (Int -> Batch -> IO ()) ->
  (Int -> FileScan RecordTotals -> IO ()) ->
  IO (FileScan RecordTotals)
scanChainRecords workers folder firstTxs files sink =
  scanFiles workers (\blocks -> scanFileRecords folder firstTxs blocks (sink blocks.file)) files

-- | Scans each of these files with a scan of one file, with this count of
-- workers, and gives the scans of all of them as one. Each worker takes
-- the next file of the list. The action is called once for each file, as
-- soon as it is done, by one worker at a time.
--
-- 'scanChain' and 'scanChainRecords' are this with their scan of a file.
-- It is here for a tool that does other work on each file with the same
-- workers.
scanFiles :: (Monoid scan) => Int -> (FileBlocks -> IO scan) -> [FileBlocks] -> (Int -> scan -> IO ()) -> IO scan
scanFiles workers scanOne files report = do
  waiting <- newIORef files
  reporting <- newMVar ()
  let next = atomicModifyIORef' waiting (\case [] -> ([], Nothing); file : rest -> (rest, Just file))
      worker done =
        next >>= \case
          Nothing -> pure done
          Just blocks -> do
            scan <- scanOne blocks
            withMVar reporting (const (report blocks.file scan))
            worker $! done <> scan
  mconcat <$> replicateConcurrently (max 1 workers) (worker mempty)

-- | The result of an action and the time it took, in seconds.
timed :: IO a -> IO (a, Double)
timed action = do
  start <- getMonotonicTime
  result <- action
  end <- getMonotonicTime
  pure (result, end - start)
