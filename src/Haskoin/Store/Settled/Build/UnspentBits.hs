{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.UnspentBits
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The bits of the unspent outputs of a range of heights, from its part
-- of the file of spenders: step 3 of the first build sets them for step
-- 4. "Haskoin.Store.Settled.Build.SpendersFiles" has the layout of the bits.
--
-- == The problem
--
-- The bits of the whole chain are one array, 0.5 GB for mainnet, and
-- the tasks of step 3 fill it at the same time, each for the outputs of
-- its range. The outputs of a range follow each other, but a range
-- starts and ends at any output: its first and its last outputs can
-- have their bits in a byte that also holds bits of the range before or
-- after. Two tasks that changed such a byte at once could lose the
-- bits of one of them.
--
-- == The design
--
-- The bytes whose 8 outputs are all of one range belong to the task of
-- that range alone ('wholeBytes'). 'packUnspent' writes them, with no
-- lock. The other outputs of a range are fewer than 8 at each end.
-- 'markUnspent' sets their bits one by one in bytes that it reads
-- first, and the caller lets one task at a time do that. The bits start
-- as zeros, so a bit that no task sets says "spent".
--
-- Rejected: a change of the shared bytes by an instruction of the
-- processor that no other thread can cut in two. It needs no lock, but
-- C has such an instruction for a byte only with a library on some
-- processors, and the lock is taken once for each range.
--
-- The loop is in Haskell: on the whole of mainnet it took under 2% of
-- the time of the tasks of step 3.
module Haskoin.Store.Settled.Build.UnspentBits
  ( wholeBytes,
    packUnspent,
    markUnspent,
  )
where

import Data.Bits (popCount, setBit)
import Data.Word (Word8)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peekElemOff, pokeElemOff)
import Haskoin.Store.Settled.Files.Spenders (Spender (..), noSpender)

-- | The bytes of the bits of the chain that hold the bits of these
-- outputs and of no other: for the outputs from a number to before
-- another, the first such byte and the one after the last. No byte when
-- the second is not above the first.
--
-- The outputs of a range that are not in these bytes are fewer than 8
-- at each end, and share their byte with the range before or after.
wholeBytes :: Int -> Int -> (Int, Int)
wholeBytes from to = ((from + 7) `div` 8, to `div` 8)

-- | Writes the bits of the outputs of a range that have a byte of their
-- own ('wholeBytes'), from the part of the range that is complete: a
-- bit is set for an output with no spender. The arguments are the part,
-- with a t'Spender' for each output of the range, the number of the first
-- output of the range in the chain, the count of its outputs, and the
-- bits of the whole chain. Gives the count of the bits that it set.
--
-- No other range has a bit in these bytes, so the tasks of several
-- ranges call this at once.
packUnspent :: Ptr Spender -> Int -> Int -> Ptr Word8 -> IO Int
packUnspent part firstOutput outputs bits = go from 0
  where
    (from, to) = wholeBytes firstOutput (firstOutput + outputs)
    go :: Int -> Int -> IO Int
    go !byte !set
      | byte >= to = pure set
      | otherwise = do
          value <- pack (8 * byte - firstOutput) 0 0
          pokeElemOff bits byte value
          go (byte + 1) (set + popCount value)
    -- The byte of the 8 outputs from this rank of the range
    pack :: Int -> Int -> Word8 -> IO Word8
    pack !rank !bit !value
      | bit >= 8 = pure value
      | otherwise = do
          spender <- peekElemOff part (rank + bit)
          pack rank (bit + 1) (if spender.tx == noSpender then setBit value bit else value)

-- | Sets the bits of the outputs of a range that share their byte with
-- another range: those that 'packUnspent' leaves, with the same
-- arguments. Gives the count of the bits that it set.
--
-- It changes bytes that the task of another range changes too: only one
-- thread at a time may call it.
markUnspent :: Ptr Spender -> Int -> Int -> Ptr Word8 -> IO Int
markUnspent part firstOutput outputs bits = sum <$> mapM mark shared
  where
    end = firstOutput + outputs
    (from, to) = wholeBytes firstOutput end
    shared
      | from >= to = [firstOutput .. end - 1]
      | otherwise = [firstOutput .. 8 * from - 1] <> [8 * to .. end - 1]
    mark output = do
      spender <- peekElemOff part (output - firstOutput)
      if spender.tx /= noSpender
        then pure 0
        else do
          byte <- peekElemOff bits (output `div` 8)
          pokeElemOff bits (output `div` 8) (setBit byte (output `mod` 8))
          pure (1 :: Int)
