-- |
-- Module      : Haskoin.Store.Settled.Build.Numbers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Numbers at any byte of memory outside the heap of the collector, in the
-- two orders of bytes that the files of a bootstrap have. One load or store
-- of the processor each: the steps do this for every output of a chain.
module Haskoin.Store.Settled.Build.Numbers
  ( -- * Most significant byte first
    peekBE32,
    peekBE64,
    pokeBE32,
    pokeBE64,

    -- * Least significant byte first
    peekLE32,
    pokeLE32,

    -- * From one order to the other
    turnNumbers,
  )
where

import Control.Monad (when)
import Data.Bits (rotate)
import Data.Word (Word32, Word64, Word8, byteSwap32, byteSwap64)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import GHC.ByteOrder (ByteOrder (..), targetByteOrder)

-- | The number at an offset in bytes from a pointer.
peekBE32 :: Ptr Word8 -> Int -> IO Word32
peekBE32 from offset = big32 <$> peekByteOff from offset
{-# INLINE peekBE32 #-}

peekBE64 :: Ptr Word8 -> Int -> IO Word64
peekBE64 from offset = big64 <$> peekByteOff from offset
{-# INLINE peekBE64 #-}

pokeBE32 :: Ptr Word8 -> Int -> Word32 -> IO ()
pokeBE32 to offset = pokeByteOff to offset . big32
{-# INLINE pokeBE32 #-}

pokeBE64 :: Ptr Word8 -> Int -> Word64 -> IO ()
pokeBE64 to offset = pokeByteOff to offset . big64
{-# INLINE pokeBE64 #-}

peekLE32 :: Ptr Word8 -> Int -> IO Word32
peekLE32 from offset = little32 <$> peekByteOff from offset
{-# INLINE peekLE32 #-}

pokeLE32 :: Ptr Word8 -> Int -> Word32 -> IO ()
pokeLE32 to offset = pokeByteOff to offset . little32
{-# INLINE pokeLE32 #-}

-- | Turns around the 4 bytes of each number in this many bytes of memory,
-- a multiple of 8.
turnNumbers :: Ptr Word8 -> Int -> IO ()
turnNumbers numbers size = go 0
  where
    go !at = when (at < size) $ do
      two <- peekByteOff numbers at :: IO Word64
      pokeByteOff numbers at (byteSwap64 two `rotate` 32)
      go (at + 8)

-- | A number of the machine as the bytes in one order, and back.
big32, little32 :: Word32 -> Word32
big32 = case targetByteOrder of
  BigEndian -> id
  LittleEndian -> byteSwap32
little32 = case targetByteOrder of
  BigEndian -> byteSwap32
  LittleEndian -> id
{-# INLINE big32 #-}
{-# INLINE little32 #-}

big64 :: Word64 -> Word64
big64 = case targetByteOrder of
  BigEndian -> id
  LittleEndian -> byteSwap64
{-# INLINE big64 #-}
