-- |
-- Module      : Haskoin.Store.Settled.Build.SpendersPlan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The work of step 3 of the first build, range by range, and the memory
-- that each range takes.
--
-- == The problem
--
-- Step 2 chose the ranges of heights before it had read a block, from
-- an estimate of the counts ("Haskoin.Store.Settled.Build.ScanPlan"), and for
-- the memory that the build had then. Step 3 can run with another
-- budget, and the true counts differ from the estimate. So step 3 does
-- not plan again. It takes the ranges as they are, with
-- their true counts, and decides only how many of them it works on at
-- once.
--
-- == The design
--
-- A t'RangeWork' is one range with its counts: the heights from the
-- marker of step 2, the transactions and the outputs from the totals of
-- the blocks, and the spend records from the marker. 'rangeMemory' is
-- what its task holds, to the byte, since every large array of the task
-- has a size that these counts give.
--
-- The tasks share the memory of the step less what the step holds once
-- ('heldOnce'): this is 'sharedMemory'. A task waits until its memory
-- is free, and as many tasks run as the processors and that memory
-- allow. A range that needs more than the whole of the shared memory
-- runs alone: the step is then above its budget by the difference, and
-- slower, and its result is the same.
--
-- Everything here is pure. "Haskoin.Store.Settled.Build.Spenders" runs the
-- tasks.
module Haskoin.Store.Settled.Build.SpendersPlan
  ( -- * The ranges
    RangeWork (..),
    rangeWorks,
    blocksOfRange,

    -- * Memory
    pieceRecords,
    packedBytes,
    rowsRead,
    rangeMemory,
    heldOnce,
    sharedMemory,
    taskShare,
  )
where

import Control.Monad (unless)
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.Database.Records (txRecordSize)
import Haskoin.Store.Settled.Build.Packed (packBufferBytes)
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..))
import Haskoin.Store.Settled.Build.SpendJoin (RangeBlocks (..))
import Haskoin.Store.Settled.Build.SpendersFiles (unspentBytes)
import Haskoin.Store.Settled.Files.Spenders (spenderSize)
import Haskoin.Store.Settled.Kernel.Spend (slotCount, slotSize, spendSize)

-- | A range of heights of step 2, with what step 3 does for it.
data RangeWork = RangeWork
  { -- | the rank of the range, which finds its spend records
    range :: !Int,
    -- | the height of its first block
    firstHeight :: !BlockHeight,
    -- | the count of its blocks
    blocks :: !Int,
    -- | the number of its first transaction in the chain
    firstTx :: !Int,
    -- | the count of its transactions
    txs :: !Int,
    -- | the number of its first output in the chain
    firstOutput :: !Int,
    -- | the count of its outputs: the records of its part of the file
    -- of spenders
    outputs :: !Int,
    -- | the count of the spend records of its file
    spends :: !Int
  }
  deriving (Eq, Show)

-- | The ranges of a chain, in their order, from the first height of
-- each range and the count of the spend records of each, as the marker
-- of step 2 has them, and from the number of the first transaction and
-- of the first output of each block, with the count of the whole chain
-- after the last one
-- ('Haskoin.Store.Settled.Build.CountedChain.runningCounts').
--
-- A range that starts after the last block has no block: step 2 takes
-- any plan, also one with more ranges than the chain needs, and leaves
-- an empty file for such a range.
--
-- Refused, with the reason: ranges that do not start at height 0 or do
-- not rise, and counts that are not one for each range. Such a marker
-- is not one that step 2 writes.
rangeWorks :: VU.Vector BlockHeight -> VU.Vector Int -> VU.Vector Int -> VU.Vector Int -> Either String [RangeWork]
rangeWorks starts spendCounts firstTxs firstOutputs = do
  unless (VU.length firstTxs == VU.length firstOutputs && chainBlocks >= 1) $
    Left "the totals of the blocks are not those of a chain"
  unless (VU.length spendCounts == count) $
    Left "the marker of the scan does not count the spend records of each range of heights"
  unless (count >= 1 && VU.head starts == 0) $
    Left "the first range of heights of the scan does not start with the first block"
  unless (VU.and (VU.zipWith (<) starts (VU.drop 1 starts))) $
    Left "the ranges of heights of the scan do not follow each other"
  pure (zipWith work [0 ..] (VU.toList spendCounts))
  where
    count = VU.length starts
    chainBlocks = VU.length firstTxs - 1
    -- The first height of a range, which is the count of the blocks for
    -- a range that starts after the last block, and for the one after
    -- the last range
    startOf range = if range < count then min chainBlocks (fromIntegral (starts VU.! range)) else chainBlocks
    work range spends =
      RangeWork
        { range,
          firstHeight = fromIntegral from,
          blocks = to - from,
          firstTx = firstTxs VU.! from,
          txs = firstTxs VU.! to - firstTxs VU.! from,
          firstOutput = firstOutputs VU.! from,
          outputs = firstOutputs VU.! to - firstOutputs VU.! from,
          spends
        }
      where
        from = startOf range
        to = startOf (range + 1)

-- | Where the blocks of a range start among its transactions and its
-- outputs, from the same numbers of the chain as 'rangeWorks': what the
-- join takes.
blocksOfRange :: VU.Vector Int -> VU.Vector Int -> RangeWork -> RangeBlocks
blocksOfRange firstTxs firstOutputs work =
  RangeBlocks
    { firstHeight = work.firstHeight,
      txStarts = starts firstTxs work.firstTx,
      outputStarts = starts firstOutputs work.firstOutput
    }
  where
    from = fromIntegral work.firstHeight
    starts numbers first = VS.generate (work.blocks + 1) (\block -> fromIntegral (numbers VU.! (from + block) - first))

-- | The spend records that a task reads from its file at once: 131,072,
-- which are 3.1 MB. The file of a range is hundreds of MB and is never
-- in memory whole: the join takes the records in the order of the file,
-- so a piece is all that it needs. A piece of this size is a read that
-- the drive serves in one go, and stays in the cache of the processor
-- while it is joined.
pieceRecords :: Int
pieceRecords = 131072

-- | The most bytes of the files of spend records that a task holds at
-- once: they are packed, and a piece of them is smaller
-- ("Haskoin.Store.Settled.Build.Packed").
packedBytes :: Int
packedBytes = 4 * packBufferBytes

-- | The rows of the table of transactions that a task reads at once while
-- it fills its index.
rowsRead :: Int
rowsRead = packBufferBytes `div` txRecordSize

-- | The memory, in bytes, that the task of a range holds at its peak.
--
-- The index of the transactions stays for the whole task: 16 bytes for
-- each slot. While it is filled, the task also holds the starts of the
-- ids and the places of the transactions, 16 bytes for each, and the rows
-- that it takes them from, some at a time. After
-- that, it holds its part of the file of spenders, 8 bytes for each
-- output, one piece of spend records, and the packed bytes that they are
-- read from. The arrays of the blocks are
-- 16 bytes for each block.
rangeMemory :: RangeWork -> Int
rangeMemory work =
  slotSize * slotCount work.txs
    + max (16 * work.txs + txRecordSize * min rowsRead work.txs) (spenderSize * work.outputs + spendSize * pieceRecords + packedBytes)
    + 16 * (work.blocks + 1)

-- | The memory, in bytes, that step 3 holds once, whatever its tasks:
-- one bit for each output of the chain, and 16 bytes for each block,
-- the numbers of its first transaction and of its first output.
heldOnce ::
  -- | the outputs of the chain
  Int ->
  -- | the blocks of the chain
  Int ->
  Int
heldOnce outputs chainBlocks = unspentBytes outputs + 16 * (chainBlocks + 1)

-- | The memory, in bytes, that the tasks of step 3 share: what the
-- machine gives the build, less what the step holds once. At least 1,
-- so that one task at a time runs on any budget.
sharedMemory :: Machine -> Int -> Int -> Int
sharedMemory machine outputs chainBlocks = max 1 (machine.memory - heldOnce outputs chainBlocks)

-- | What the task of a range takes of the shared memory while it runs:
-- its memory, or the whole of the shared memory when it needs more, so
-- that it runs alone.
taskShare ::
  -- | the shared memory
  Int ->
  RangeWork ->
  Int
taskShare shared work = max 1 (min shared (rangeMemory work))
