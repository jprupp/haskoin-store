{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Kernel.Ids
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The id kernel in C, @cbits\/haskoin_store_ids.c@: counts the starts
-- of the transaction ids by bucket, and writes the record of the file of
-- transaction ids of each one at its place in the array of its bucket.
--
-- == The problem
--
-- Step 2 of the first build leaves the first 8 bytes of the id of each
-- transaction, at 8 times its number: 1.49 billion of them on mainnet.
-- Step 5 needs records of 12 bytes, the 8 bytes then the number, in
-- buckets that it sorts in memory (the step and its file of ids are
-- deleted with the settled files; the kernel stays). The
-- number of a start is its place, so the record is made where the start
-- is read. Nothing may be done for one record in Haskell.
--
-- == The design
--
-- A start is in the bucket that 'Haskoin.Store.Settled.Kernel.Route.Even'
-- gives a record that starts with it: by its first 4 bytes, so the
-- buckets in their order hold the starts in their order. 'countStarts'
-- adds the starts of each bucket to a count. 'spreadStarts' writes the
-- record of each start of a window of buckets at the place that the
-- cursor of its bucket names, and moves the cursor. The caller plans
-- the cursors from the counts, so several threads can spread at once
-- into one array, each with cursors of its own. The C header says why,
-- and what it rejected.
--
-- One core of an Intel Core Ultra 9 275HX (GCC 15 at @-O2@), on starts
-- of mainnet, counts 1.5 to 2.1 billion starts a second, and spreads
-- 360 to 660 million: about 3 seconds of one core for each pass over
-- the whole chain.
--
-- == The foreign calls
--
-- The calls are @safe@: a part of 4 million starts takes a few
-- milliseconds, and the other threads must not wait for it at a
-- collection. So every pointer is to memory that the collector does not
-- move: the C heap, or a storable vector.
module Haskoin.Store.Settled.Kernel.Ids
  ( -- * The kernel
    IdsError (..),
    Window (..),
    countStarts,
    spreadStarts,

    -- * Whole arrays at once
    countsOf,
    spreadOf,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.ForeignPtr (withForeignPtr)
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (peek)
import System.IO.Unsafe (unsafePerformIO)

-- | Why the kernel did not do all its work. The order is the one of
-- @enum haskoin_store_ids_status@ of the C header, from 1.
data IdsError
  = -- | There is no bucket or more than 2^32, the window is not inside the
    -- buckets, or the numbers of the starts pass 2^32 - 1. Nothing was
    -- done.
    BadLayout
  | -- | The start at this index has no place left in its bucket: the
    -- counts that the places come from are not those of the starts. The
    -- records of the starts before it are written.
    Full !Int
  deriving (Eq, Show)

-- | The buckets whose records a spread writes: from the first, up to
-- before the end, among this count of buckets.
data Window = Window
  { buckets :: !Int,
    firstBucket :: !Int,
    endBucket :: !Int
  }
  deriving (Eq, Show)

-- | Adds to the count of each bucket the starts of this count at the
-- pointer that are in it. The count of buckets is the length of the
-- vector.
countStarts :: Ptr Word8 -> Int -> VSM.IOVector Word64 -> IO (Either IdsError ())
countStarts starts count counts =
  VSM.unsafeWith counts $ \bucketCounts ->
    status <$> c_count starts (fromIntegral count) (fromIntegral (VSM.length counts)) bucketCounts
  where
    status 0 = Right ()
    status _ = Left BadLayout

-- | Writes the record of each of this count of starts at the pointer,
-- the first of which has this number, whose bucket is in the window: at
-- 12 times the cursor of its bucket in the array of the records, which
-- then rises by one. A cursor that is not below the limit of its bucket
-- stops the call ('Full'). The cursors and the limits have one number
-- for each bucket of the window, and are counted in records from the
-- start of the array, which must hold every place that they name.
spreadStarts :: Window -> Ptr Word8 -> Int -> Word32 -> Ptr Word8 -> VSM.IOVector Word64 -> VS.Vector Word64 -> IO (Either IdsError ())
spreadStarts window starts count firstNumber records cursors limits
  | VSM.length cursors /= width || VS.length limits /= width || width < 0 = pure (Left BadLayout)
  | otherwise =
      VSM.unsafeWith cursors $ \cursorsAt -> VS.unsafeWith limits $ \limitsAt -> alloca $ \done -> do
        answer <- c_spread starts (fromIntegral count) firstNumber (fromIntegral window.buckets) (fromIntegral window.firstBucket) (fromIntegral window.endBucket) records cursorsAt limitsAt done
        case answer of
          0 -> pure (Right ())
          2 -> Left . Full . fromIntegral <$> peek done
          _ -> pure (Left BadLayout)
  where
    width = window.endBucket - window.firstBucket

-- | The count of the starts of each bucket among this count of buckets,
-- for starts that are 8 bytes each, one after the other. For tests and
-- small arrays. Bytes after the last whole start are not a start.
countsOf :: Int -> ByteString -> Either IdsError [Int]
countsOf buckets starts
  | buckets < 1 = Left BadLayout
  | otherwise = unsafePerformIO $ do
      counts <- VSM.replicate buckets 0
      counted <- unsafeUseAsCStringLen starts $ \(bytes, size) -> countStarts (castPtr bytes) (size `div` 8) counts
      found <- VS.freeze counts
      pure (map fromIntegral (VS.toList found) <$ counted)

-- | The records of the starts of each bucket of a window, the first
-- start with this number, in the order of the starts: what a spread
-- writes when each bucket has the room of its count. For tests and
-- small arrays.
spreadOf :: Window -> Word32 -> ByteString -> Either IdsError [ByteString]
spreadOf window firstNumber starts = do
  counts <- countsOf window.buckets starts
  let inWindow = take (window.endBucket - window.firstBucket) (drop window.firstBucket counts)
      places = scanl (+) 0 inWindow
      total = last places
  unsafePerformIO $ do
    -- Pinned memory, as the call is safe
    memory <- BI.mallocByteString (12 * total)
    cursors <- VS.thaw (VS.fromList (map fromIntegral (init places)))
    spread <- withForeignPtr memory $ \records ->
      unsafeUseAsCStringLen starts $ \(bytes, size) ->
        spreadStarts window (castPtr bytes) (size `div` 8) firstNumber records cursors (VS.fromList (map fromIntegral (drop 1 places)))
    let array = BI.BS memory (12 * total)
    pure ([BS.take (12 * n) (BS.drop (12 * at) array) | (at, n) <- zip places inWindow] <$ spread)

-- | @haskoin_store_ids_count@: answers a status of the C header.
foreign import ccall safe "haskoin_store_ids_count"
  c_count :: Ptr Word8 -> CSize -> CSize -> Ptr Word64 -> IO CInt

-- | @haskoin_store_ids_spread@: answers a status of the C header, and
-- writes the count of the starts that it read.
foreign import ccall safe "haskoin_store_ids_spread"
  c_spread :: Ptr Word8 -> CSize -> Word32 -> CSize -> CSize -> CSize -> Ptr Word8 -> Ptr Word64 -> Ptr Word64 -> Ptr CSize -> IO CInt
