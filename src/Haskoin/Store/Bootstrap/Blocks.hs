-- |
-- Module      : Haskoin.Store.Bootstrap.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The rows of the blocks that a bootstrap writes: the array @blocks@ of the
-- folder ("Haskoin.Store.Database.Schema"), with the encoder that the import
-- of a block uses. The scan writes the rows of the transactions
-- ("Haskoin.Store.Settled.Build.Scan").
module Haskoin.Store.Bootstrap.Blocks
  ( blockRows,
  )
where

import Control.Exception (throwIO)
import Control.Monad (unless)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe qualified as B
import Data.Functor.Identity (runIdentity)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word64)
import Foreign.Ptr (castPtr)
import Haskoin (BlockHeader (..), BlockHeight, KnownNetwork, Network, blockSubsidy, fasterBlocksHeight)
import Haskoin.Store.BlockNode (headerWork)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Database.Records (BlockRecord (..), blockRecordSize, encodeBlockRecord)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..))
import Haskoin.Store.Settled.Build.Drive (createFlat, withFd, writeAt)
import Haskoin.Store.Settled.Build.Tasks (inThreads)
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..))
import System.Posix.IO (OpenMode (WriteOnly))

-- | Writes the array of the blocks of a chain, by height, as
-- 'Haskoin.Store.Database.Step.blockStep' appends them. The genesis block has
-- its places in the node's files, as a step of it has. Takes the number of
-- the first output and of the first transaction of each height, each with the
-- count of the chain at its end, and what the scan counted in each block.
-- This count of threads write it, each a piece of the heights at a time.
-- Throws t'FileError' when the scan did not count the blocks of the chain.
blockRows ::
  (KnownNetwork n) =>
  Int ->
  Network n ->
  FilePath ->
  V.Vector ChainBlock ->
  VS.Vector Word64 ->
  VS.Vector Word64 ->
  VS.Vector BlockResult ->
  IO ()
blockRows threads net path chain firstOutputs firstTxs totals = do
  unless (VS.length totals == V.length chain) $
    throwIO (FileError path ("the scan counted " <> show (VS.length totals) <> " blocks of " <> show (V.length chain)))
  createFlat path (blockRecordSize * V.length chain)
  inThreads threads [0, atOnce .. V.length chain - 1] (const (pure ())) (withFd path WriteOnly) $ \descriptor from ->
    B.unsafeUseAsCStringLen
      (B.concat (map (encodeBlockRecord . row) [from .. min (V.length chain) (from + atOnce) - 1]))
      $ \(bytes, size) -> writeAt path descriptor (blockRecordSize * from) (castPtr bytes) size
  where
    -- The heights that a thread writes at once: about 1 MB of records
    atOnce = 4096
    works = V.postscanl' (\w b -> w + headerWork b.block.header) 0 chain
    subsidyAt = chainSubsidy net chain
    row h =
      let b = chain V.! h
          total = totals VS.! h
          size = fromIntegral b.block.place.size
       in BlockRecord
            { header = b.block.header,
              hash = b.block.hash,
              work = works V.! h,
              size,
              -- 0 on a network without witnesses, as the import writes it
              weight = if net.segWit then 3 * fromIntegral total.baseSize + size else 0,
              count = fromIntegral b.block.txCount,
              first = firstTxs VS.! h,
              firstOutput = firstOutputs VS.! h,
              outputCount = fromIntegral (firstOutputs VS.! (h + 1) - firstOutputs VS.! h),
              outputs = total.amount - total.coinbaseAmount,
              fee = total.fees,
              subsidy = subsidyAt (fromIntegral h),
              block = b.block.place,
              undo = b.undo
            }

-- | The subsidy of the block of each height of a chain, with the height at
-- which Bitcoin Cash switched to one-minute blocks from the times of its
-- headers.
chainSubsidy :: (KnownNetwork n) => Network n -> V.Vector ChainBlock -> BlockHeight -> Word64
chainSubsidy net chain = blockSubsidy net switched
  where
    switched
      | V.null chain = Nothing
      | otherwise =
          runIdentity $
            fasterBlocksHeight
              net
              (\h -> pure (chain V.! fromIntegral h).block.header.timestamp)
              (fromIntegral (V.length chain - 1))
