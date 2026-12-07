{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.BlocksFile
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The table of blocks of a first build: the records of @blocks.dat@
-- ("Haskoin.Store.Settled.Files.Blocks") from the map of the chain and the
-- totals of step 2.
--
-- == The problem
--
-- A record of the table of blocks holds what two sources know. The map
-- of the chain has the header of each block, its place and the place of
-- its undo data, and step 2 counted its transactions, its inputs and
-- its outputs, and summed its fees and its amounts
-- ('Haskoin.Store.Settled.Scan.BuildRecord.BlockResult'). Three fields are
-- sums over the chain up to the block: the number of its first
-- transaction, the number of its first output, and the work of its
-- chain.
--
-- == When it is written
--
-- Step 3 writes the file, while its tasks run. It cannot be written
-- earlier: the counts of the outputs are known when step 2 is complete.
-- And step 3 is the first step that needs it: the number of an output
-- is the number of the first output of its block, plus its position in
-- the block. Step 2 could write it at its end, from the same two
-- sources. It does not, so that the file belongs to one step whole: a
-- run of step 3 that starts again writes it again, from the map of the
-- moment, with the places that the blocks have now.
--
-- == The undo record of a block of a doubt
--
-- The map gives a block of a doubt
-- ('Haskoin.Store.NodeFiles.ChainMap.Doubt') an undo record that can be
-- the one of its rival. Step 2 found the right one when it scanned the
-- block, and left it in a file, as a
-- t'Haskoin.Store.Settled.Build.ScanFiles.SettledUndo': the table takes the
-- undo record of such a block from there, and never from the map.
--
-- The running sums alone, without the map, are 'runningCounts': step 3
-- works with these arrays, and holds no record of the table.
--
-- Everything here is pure. "Haskoin.Store.Settled.Build.Spenders" writes the
-- file.
module Haskoin.Store.Settled.Build.BlocksFile
  ( blockEntries,
    runningCounts,
  )
where

import Control.Monad (unless, when)
import Data.IntMap.Strict qualified as IntMap
import Data.List (zipWith4)
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.BlockNode (headerWork)
import Haskoin.Store.Settled.Build.ScanFiles (SettledUndo (..))
import Haskoin.Store.Settled.Files.Blocks (BlockEntry, blockEntry)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), ChainMap, LinkedBlock (..), chainBlocks, chainLength)
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..))

-- | The sums of a count over the blocks below each height: the count of
-- the transactions gives the number of the first transaction of each
-- block, and the count of the outputs the number of its first output.
-- One more number follows the one of the last block: the sum over the
-- whole chain.
runningCounts :: (BlockResult -> Int) -> VS.Vector BlockResult -> VU.Vector Int
runningCounts count totals = VU.scanl' (+) 0 (VU.generate (VS.length totals) (count . (totals VS.!)))

-- | The record of each block of a chain, by height, from its map, from
-- the undo records that step 2 chose for the blocks of doubts, and from
-- the totals of step 2 for the same chain, by height.
--
-- The weight of a block is three times its size without the witness
-- data, plus its size (BIP 141). The work of a chain is the sum of the
-- work of its headers.
--
-- Refused, with the reason: totals with more transactions than the 4
-- bytes of a transaction number count, which is checked first, totals
-- that are not those of this chain (a count of blocks that differs, or a
-- block whose count of transactions is not the one that the map read in
-- the block file), and a settled undo record of a block that the chain
-- does not have. The count of the transactions itself must fit in 4
-- bytes: 4,294,967,296 transactions are refused.
-- The list is built as it is read: a caller that writes each record as
-- it comes holds one at a time.
blockEntries :: ChainMap -> [SettledUndo] -> VS.Vector BlockResult -> Either String [BlockEntry]
blockEntries chain settled totals = do
  when (VU.last firstTxs >= 2 ^ (32 :: Int)) . Left $
    "the chain has " <> show (VU.last firstTxs) <> " transactions, more than a transaction number of 4 bytes counts"
  unless (VS.length totals == chainLength chain) . Left $
    "the scan has the totals of "
      <> show (VS.length totals)
      <> " blocks, and the chain has "
      <> show (chainLength chain)
  case
    [ b.block.height
      | (b, result) <- zip (chainBlocks chain) (VS.toList totals),
        b.block.txCount /= result.txCount
    ] of
    height : _ -> Left ("the scan did not count the transactions that the block file gives block " <> show height)
    [] -> pure ()
  case [record.height | record <- settled, fromIntegral record.height >= chainLength chain] of
    height : _ ->
      Left ("the scan chose an undo record for block " <> show height <> ", and the chain has no such block")
    [] -> pure ()
  pure (zipWith4 entry (chainBlocks chain) (VS.toList totals) [0 ..] works)
  where
    firstTxs = runningCounts (.txCount) totals
    firstOutputs = runningCounts (.outputCount) totals
    works = drop 1 (scanl (+) 0 [headerWork b.block.header | b <- chainBlocks chain])
    chosen = IntMap.fromList [(fromIntegral record.height, record) | record <- settled]
    -- The undo record of a block: the one of the scan for a block of a
    -- doubt, in the undo file with the number of its block file
    undoOf b height = case IntMap.lookup height chosen of
      Just record -> Just (Place b.block.place.file record.offset record.size)
      Nothing -> b.undo
    entry b result height work =
      blockEntry
        b.block.header
        b.block.place
        (undoOf b height)
        (fromIntegral (firstTxs VU.! height))
        (fromIntegral (firstOutputs VU.! height))
        work
        result
