-- |
-- Module      : Haskoin.Store.Settled.Build.ScanPlan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The plan of step 2 of the first build, the scan that writes its
-- records to files: how many files are scanned and read at once, how
-- many files the spend records go to, and how large the buffers are.
--
-- == The problem
--
-- The bootstrap runs on any Linux machine, from 4 cores and 8 GB of
-- memory, so nothing here is a constant of one machine. Step 2 must fit
-- in the memory that it is given. And it decides how large the inputs of
-- step 3 are, which loads what one range of heights needs. A range that
-- does not fit in the memory of its task cannot be made smaller once its
-- file is written. So the count of the ranges comes from the memory too,
-- before the first block is read.
--
-- == What is known, and what is estimated
--
-- The map of the chain gives exact numbers, which a t'ChainSize'
-- holds: the blocks, the transactions, the bytes of the blocks, and the
-- bytes of each file. The counts of the inputs and of the outputs are
-- known only after the scan. 'estimateRecords' takes them from the bytes
-- of the blocks, with the ratios of the whole of mainnet.
--
-- An estimate that is too high costs nothing but more ranges. An
-- estimate that is too low makes each range larger than planned, so the
-- plan gives a task of step 3 a range of half its share of the memory
-- (@margin@). The other half is for what the task builds from its range,
-- and for an estimate that is wrong: with the true counts at twice the
-- estimate, the range alone still fits. Past that, step 3 is slower and
-- not wrong: the marker of step 2 gives it the true size of every range,
-- and it runs fewer tasks at once.
--
-- == The memory of step 2
--
-- A file that is scanned holds its block file, its undo file, the arrays
-- of the scanner, one buffer for each range, and the memory that its
-- records are packed in ('packBufferBytes'). A file that is read
-- ahead holds its two files. 'planScan' gives each processor a scan,
-- then as many files read ahead as scans, then the largest buffers that
-- fit, up to @largestBuffer@. With less memory it gives up the reads
-- ahead first, then scans, and it never plans buffers below
-- @smallestBuffer@. 'planMemory' is what a plan holds: on the smallest
-- memory, with one scan, it can be above the budget.
--
-- == Reading ahead
--
-- A scan that waits for the read of its next file leaves its processor
-- idle. So the reads are apart from the scans. Readers load files into
-- memory ahead, and each scan takes a file that is ready. The count of
-- the files in memory is the bound: 'filesInMemory'. When it is the
-- count of the scans, a file is read only when a scan has ended, which
-- is the plan of a machine with little memory.
--
-- Everything here is pure. "Haskoin.Store.Settled.Build.Scan" runs the plan.
module Haskoin.Store.Settled.Build.ScanPlan
  ( -- * The machine and the chain
    Machine (..),
    ChainSize (..),
    chainSize,

    -- * The records, estimated
    Estimate (..),
    estimateRecords,

    -- * The plan
    Plan (..),
    planScan,
    reservedFiles,
    planMemory,

    -- * The ranges of heights
    heightRanges,
    rangeTable,
  )
where

import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.ChainMap (LinkedBlock (..))
import Haskoin.Store.Settled.Build.Packed (packBufferBytes)
import Haskoin.Store.Settled.Scan.Plan (FileBlocks, fileBlocks, recordsEnd, recordsPeak, undoEnd)

-- | What the first build may take from the machine.
data Machine = Machine
  { -- | the processors that it may use, such as
    -- 'Control.Concurrent.getNumCapabilities' gives
    processors :: !Int,
    -- | The memory, in bytes, that the build may hold, besides what the
    -- program holds when the build starts: the map of the chain is not
    -- counted here. The memory in which the system keeps the pages of the
    -- files is not counted either: leave it some.
    memory :: !Int,
    -- | The files that the build may hold open at once: the limit of the
    -- process, less what the program has open for other work.
    openFiles :: !Int
  }
  deriving (Eq, Show)

-- | What the map of a chain says of its size. All of it is exact.
data ChainSize = ChainSize
  { -- | the blocks of the chain
    blocks :: !Int,
    -- | the transactions of the chain
    transactions :: !Int,
    -- | the bytes of the blocks of the chain
    blockBytes :: !Int,
    -- | The most bytes that one block file and its undo file take
    -- together, as far as they are read.
    largestFile :: !Int,
    -- | The most memory, in bytes, that the scan of one file holds: its
    -- two files and the arrays of the scanner
    -- ('Haskoin.Store.Settled.Scan.Plan.recordsPeak').
    largestScan :: !Int
  }
  deriving (Eq, Show)

-- | The size of a chain from the count of its transactions and from its
-- blocks by file: 'Haskoin.Store.Settled.Scan.Plan.firstTxNumbers' and
-- 'Haskoin.Store.Settled.Scan.Plan.filesOfChain' of its map.
chainSize :: VU.Vector Int -> [FileBlocks] -> ChainSize
chainSize firstTxs files =
  ChainSize
    { blocks = max 0 (VU.length firstTxs - 1),
      transactions = if VU.null firstTxs then 0 else VU.last firstTxs,
      blockBytes = sum [b.place.size | file <- files, b <- fileBlocks file],
      largestFile = maximum (0 : [recordsEnd file + undoEnd file | file <- files]),
      largestScan = maximum (0 : map recordsPeak files)
    }

-- | The counts that only the scan gives, as the plan estimates them.
data Estimate = Estimate
  { -- | the outputs of the chain
    outputs :: !Int,
    -- | the spend records: the inputs that spend an output
    spends :: !Int
  }
  deriving (Eq, Show)

-- | The counts of the records of a chain from the bytes of its blocks:
-- 4,600 inputs and 5,200 outputs for each million bytes.
--
-- See the head of the module for what a wrong estimate costs.
estimateRecords :: ChainSize -> Estimate
estimateRecords size = Estimate {outputs, spends}
  where
    spends = perMillion 4600
    outputs = perMillion 5200
    perMillion count = size.blockBytes `div` 1000000 * count + size.blockBytes `mod` 1000000 * count `div` 1000000

-- | The plan of step 2.
data Plan = Plan
  { -- | the files that are scanned at once
    scanners :: !Int,
    -- | the files that are read at once
    readers :: !Int,
    -- | The files that are held in memory at once: those that are read,
    -- those that wait for a scan, and those that are scanned. At least
    -- 'scanners'.
    filesInMemory :: !Int,
    -- | The ranges of heights of the spend records: the first height of
    -- each, rising, from 0. Each range has a file, which step 2 holds
    -- open. Step 3 loads what one range needs.
    heightRanges :: !(VU.Vector BlockHeight),
    -- | bytes of the buffer of each range, for each scan
    bufferBytes :: !Int
  }
  deriving (Eq, Show)

-- | How much of the memory of a task of step 3 its range may take, by the
-- estimate: one part in this many.
margin :: Int
margin = 2

-- | The fewest ranges that a plan has for each processor. Step 3 runs
-- one task for each processor, and each task takes the next range: with
-- few ranges for each, the last tasks run alone at the end.
tasksApart :: Int
tasksApart = 8

-- | The smallest buffer of a range that a plan has, in bytes. Below it,
-- a write to the file of a range is a few blocks of the file system, and the
-- calls of the system cost more than the copies.
smallestBuffer :: Int
smallestBuffer = 16 * 1024

-- | The largest buffer of a range that a plan has, in bytes. Above it,
-- memory buys nothing: the writes are already as large as the system
-- sends them to the drive.
largestBuffer :: Int
largestBuffer = 256 * 1024

-- | The plan of step 2 for a machine and a chain, with the numbers of
-- 'Haskoin.Store.Settled.Scan.Plan.firstTxNumbers' for the ranges of heights.
--
-- The ranges come first, from what a task of step 3 may hold: the memory,
-- less what the step holds once (a bit for each output, and 256 bytes for
-- each block), shared by as many tasks as processors. One part in
-- @margin@ of that share is what a range of heights needs: 16 bytes for
-- each transaction (its place and the start of its id), 8 for each output
-- (its spender and its input) and 24 for each spend record.
--
-- The count is also at least @tasksApart@ times the processors, so that
-- the tasks of step 3, one for each processor, end at about the same
-- time. The files of the ranges are open all at once in step 2, so their
-- count is then cut down to what the process may open, less 4 files for
-- each processor and 64 for the rest of the program. The files that are
-- scanned and read at once and the buffers then come from the memory: see
-- the head of the module.
planScan :: Machine -> ChainSize -> VU.Vector Int -> Plan
planScan machine size firstTxs =
  Plan
    { scanners,
      readers = if filesInMemory > scanners then filesInMemory - scanners else scanners,
      filesInMemory,
      heightRanges = ranges,
      bufferBytes = max smallestBuffer (min largestBuffer (spare `div` (scanners * files)))
    }
  where
    processors = max 1 machine.processors
    estimate = estimateRecords size
    -- What one task of step 3 may hold
    share = max 1 ((machine.memory - estimate.outputs `div` 8 - 256 * size.blocks) `div` processors)
    rangeBytes = 16 * size.transactions + 8 * estimate.outputs + 24 * estimate.spends
    wanted = max (tasksApart * processors) (ceilDiv (margin * rangeBytes) share)
    -- Cut down to the files that may be open
    allowed = max 1 (machine.openFiles - reservedFiles processors)
    ranges = heightRanges (min allowed wanted) firstTxs
    -- A chain of no block has no range
    files = max 1 (VU.length ranges)
    -- The memory of so many scans with so many files in memory, with the
    -- smallest buffers
    needs scans held =
      fixedMemory size + scans * (scanMemory size + files * smallestBuffer) + (held - scans) * size.largestFile
    (scanners, filesInMemory) =
      case [ (scans, held)
           | scans <- [processors, processors - 1 .. 1],
             held <- [2 * scans, 2 * scans - 1 .. scans],
             needs scans held <= machine.memory
           ] of
        fitting : _ -> fitting
        [] -> (1, 1)
    spare = machine.memory - needs scanners filesInMemory + scanners * files * smallestBuffer

-- | The open files that the program keeps for its other work, with this
-- many processors: those of the database, the logs and the sockets. The
-- plan leaves them out of what a step may open, and a store that follows
-- its node checks that they fit beside the node's files
-- ('Haskoin.Store.Settled.Build.Machine.filesShort').
reservedFiles :: Int -> Int
reservedFiles processors = 4 * processors + 64

-- | The memory, in bytes, that step 2 holds with a plan: for each scan
-- its two files, the arrays of the scanner, its buffers and the memory
-- that it packs in, for each other file in memory its two files, and what is held once: 60 bytes
-- for each block, and 256 MiB for the collector of the runtime.
planMemory :: Plan -> ChainSize -> Int
planMemory plan size =
  fixedMemory size
    + plan.scanners * (scanMemory size + VU.length plan.heightRanges * plan.bufferBytes)
    + (plan.filesInMemory - plan.scanners) * size.largestFile

-- | What one scan holds beside its buffers, in bytes: its largest file with
-- the arrays, and the memory that it packs records in.
scanMemory :: ChainSize -> Int
scanMemory size = size.largestScan + packBufferBytes

-- | What step 2 holds once, in bytes: for each block, 56 bytes of totals
-- and the 4 bytes of the table of the ranges of heights, and
-- 'collectorMemory'.
fixedMemory :: ChainSize -> Int
fixedMemory size = 60 * size.blocks + collectorMemory

-- | What the collector of the runtime holds during step 2 beside the
-- map, in bytes: 256 MiB. The large arrays of the step are memory of the
-- C heap, which the collector does not manage, and the rest is small
-- values that wait for a collection.
collectorMemory :: Int
collectorMemory = 256 * 1024 * 1024

-- | A division rounded up, of numbers that are not negative.
ceilDiv :: Int -> Int -> Int
ceilDiv a b = (a + b - 1) `div` b

-- | At most this count of ranges of heights that hold about the same
-- count of transactions: the first height of each, from 0. The numbers
-- are those of 'Haskoin.Store.Settled.Scan.Plan.firstTxNumbers'.
--
-- Range N starts at the first block whose first transaction has a number
-- at or above N times the count of all the transactions, divided by the
-- count of ranges. A block is in one range, whole, so a block with many
-- transactions can take the place of several ranges: the ranges are then
-- fewer than asked. A chain of no block has no range.
heightRanges :: Int -> VU.Vector Int -> VU.Vector BlockHeight
heightRanges wanted firstTxs
  | blocks <= 0 = VU.empty
  | otherwise = VU.map fromIntegral (VU.uniq (VU.filter (< blocks) (VU.generate count start)))
  where
    blocks = VU.length firstTxs - 1
    total = VU.last firstTxs
    count = max 1 wanted
    start range = firstAtOrAbove (range * total `div` count) 0 blocks
    -- The first height from low to before high whose number is at or
    -- above the one asked, or high: the numbers rise
    firstAtOrAbove number low high
      | low >= high = low
      | firstTxs VU.! middle >= number = firstAtOrAbove number low middle
      | otherwise = firstAtOrAbove number (middle + 1) high
      where
        middle = (low + high) `div` 2

-- | The range of each height of a chain of this count of blocks, for
-- ranges that start at these heights: the table that routes a spend
-- record by the height of the output that it spends
-- ('Haskoin.Store.Settled.Kernel.Route.route').
rangeTable :: Int -> VU.Vector BlockHeight -> VS.Vector Word32
rangeTable blocks starts = VS.fromListN (max 0 blocks) (go 0 0)
  where
    count = VU.length starts
    -- The heights from one on, which is in this range or in a later one
    go :: Int -> Int -> [Word32]
    go height range
      | height >= blocks = []
      | range + 1 < count && fromIntegral (starts VU.! (range + 1)) <= height = go height (range + 1)
      | otherwise = fromIntegral range : go (height + 1) range
