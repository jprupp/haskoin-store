{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Scan.Plan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The plan of the scan of a whole chain: which blocks of the main chain
-- each block file holds, how many bytes of each file to read, and what
-- the scan of one file holds in memory at its peak.
--
-- == The problem
--
-- The scan reads every block file of the main chain once, whole, so that
-- the kernel scans all the blocks of a file in one call. Each file is
-- independent of the others, so several files are scanned at once:
-- "Haskoin.Store.Settled.Build.ScanPlan" counts how many from the
-- processors and from 'recordsPeak'.
--
-- == The scan with records
--
-- The scan of step 2 of the first build also reads the undo file of each
-- block file, and gives each transaction its number in the chain. A
-- transaction number is a count over the whole chain, and a file holds
-- blocks of any height, so the numbers come from the map before any file
-- is scanned: 'firstTxNumbers' has the number of the first transaction of
-- each block, and 'fileJobs' gives each block of a file its number, its
-- undo record and what the kernel checks them against. 'undoEnd',
-- 'recordCapacity' and 'recordsPeak' give its bytes and its memory.
--
-- Everything here is pure. "Haskoin.Store.Settled.Build.Scan" runs the plan.
module Haskoin.Store.Settled.Scan.Plan
  ( -- * The blocks of each file
    FileBlocks (..),
    filesOfChain,
    fileBlocks,
    recordsEnd,
    blockPlace,

    -- * Memory and workers

    -- * The scan with records
    firstTxNumbers,
    fileJobs,
    blockJob,
    undoEnd,
    recordCapacity,
    recordsPeak,

    -- * The end of a chain
    chainEnd,
  )
where

import Data.Maybe (mapMaybe)
import Data.Vector.Unboxed qualified as VU
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight, headerHash)
import Haskoin.Network.Data (Network (..))
import Haskoin.Store.Settled.Kernel.Scan (BlockPlace (..))
import Haskoin.Store.Settled.Kernel.ScanRecords (BlockJob (..), Capacity, UndoPlace (..), capacityBytes, roomFor)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.ChainMap
  ( ChainBlock (..),
    ChainMap,
    LinkedBlock (..),
    chainBlock,
    chainBlocks,
    chainByFile,
    chainTip,
  )
import Haskoin.Store.BlockFiles (checksumSize)

-- | The blocks of the main chain that one block file holds.
--
-- It holds the map of the chain and one height for each block, and no
-- value for a block: the plan of a mainnet chain has a million blocks.
-- 'fileBlocks' gives the blocks.
data FileBlocks = FileBlocks
  { -- | the number in the name of the file: 12 for @blk00012.dat@
    file :: !Int,
    -- | the map that the blocks are taken from
    chain :: !ChainMap,
    -- | The heights of the blocks, in the order of the file, which is not
    -- the order of the chain.
    heights :: !(VU.Vector BlockHeight)
  }

-- | The blocks of a main chain, by block file, in the order of the file
-- numbers. A file that holds no block of the chain is not listed.
filesOfChain :: ChainMap -> [FileBlocks]
filesOfChain chain = [FileBlocks file chain heights | (file, heights) <- chainByFile chain]

-- | The blocks of the chain in a file, in the order of the file. The list
-- is built when it is read: read it once, and do not keep it.
fileBlocks :: FileBlocks -> [LinkedBlock]
fileBlocks = map (.block) . fileChainBlocks

-- | The blocks of the chain in a file, each with the place of its undo
-- record, in the order of the file. Read the list once, as 'fileBlocks'.
fileChainBlocks :: FileBlocks -> [ChainBlock]
fileChainBlocks blocks = mapMaybe (chainBlock blocks.chain) (VU.toList blocks.heights)

-- | Where the last block of the chain in a file ends: the bytes of the
-- file to read for its scan. Stale blocks and the space that the node
-- reserved after them are not read.
recordsEnd :: FileBlocks -> Int
recordsEnd blocks = maximum (0 : [b.place.offset + b.place.size | b <- fileBlocks blocks])

-- | The place of a block in its file, as the kernel takes it.
blockPlace :: LinkedBlock -> BlockPlace
blockPlace b = BlockPlace b.place.offset b.place.size b.txCount

-- | The number of the first transaction of each block of a main chain,
-- by height: the count of the transactions of the blocks below it. One
-- more number follows the one of the best block: the count of the
-- transactions of the whole chain.
--
-- The number of a transaction is the number of the first transaction of
-- its block, plus its index in the block. Compute this once for a chain
-- and keep it: it is one array of a million numbers, and it reads every
-- block of the map.
firstTxNumbers :: ChainMap -> VU.Vector Int
firstTxNumbers chain = VU.scanl' (+) 0 (VU.fromList [b.block.txCount | b <- chainBlocks chain])

-- | The blocks of the chain in a file as the scan with records takes
-- them, in the order of the file, with the numbers of 'firstTxNumbers'
-- for the same chain. The places are those of the whole files: the scan
-- reads each file from its first byte.
fileJobs :: VU.Vector Int -> FileBlocks -> [BlockJob]
fileJobs firstTxs = map (blockJob firstTxs) . fileChainBlocks

-- | A block of a chain as the scan with records takes it: its place and
-- the place of its undo data in their files, its number of transaction
-- from 'firstTxNumbers' for the same chain, and the hash of the block
-- before and the merkle root of its header, which the kernel checks the
-- undo record and the ids against.
blockJob :: VU.Vector Int -> ChainBlock -> BlockJob
blockJob firstTxs b =
  BlockJob
    { block = blockPlace b.block,
      undo = undoData <$> b.undo,
      height = b.block.height,
      firstTx = firstTxs VU.! fromIntegral b.block.height,
      previous = b.block.header.prev,
      merkleRoot = b.block.header.merkle
    }
  where
    undoData place = UndoPlace place.offset place.size

-- | Where the last undo record of the blocks of the chain in a file ends,
-- its checksum included: the bytes of the undo file to read for the scan
-- with records.
undoEnd :: FileBlocks -> Int
undoEnd blocks =
  maximum (0 : [place.offset + place.size + checksumSize | b <- fileChainBlocks blocks, Just place <- [b.undo]])

-- | The room of the arrays of the scan with records of a file: for each
-- array, the most records that the largest block of the file can have,
-- and at least those of a block of 4,000,000 bytes.
--
-- The kernel scans a block when the arrays have the room left for the
-- most records that a block of its size can have, so the room of the
-- largest block is what a scan needs. More room lets one call scan more
-- blocks. The room of a block of 4,000,000 bytes is 27 MB of arrays
-- ('capacityBytes'), and holds about ten blocks of mainnet as they are
-- today: enough for a call to do much work, and little beside the 150 MB
-- of the two files.
recordCapacity :: FileBlocks -> Capacity
recordCapacity blocks = roomFor (maximum (4000000 : [b.place.size | b <- fileBlocks blocks]))

-- | The most memory, in bytes, that the scan with records of a file
-- holds at once:
--
-- * the bytes of the block file up to 'recordsEnd', and those of the undo
--   file up to 'undoEnd', each in one buffer;
-- * the arrays of the records, of 'recordCapacity';
-- * 1,024 bytes for each block: 200 bytes of arrays for the kernel, the
--   job and the result of the block, and the values that the binding
--   builds for the block in Haskell, which this rounds up.
--
-- The first two are exact, and the third is an estimate.
recordsPeak :: FileBlocks -> Int
recordsPeak blocks =
  recordsEnd blocks
    + undoEnd blocks
    + capacityBytes (recordCapacity blocks)
    + 1024 * VU.length blocks.heights

-- | The height and the hash of the last block of a chain. A map of
-- haskoin-core always holds the first block of its network, so a chain
-- with no block does not exist: for one, the answer is that first block.
chainEnd :: Network -> ChainMap -> (BlockHeight, BlockHash)
chainEnd network chain = case chainTip chain of
  Just tip -> (tip.block.height, tip.block.hash)
  Nothing -> (0, headerHash network.genesisHeader)
