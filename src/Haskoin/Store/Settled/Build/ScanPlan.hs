-- |
-- Module      : Haskoin.Store.Settled.Build.ScanPlan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The plan of step 2 of the first build, the scan that writes its
-- records to files: how many files are scanned at once, how
-- many ranges of heights the spend records go to, how many buckets the
-- address records go to, and how large the buffers are.
--
-- == The problem
--
-- The bootstrap runs on any Linux machine, from 4 cores and 8 GB of
-- memory, so nothing here is a constant of one machine. Step 2 must fit
-- in the memory that it is given. And it decides how large the inputs of
-- step 3 are, which loads what one range of heights needs. A range that
-- does not fit in the memory of its task cannot be made smaller once its
-- records are written. So the count of the ranges comes from the memory too,
-- before the first block is read. The same goes for the buckets of the
-- address records, which a task of the addresses sorts one at a time.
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
-- and it runs fewer tasks at once. So do the addresses with a bucket that is
-- larger than planned, such as that of an address with a share of all the
-- records.
--
-- == The memory of step 2
--
-- A scan holds a block file, its undo file, the arrays of the scanner,
-- one buffer for each range and for each bucket, and the memory that its
-- records are packed in ('packBufferBytes'), and it keeps them from one file to the next.
-- 'planScan' plans @scansApart@ scans for each processor, or as many as
-- fit, then the largest buffers that fit, up to @largestBuffer@. It never
-- plans buffers below @smallestBuffer@. 'planMemory' is what a plan holds:
-- on the smallest memory, with one scan, it can be above the budget.
--
-- == The drive and the processors
--
-- Each scan reads its own files. A scan that waits for the drive leaves its
-- processor idle, so there are more scans than processors: while some
-- wait, the others work. Nothing sets how many read at once: that comes
-- from how fast the drive is.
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
    addressRecordMemory,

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
import Haskoin.Store.Settled.Scan.Plan (FileBlocks, fileBlocks, recordsPeak)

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
    -- | The most memory, in bytes, that a scan holds: a block file, an
    -- undo file and the arrays of the scanner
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
      largestScan = recordsPeak files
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
  { -- | the files that are read and scanned at once
    scanners :: !Int,
    -- | The ranges of heights of the spend records: the first height of
    -- each, rising, from 0. Step 3 loads what one range needs.
    heightRanges :: !(VU.Vector BlockHeight),
    -- | the buckets of the address records
    addressBuckets :: !Int,
    -- | bytes of the buffer of each range and of each bucket, for each scan
    bufferBytes :: !Int
  }
  deriving (Eq, Show)

-- | How much of the memory of a task its range of heights or its bucket of
-- addresses may take, by the estimate: one part in this many.
margin :: Int
margin = 2

-- | The memory, in bytes, that a task of the addresses holds at most for
-- each address record of its bucket ("Haskoin.Store.Bootstrap.Rows"): the
-- record, of 28 bytes, and what it gives the run. That is a row of its own
-- and a balance of its own at most. Each has a key of 16 bytes and the size
-- of its value in 1; an entry of a row is of 11 bytes, and the five numbers
-- of the balance of 10, 1, 5, 5 and 10.
addressRecordMemory :: Int
addressRecordMemory = 28 + (17 + 11) + (17 + 31)

-- | The fewest ranges, and buckets, that a plan has for each processor. The
-- join and the address step run one task for each processor, and each task
-- takes the next range or bucket: with
-- few ranges for each, the last tasks run alone at the end.
tasksApart :: Int
tasksApart = 8

-- | The scans that a plan has for each processor, when they fit in the
-- memory: see the head of the module.
scansApart :: Int
scansApart = 2

-- | The smallest buffer of a range that a plan has, in bytes. Below it,
-- a write of the records of a range is a few blocks of the file system, and
-- the calls of the system cost more than the copies.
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
-- time, and otherwise at most what the memory has the smallest buffers of
-- one scan for.
--
-- The buckets of the addresses are counted the same way, from what a task
-- needs for its records ('addressRecordMemory'): one for each input and for
-- each output, at most. They take half of the smallest buffers of one scan
-- at most, and each is an open file, so they are no more than the files that
-- the process may open.
--
-- The scans at once and the buffers then come from the memory: see
-- the head of the module.
planScan :: Machine -> ChainSize -> VU.Vector Int -> Plan
planScan machine size firstTxs =
  Plan
    { scanners,
      heightRanges = ranges,
      addressBuckets,
      bufferBytes = max smallestBuffer (min largestBuffer (spare `div` (scanners * buffers)))
    }
  where
    processors = max 1 machine.processors
    estimate = estimateRecords size
    -- What one task of step 3 may hold
    share = max 1 ((machine.memory - estimate.outputs `div` 8 - 256 * size.blocks) `div` processors)
    rangeBytes = 16 * size.transactions + 8 * estimate.outputs + 24 * estimate.spends
    wanted = max (tasksApart * processors) (min (buffered - addressBuckets) (ceilDiv (margin * rangeBytes) share))
    addressBytes = addressRecordMemory * (estimate.outputs + estimate.spends)
    addressBuckets =
      max 1 . min (machine.openFiles - scanFiles processors) $
        max (tasksApart * processors) (min (buffered `div` 2) (ceilDiv (margin * addressBytes) share))
    -- The smallest buffers that fit beside one scan
    buffered = (machine.memory - fixedMemory size - scanMemory size) `div` smallestBuffer
    ranges = heightRanges wanted firstTxs
    buffers = VU.length ranges + addressBuckets
    -- The memory of so many scans, with the smallest buffers
    needs scans = fixedMemory size + scans * (scanMemory size + buffers * smallestBuffer)
    scanners =
      case filter ((<= machine.memory) . needs) [most, most - 1 .. 1] of
        fitting : _ -> fitting
        [] -> 1
    most = scansApart * processors
    spare = machine.memory - needs scanners + scanners * buffers * smallestBuffer

-- | The open files that the program keeps for its other work, with this
-- many processors: those of the database, the logs and the sockets. The
-- steps leave them out of what they open, and a store that follows
-- its node checks that they fit beside the node's files
-- ('Haskoin.Store.Settled.Build.Machine.filesShort').
reservedFiles :: Int -> Int
reservedFiles processors = 4 * processors + 64

-- | The files that step 2 may hold open beside those of the buckets of the
-- addresses, and those that the program keeps ('reservedFiles'): 8 for each
-- scan, which are its two files of the node, its spends, its kept outputs,
-- their scripts, the two flat files, and one that is read again.
scanFiles :: Int -> Int
scanFiles processors = 8 * scansApart * processors + reservedFiles processors

-- | The memory, in bytes, that step 2 holds with a plan: for each scan
-- its two files, the arrays of the scanner, its buffers and the memory
-- that it packs in, and what is held once: 60 bytes for each block, and
-- 256 MiB for the collector of the runtime.
planMemory :: Plan -> ChainSize -> Int
planMemory plan size =
  fixedMemory size
    + plan.scanners * (scanMemory size + (VU.length plan.heightRanges + plan.addressBuckets) * plan.bufferBytes)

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
