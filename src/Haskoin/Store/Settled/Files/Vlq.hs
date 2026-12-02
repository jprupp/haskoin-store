-- |
-- Module      : Haskoin.Store.Settled.Files.Vlq
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A number in as few bytes as it needs: the variable-length quantity of
-- the address file.
--
-- == The problem
--
-- The address file holds 6 billion transaction numbers and a few counts
-- and amounts for each of 1.57 billion addresses. Most of these numbers
-- are small: the count of the transactions of an address is 2 for most
-- addresses, and two transactions of one address are often a few days
-- apart. In 4 or 8 bytes each, they would make the file three times as
-- large.
--
-- == The format
--
-- A number is cut in groups of 7 bits, and each group is one byte, the
-- most significant group first. Every byte but the last has its high bit
-- set. So 127 is @7f@, 128 is @8100@ and 300 is @822c@. A number takes one
-- byte below 128, two below 16,384, three below 2,097,152, and ten at
-- most.
--
-- This is the variable-length quantity of the MIDI files. The most
-- significant group comes first so that every number of the sorted files
-- has one byte order, as their numbers of fixed width have. Bitcoin Core
-- has a format of its own for its undo files, which saves one value in
-- 128 by never writing a group of zeros first: it is not used here,
-- because it is harder to check by hand and the gain is under 1%.
--
-- A number has one form only: 'getVlq' refuses a first group of zeros,
-- which a shorter form writes without, and a number above 64 bits.
module Haskoin.Store.Settled.Files.Vlq
  ( putVlq,
    pokeVlq,
    vlqSize,
    getVlq,
  )
where

import Data.Bits (countLeadingZeros, shiftL, shiftR, (.&.), (.|.))
import Data.ByteString.Builder (Builder, word8)
import Data.Serialize.Get (Get, getWord8)
import Data.Word (Word64, Word8)
import Foreign.Ptr (Ptr, plusPtr)
import Foreign.Storable (poke)

-- | The bytes of a number.
putVlq :: Word64 -> Builder
putVlq n = go (vlqSize n - 1)
  where
    -- The group at this rank from the last one, and the groups after it
    go :: Int -> Builder
    go 0 = word8 (group 0)
    go rank = word8 (0x80 .|. group rank) <> go (rank - 1)
    group rank = fromIntegral ((n `shiftR` (7 * rank)) .&. 0x7f)

-- | Writes the bytes of a number at a place of memory, which has room
-- for them, and gives the place after them: the bytes of 'putVlq'.
--
-- The first build writes 9 billion of these numbers into the memory of
-- its buckets. A 'Builder' is a function for each byte, and a string of
-- bytes for each number is an allocation: here a number is its bytes,
-- written where they stay.
pokeVlq :: Ptr Word8 -> Word64 -> IO (Ptr Word8)
pokeVlq at n
  | n < 0x80 = poke at (fromIntegral n) >> pure (at `plusPtr` 1)
  | otherwise = go (vlqSize n - 1) at
  where
    -- The group at this rank from the last one, and the groups after it
    go :: Int -> Ptr Word8 -> IO (Ptr Word8)
    go 0 place = poke place (group 0) >> pure (place `plusPtr` 1)
    go rank place = poke place (0x80 .|. group rank) >> go (rank - 1) (place `plusPtr` 1)
    group :: Int -> Word8
    group rank = fromIntegral ((n `shiftR` (7 * rank)) .&. 0x7f)

-- | How many bytes 'putVlq' writes for a number: 1 to 10. A group for
-- each 7 bits up to the highest bit that is set, and one group for 0.
vlqSize :: Word64 -> Int
vlqSize n = (70 - countLeadingZeros (n .|. 1)) `div` 7
{-# INLINE vlqSize #-}

-- | Reads a number. Fails on a number that is not in its one form, and
-- on a number above 64 bits.
getVlq :: Get Word64
getVlq =
  getWord8 >>= \first ->
    if first == 0x80
      then fail "a number of variable length starts with a group of zeros"
      else more (bits first) first
  where
    -- The number so far, and the byte that was read last
    more :: Word64 -> Word8 -> Get Word64
    more n byte
      | byte < 0x80 = pure n
      | n > maxBound `shiftR` 7 = fail "a number of variable length is above 64 bits"
      | otherwise = getWord8 >>= \next -> more (n `shiftL` 7 .|. bits next) next
    bits byte = fromIntegral (byte .&. 0x7f)
