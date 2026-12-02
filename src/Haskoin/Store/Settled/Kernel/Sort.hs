{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Kernel.Sort
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The sort kernel in C, @cbits\/haskoin_store_sort.c@: sorts an array of
-- fixed-size records in place, by a key that is a range of bytes of each
-- record.
--
-- == The problem
--
-- Steps 4 and 5 of the first build sort buckets of records in memory:
-- about 1.5 billion records of 12 bytes by the first 8 bytes of a
-- transaction id and a transaction number, and about 7.5 billion records
-- by an address key of 12 bytes and a transaction number. A bucket holds
-- from tens to hundreds of MB. A sort of Haskell values would allocate a
-- value for each record, and @qsort@ of the C library is 5 to 9 times
-- slower than the kernel on these keys.
--
-- == The contract
--
-- A t'Layout' says how large a record is and where its key is. Keys are
-- compared as unsigned bytes, from the first to the last, as 'compare' on
-- two 'ByteString' does. So a writer that puts a number in a key stores it
-- with its most significant byte first: the key of step 5 is the 8 bytes
-- of the id, then the transaction number in 4 bytes, big-endian. One
-- contract then fits every record and every key.
--
-- The sort is not stable: records with equal keys come out in an order
-- that is not specified. A caller that needs an order among them makes the
-- key longer, up to the whole record. The same array always gives the
-- same result: the spare depends on the size of the array only.
--
-- The kernel is a radix sort from the first bits of the key where the
-- records differ: in place while a group is large, and out of place with
-- a spare of a few MiB once it fits ('spareSize'). Its time grows with
-- the count of records times the size of the key, whatever the keys: it
-- is never quadratic. The C header says why, and what it rejected.
--
-- == The foreign call
--
-- The call is @safe@. A sort of 170 MB takes about 0.4 seconds, and an
-- @unsafe@ call keeps its capability for all that time: with one sort on
-- each core, every thread of the program would wait at each collection of
-- the garbage collector for the longest sort to end. A @safe@ call gives
-- the capability back first, for about a tenth of a microsecond more.
--
-- During a @safe@ call the collector can run, and it moves the memory
-- that is not pinned. So the array must be pinned: the bytes of a strict
-- 'ByteString', a storable vector, or memory of the C heap. Never give
-- 'sortBuffer' the bytes of an unpinned array, such as a
-- 'Data.ByteString.Short.ShortByteString'.
module Haskoin.Store.Settled.Kernel.Sort
  ( -- * Where the key is
    Layout (..),
    maxKeySize,
    SortError (..),

    -- * Sorting
    sortRecords,
    sortVector,
    sortBuffer,
    spareSize,
  )
where

import Control.Exception (bracket)
import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Word (Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.ForeignPtr (withForeignPtr)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr)
import System.IO.Unsafe (unsafeDupablePerformIO)

-- | How an array of records is laid out, in bytes: the size of a record,
-- and where its key is in it.
data Layout = Layout
  { -- | the size of each record, which is not 0
    recordSize :: !Int,
    -- | where the key starts in a record
    keyOffset :: !Int,
    -- | The length of the key, at most 'maxKeySize'. The key ends inside
    -- the record. An empty key leaves the array as it is.
    keySize :: !Int
  }
  deriving (Eq, Show)

-- | The longest key, in bytes: 64, @HASKOIN_STORE_SORT_MAX_KEY@ of the
-- C header, twice the 32 bytes of the largest record that the first build
-- plans. The kernel nests once for each byte of the key at most, and this
-- bound keeps its stack under 12 KB, which every thread has.
maxKeySize :: Int
maxKeySize = 64

-- | Why an array was not sorted. The order is the one of
-- @enum haskoin_store_sort_status@ of the C header, from 1.
data SortError
  = -- | The record size is 0, the key does not lie inside the record, or
    -- the key is longer than 'maxKeySize'.
    BadLayout
  | -- | the size of the array is not a whole number of records
    PartialRecord
  deriving (Eq, Show, Enum, Bounded)

-- | A sorted copy of the records, which are the bytes one after the other.
-- For tests and small arrays: a bucket of the first build is sorted where
-- it is, with 'sortVector' or 'sortBuffer'.
sortRecords :: Layout -> ByteString -> Either SortError ByteString
sortRecords layout records =
  -- The copy belongs to this call alone, so a second run of it, which
  -- unsafeDupablePerformIO allows, does no harm
  unsafeDupablePerformIO $
    unsafeUseAsCStringLen records $ \(bytes, size) -> do
      -- Pinned memory, as the call is safe
      copy <- BI.mallocByteString size
      sorted <- withForeignPtr copy $ \target -> do
        copyBytes target (castPtr bytes) size
        sortBuffer layout target size
      pure (BI.BS copy size <$ sorted)

-- | Sorts the records of a storable vector of bytes in place. The memory
-- of a storable vector is pinned.
sortVector :: Layout -> VSM.IOVector Word8 -> IO (Either SortError ())
sortVector layout records =
  VSM.unsafeWith records $ \bytes -> sortBuffer layout bytes (VSM.length records)

-- | Sorts in place the records in this count of bytes of pinned memory.
-- Nothing else may read or write the memory before the call ends. A
-- negative count of bytes is never a whole number of records, so it is
-- refused as a 'PartialRecord'.
--
-- The call takes a spare of 'spareSize' bytes of the C heap for its
-- time, and the kernel sorts a group of records that fits in it out of
-- place, which is faster than in place (@cbits\/haskoin_store_sort.c@
-- has the measures). The spare is at most half of the array, so a
-- caller that counts its memory and keeps room as large as half of what
-- it sorts, as the address records of step 4, holds no more at once.
sortBuffer :: Layout -> Ptr Word8 -> Int -> IO (Either SortError ())
sortBuffer layout bytes size
  | any (< 0) [layout.recordSize, layout.keyOffset, layout.keySize] = pure (Left BadLayout)
  | size < 0 = pure (Left PartialRecord)
  | otherwise =
      bracket (mallocBytes (max 1 spare)) free $ \memory ->
        result
          <$> c_sort_spare
            bytes
            (fromIntegral size)
            (fromIntegral layout.recordSize)
            (fromIntegral layout.keyOffset)
            (fromIntegral layout.keySize)
            memory
            (fromIntegral spare)
  where
    spare = spareSize size

-- | The bytes of the spare of 'sortBuffer' for an array of this many
-- bytes: half of the array, and 1 MiB at most. With four sorts at once
-- on four cores, a spare of 1 MiB was as fast as one of 8 MiB, or
-- faster: the spares of four sorts stay in the caches of the processor.
spareSize :: Int -> Int
spareSize size = max 0 (min (1024 * 1024) (size `div` 2))

-- | The answer of the kernel: 0, or a status of the C header from 1. A
-- status that is added to the header and not here reads as the last
-- error, so that it is still an error.
result :: CInt -> Either SortError ()
result 0 = Right ()
result status
  | status >= 1 && status <= known = Left (toEnum (fromIntegral status - 1))
  | otherwise = Left maxBound
  where
    known = fromIntegral (fromEnum (maxBound :: SortError)) + 1

-- | @haskoin_store_sort@: sorts the records of an array in place, and
-- answers 0 or the status of an error.
foreign import ccall safe "haskoin_store_sort_spare"
  c_sort_spare :: Ptr Word8 -> CSize -> CSize -> CSize -> CSize -> Ptr Word8 -> CSize -> IO CInt
