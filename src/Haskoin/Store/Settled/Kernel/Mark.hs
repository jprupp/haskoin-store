{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Kernel.Mark
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The mark kernel in C, @cbits\/haskoin_store_mark.c@: marks each
-- funding record of a bucket whose output is unspent, for step 4 of the
-- first build.
--
-- == The problem
--
-- Mainnet has 3.7 billion funding records, and each one needs the block
-- of its transaction among a million blocks, then one bit among 4
-- billion ("Haskoin.Store.Settled.Build.UnspentMark" has the rules). Once a
-- bucket is sorted by address key, its records are in the order of a
-- hash: each search and each bit would be at a place of memory that the
-- processor cannot guess.
--
-- == The design
--
-- 'markUnspent' is called on the records of a bucket as the bucket file
-- has them, before the sort. Step 2 wrote them a block file at a time,
-- so a record is of the block of the record before it, or of a block
-- near it, and its bit is near the last bit that was read. The kernel
-- keeps the block of the last record and tries the blocks after it
-- before it searches by halves. The answer is a mark in the record,
-- which the sort then moves with it: the C header says why.
--
-- Rejected: the test of the bit in the loop that writes the address
-- records, after the sort. That loop is Haskell, and it would wait for
-- the memory at each funding record, as the join of step 3 did before
-- it was a kernel.
--
-- 'kernelMarks' marks a string of records, for tests and small arrays,
-- and answers as 'Haskoin.Store.Settled.Build.UnspentMark.markFundings' does.
--
-- == The foreign call
--
-- The call is @safe@: a bucket of mainnet takes a tenth of a second,
-- and a task that marks must not hold the other threads at a
-- collection. So every pointer that the kernel gets is to memory that
-- the collector does not move: the C heap, and storable vectors.
module Haskoin.Store.Settled.Kernel.Mark
  ( markUnspent,
    kernelMarks,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.ForeignPtr (withForeignPtr)
import Foreign.Marshal.Alloc (alloca)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (peek)
import Haskoin.Store.Settled.Build.UnspentMark (ChainBlocks (..), MarkRefusal, Marks (..))
import Haskoin.Store.Settled.Files.Address.Build (fundingSize)
import System.IO.Unsafe (unsafePerformIO)

-- | Marks each of this count of funding records at the pointer whose
-- output has its bit set in the bits of the unspent outputs of the
-- chain, which are at the second pointer: one bit for each output of
-- the blocks, in the layout of "Haskoin.Store.Settled.Build.SpendersFiles".
-- The blocks must be well formed
-- ('Haskoin.Store.Settled.Build.UnspentMark.wellFormed'): this is not
-- checked here, and the kernel reads outside the bits for blocks that
-- are not.
--
-- Gives the count of the records that it marked, and the rank of the
-- record that it stopped at, with the reason, when it refused one. The
-- records before that one are marked.
markUnspent :: ChainBlocks -> Ptr Word8 -> Ptr Word8 -> Int -> IO (Int, Maybe (Int, MarkRefusal))
markUnspent blocks bits records count =
  VS.unsafeWith blocks.firstTxs $ \firstTxs -> VS.unsafeWith blocks.firstOutputs $ \firstOutputs ->
    alloca $ \done -> alloca $ \marked -> do
      status <- c_mark records (fromIntegral count) firstTxs firstOutputs (fromIntegral (VS.length blocks.firstTxs)) (fromIntegral blocks.txCount) bits done marked
      stoppedAt <- fromIntegral <$> peek done
      set <- fromIntegral <$> peek marked
      pure (set, refusal stoppedAt status)
  where
    -- The statuses of the C header from 2 are the refusals, in their
    -- order. A chain without a block has no transaction: its first
    -- record is refused. A status that is added to the header and not
    -- here reads as the last refusal, so that it is still one.
    refusal :: Int -> CInt -> Maybe (Int, MarkRefusal)
    refusal stoppedAt status
      | status == 0 = Nothing
      | status == 1 = if count > 0 then Just (0, minBound) else Nothing
      | status - 2 <= fromIntegral (fromEnum (maxBound :: MarkRefusal)) = Just (stoppedAt, toEnum (fromIntegral status - 2))
      | otherwise = Just (stoppedAt, maxBound)

-- | The funding records of a string with their marks, for well-formed
-- blocks and the bits of the unspent outputs of their chain: what
-- 'Haskoin.Store.Settled.Build.UnspentMark.markFundings' answers, by the
-- kernel. For tests and small arrays. Bytes after the last whole record
-- are left as they are.
kernelMarks :: ChainBlocks -> ByteString -> ByteString -> Marks
kernelMarks blocks bits fundings = unsafePerformIO $
  unsafeUseAsCStringLen fundings $ \(source, size) -> unsafeUseAsCStringLen bits $ \(bitsAt, _) -> do
    -- Pinned memory, as the call is safe
    copy <- BI.mallocByteString size
    (marked, stop) <- withForeignPtr copy $ \records -> do
      copyBytes records (castPtr source) size
      markUnspent blocks (castPtr bitsAt) records (size `div` fundingSize)
    pure Marks {records = BI.BS copy size, marked, stop}

-- | @haskoin_store_mark_unspent@: answers a status of the C header,
-- and writes the count of the records that it read and of those that
-- it marked.
foreign import ccall safe "haskoin_store_mark_unspent"
  c_mark :: Ptr Word8 -> CSize -> Ptr Word32 -> Ptr Word64 -> CSize -> Word64 -> Ptr Word8 -> Ptr CSize -> Ptr CSize -> IO CInt
