{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Kernel.Route
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The router kernel in C, @cbits\/haskoin_store_route.c@: copies each
-- record of an array to the buffer of its bucket.
--
-- == The problem
--
-- The first build is a bucket sort on disk. Step 2 gives 6.6 billion
-- records that go to bucket files: an address record by the range of the
-- route of its address, a spend record by the range of the height of the
-- output that it spends. Step 5 does the same with the starts of the
-- ids. A bucket file is written from start to end by large writes, so a
-- task holds a buffer for each bucket and writes a buffer when it is
-- full. Nothing may be done for one record in Haskell.
--
-- == The design
--
-- A t'Buckets' is the buffers of one task for the buckets of one kind of
-- record: one block of memory of the C heap, with the same count of bytes
-- for each bucket. 'route' gives the kernel a whole array of records. The
-- kernel copies them until a buffer is full, and comes back: 'route'
-- then gives that buffer to the action of the caller, which writes it
-- out, and calls the kernel again with the records that are left. So
-- Haskell works once for each full buffer. 'drain' gives the action what
-- is left in each buffer, when the task has no more record.
--
-- A record starts with a number of 4 bytes, most significant byte first,
-- which names its bucket: the records of the scanner start so
-- ("Haskoin.Store.Settled.Scan.BuildRecord"). A t'Selector' says how: by
-- ranges of the same width, for the start of a hash, or by a table, for
-- the height of a block. The C header says why, and what it rejected.
--
-- One core routes 190 to 350 million records of 28 bytes a second, 5 to 9
-- GB, to 64 to 4,096 buckets with buffers of 16 to 256 kB (an Intel Core
-- Ultra 9 275HX, GCC 15 at @-O2@): the 11 billion records of the chain
-- take under a minute of one core.
--
-- == The foreign call
--
-- The call is @safe@: it takes up to a millisecond for an array of the
-- scanner, and a task that routes must not hold the other threads at a
-- collection. So every pointer that the kernel gets is to memory that
-- the collector does not move: the C heap, and a storable vector.
module Haskoin.Store.Settled.Kernel.Route
  ( -- * The bucket of a record
    Selector (..),
    RouteError (..),

    -- * The buffers of a task
    Buckets,
    withBuckets,
    bucketCount,
    route,
    drain,
  )
where

import Control.Exception (bracket)
import Control.Monad (forM_, when)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca, free, mallocBytes)
import Foreign.Marshal.Array (callocArray, mallocArray, pokeArray)
import Foreign.Ptr (Ptr, WordPtr, castPtr, plusPtr, ptrToWordPtr)
import Foreign.Storable (peek, peekElemOff, pokeElemOff)

-- | How the number at the start of a record names its bucket.
data Selector
  = -- | The values of the number are cut into ranges of the same width,
    -- one for each bucket, in rising order. For the start of a hash: the
    -- buckets hold the same amount, and their order is the one of the
    -- keys.
    Even
  | -- | The bucket of each value, from 0: for a number that is not evenly
    -- spread, such as a height. A record whose number is past the end of
    -- the table, or whose bucket does not exist, stops the routing
    -- ('NoBucket').
    Table !(VS.Vector Word32)
  deriving (Eq, Show)

-- | Why records were not routed. The order is the one of
-- @enum haskoin_store_route_status@ of the C header, from 2.
data RouteError
  = -- | A record is shorter than the 4 bytes of its number, there is no
    -- bucket, or a buffer is smaller than a record.
    BadLayout
  | -- | The record at this index of the array has a number that the table
    -- gives no bucket. The records before it are in their buffers.
    NoBucket !Int
  deriving (Eq, Show)

-- | The buffers of one task for the buckets of one kind of record, in
-- memory of the C heap. Only one thread may use them at a time.
data Buckets = Buckets
  { -- | @struct haskoin_store_route_buckets@, which the kernel reads
    kernel :: !(Ptr KernelBuckets),
    -- | the buffers, one after the other
    buffers :: !(Ptr Word8),
    -- | the bytes that each buffer holds
    filled :: !(Ptr CSize),
    count :: !Int,
    -- | bytes of each buffer
    capacity :: !Int
  }

-- | @struct haskoin_store_route_buckets@: 4 numbers of the size of a
-- pointer, which the C compiler checks.
data KernelBuckets

-- | Runs an action with empty buffers for this count of buckets, each of
-- this count of bytes, and frees them. The memory is the product of the
-- two. A count or a size below 1 is taken as 1: the kernel then refuses
-- a record that does not fit ('BadLayout').
withBuckets :: Int -> Int -> (Buckets -> IO a) -> IO a
withBuckets asked size action =
  bracket (mallocBytes (count * capacity)) free $ \buffers ->
    bracket (callocArray count) free $ \filled ->
      bracket (mallocArray 4) free $ \kernel -> do
        pokeArray
          kernel
          [ptrToWordPtr buffers, ptrToWordPtr filled, fromIntegral count, fromIntegral capacity :: WordPtr]
        action Buckets {kernel = castPtr kernel, buffers, filled, count, capacity}
  where
    count = max 1 asked
    capacity = max 1 size

-- | The count of buckets of these buffers.
bucketCount :: Buckets -> Int
bucketCount buckets = buckets.count

-- | Copies an array of records to the buffers of their buckets: this
-- count of records of this size in bytes, one after the other at the
-- pointer, which must be to memory that the collector does not move.
--
-- The action is called for each buffer that fills up, with its bucket,
-- its bytes and their count, which is a whole count of records. It must
-- take the bytes before it ends, such as by a write to the file of the
-- bucket: the buffer is then empty again. What is left in the buffers
-- when the call ends stays for the next call, or for 'drain'.
route ::
  Selector -> Buckets -> Int -> Ptr Word8 -> Int -> (Int -> Ptr Word8 -> Int -> IO ()) -> IO (Either RouteError ())
route selector buckets recordSize records total full =
  alloca $ \done -> alloca $ \bucket ->
    let call from = case selector of
          Even -> c_routeEven (at from) (left from) (fromIntegral recordSize) buckets.kernel done bucket
          Table table -> VS.unsafeWith table $ \numbers ->
            c_routeTable
              (at from)
              (left from)
              (fromIntegral recordSize)
              numbers
              (fromIntegral (VS.length table))
              buckets.kernel
              done
              bucket
        at from = records `plusPtr` (from * recordSize)
        left from = fromIntegral (max 0 (total - from))
        go from = do
          status <- call from
          routed <- (from +) . fromIntegral <$> peek done
          case status of
            0 -> pure (Right ())
            1 -> do
              empty buckets full . fromIntegral =<< peek bucket
              go routed
            3 -> pure (Left (NoBucket routed))
            _ -> pure (Left BadLayout)
     in if recordSize < 0 then pure (Left BadLayout) else go 0

-- | Gives the action what each buffer holds, as 'route' does for a full
-- buffer, in the order of the buckets, and leaves every buffer empty. A
-- buffer that holds nothing is not given.
drain :: Buckets -> (Int -> Ptr Word8 -> Int -> IO ()) -> IO ()
drain buckets action = forM_ [0 .. buckets.count - 1] (empty buckets action)

-- | Gives the action what the buffer of a bucket holds, if anything, and
-- empties the buffer.
empty :: Buckets -> (Int -> Ptr Word8 -> Int -> IO ()) -> Int -> IO ()
empty buckets action bucket = do
  size <- fromIntegral <$> peekElemOff buckets.filled bucket
  when (size > 0) $ do
    action bucket (buckets.buffers `plusPtr` (bucket * buckets.capacity)) size
    pokeElemOff buckets.filled bucket 0

-- | @haskoin_store_route_even@: answers a status of the C header, and
-- writes the count of the records that it copied and the bucket that is
-- full.
foreign import ccall safe "haskoin_store_route_even"
  c_routeEven :: Ptr Word8 -> CSize -> CSize -> Ptr KernelBuckets -> Ptr CSize -> Ptr CSize -> IO CInt

-- | @haskoin_store_route_table@: the same, with the table of the
-- buckets and its size.
foreign import ccall safe "haskoin_store_route_table"
  c_routeTable ::
    Ptr Word8 -> CSize -> CSize -> Ptr Word32 -> CSize -> Ptr KernelBuckets -> Ptr CSize -> Ptr CSize -> IO CInt
