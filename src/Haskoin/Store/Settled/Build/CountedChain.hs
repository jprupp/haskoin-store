-- |
-- Module      : Haskoin.Store.Settled.Build.CountedChain
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The chain of a first build with what the scan of its blocks counted: what
-- the steps after the scan need to know of each block, in memory.
--
-- The map of the chain has the header of each block and its place in the
-- node's files, and the scan counted its transactions and its outputs
-- ('Haskoin.Store.Settled.Scan.BuildRecord.BlockResult'). The number of the
-- first transaction and of the first output of a block are sums over the
-- blocks below it, so they are known when the scan is complete.
--
-- The map gives a block of a doubt ('Haskoin.Store.NodeFiles.ChainMap.Doubt')
-- an undo record that can be the one of its rival. The scan found the right
-- one, and left it in a file, as a
-- t'Haskoin.Store.Settled.Build.ScanFiles.SettledUndo': the undo record of
-- such a block comes from there, and never from the map.
module Haskoin.Store.Settled.Build.CountedChain
  ( CountedChain (..),
    countedChain,
    runningCounts,
  )
where

import Control.Monad (unless, when)
import Data.IntMap.Strict qualified as IntMap
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), ChainMap, LinkedBlock (..), chainBlocks, chainLength)
import Haskoin.Store.Settled.Build.ScanFiles (SettledUndo (..))
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..))

-- | The blocks of a chain, by height, with what the scan counted.
data CountedChain = CountedChain
  { -- | each block, with the undo record that the scan settled for a block
    -- of a doubt
    blocks :: !(V.Vector ChainBlock),
    -- | the totals of each block
    totals :: !(VS.Vector BlockResult),
    -- | the number of the first transaction of each block, then the count of
    -- the chain
    firstTxs :: !(VU.Vector Int),
    -- | the same for the outputs
    firstOutputs :: !(VU.Vector Int)
  }
  deriving (Eq, Show)

-- | The sums of a count over the blocks below each height: the count of
-- the transactions gives the number of the first transaction of each
-- block, and the count of the outputs the number of its first output.
-- One more number follows the one of the last block: the sum over the
-- whole chain.
runningCounts :: (BlockResult -> Int) -> VS.Vector BlockResult -> VU.Vector Int
runningCounts count totals = VU.scanl' (+) 0 (VU.generate (VS.length totals) (count . (totals VS.!)))

-- | The chain of a map, with the undo records that the scan chose for the
-- blocks of doubts and its totals of the same chain, by height.
--
-- Refused, with the reason: totals with more transactions than the 4
-- bytes of a transaction number count, which is checked first, totals
-- that are not those of this chain (a count of blocks that differs, or a
-- block whose count of transactions is not the one that the map read in
-- the block file), and a settled undo record of a block that the chain
-- does not have. The count of the transactions itself must fit in 4
-- bytes: 4,294,967,296 transactions are refused.
countedChain :: ChainMap -> [SettledUndo] -> VS.Vector BlockResult -> Either String CountedChain
countedChain chain settled totals = do
  when (VU.last firstTxs >= 2 ^ (32 :: Int)) . Left $
    "the chain has " <> show (VU.last firstTxs) <> " transactions, more than a transaction number of 4 bytes counts"
  unless (VS.length totals == chainLength chain) . Left $
    "the scan has the totals of "
      <> show (VS.length totals)
      <> " blocks, and the chain has "
      <> show (chainLength chain)
  case V.findIndex (\(b, counted) -> b.block.txCount /= counted) (V.zip mapped (V.convert txCounts)) of
    Just height -> Left ("the scan did not count the transactions that the block file gives block " <> show height)
    Nothing -> pure ()
  case [record.height | record <- settled, fromIntegral record.height >= chainLength chain] of
    height : _ ->
      Left ("the scan chose an undo record for block " <> show height <> ", and the chain has no such block")
    [] -> pure ()
  pure
    CountedChain
      { blocks = V.imap settle mapped,
        totals,
        firstTxs,
        firstOutputs = runningCounts (.outputCount) totals
      }
  where
    mapped = V.fromListN (chainLength chain) (chainBlocks chain)
    firstTxs = runningCounts (.txCount) totals
    txCounts = VU.zipWith (-) (VU.drop 1 firstTxs) firstTxs
    chosen = IntMap.fromList [(fromIntegral record.height, record) | record <- settled]
    -- The undo record that the scan chose is in the undo file with the
    -- number of the block file of its block
    settle height b = case IntMap.lookup height chosen of
      Just record -> b {undo = Just (Place b.block.place.file record.offset record.size)} :: ChainBlock
      Nothing -> b
