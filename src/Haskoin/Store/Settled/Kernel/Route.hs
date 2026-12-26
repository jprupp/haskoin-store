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
-- The first build is a bucket sort on disk. Step 2 gives billions of spend
-- records, and each goes to the bucket of the range of the height of the
-- output that it spends. The records of a bucket are written by large
-- writes, so a task holds a buffer for each bucket and writes a
-- buffer when it is full. Nothing may be done for one record in Haskell.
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
-- A record starts with a number of 4 bytes, most significant byte first:
-- the height, in a spend record of the scanner
-- ("Haskoin.Store.Settled.Scan.BuildRecord"), or the start of the key, in
-- an address record. 'route' takes the bucket of each height from a table of
-- the caller, as outputs are not evenly spread over the heights.
-- 'routeEvenly' needs none: the keys are even.
--
-- == The foreign call
--
-- The call is @safe@: it takes up to a millisecond for an array of the
-- scanner, and a task that routes must not hold the other threads at a
-- collection. So every pointer that the kernel gets is to memory that
-- the collector does not move: the C heap, and a storable vector.
module Haskoin.Store.Settled.Kernel.Route
  ( RouteError (..),

    -- * The buffers of a task
    Buckets,
    withBuckets,
    bucketCount,
    route,
    routeEvenly,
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
-- The table gives the bucket of each number, from 0. A record whose number
-- is past the end of the table, or whose bucket does not exist, stops the
-- routing ('NoBucket').
--
-- The action is called for each buffer that fills up, with its bucket,
-- its bytes and their count, which is a whole count of records. It must
-- take the bytes before it ends, such as by a write to the file of the
-- bucket: the buffer is then empty again. What is left in the buffers
-- when the call ends stays for the next call, or for 'drain'.
route ::
  VS.Vector Word32 ->
  Buckets ->
  Int ->
  Ptr Word8 ->
  Int ->
  (Int -> Ptr Word8 -> Int -> IO ()) ->
  IO (Either RouteError ())
route table buckets recordSize records total full =
  VS.unsafeWith table $ \numbers ->
    routeWith
      (\from left size -> c_routeTable from left size numbers (fromIntegral (VS.length table)))
      buckets
      recordSize
      records
      total
      full

-- | The same as 'route' with no table: the numbers of 4 bytes are cut in
-- this count of even parts, and the bucket of a record is the part that its
-- number is in, from 0. So the buckets rise with the numbers.
routeEvenly ::
  Word32 -> Buckets -> Int -> Ptr Word8 -> Int -> (Int -> Ptr Word8 -> Int -> IO ()) -> IO (Either RouteError ())
routeEvenly parts = routeWith (\from left size -> c_routeEven from left size parts)

-- | Calls a router until every record is in its buffer.
routeWith ::
  (Ptr Word8 -> CSize -> CSize -> Ptr KernelBuckets -> Ptr CSize -> Ptr CSize -> IO CInt) ->
  Buckets ->
  Int ->
  Ptr Word8 ->
  Int ->
  (Int -> Ptr Word8 -> Int -> IO ()) ->
  IO (Either RouteError ())
routeWith kernel buckets recordSize records total full =
  alloca $ \done -> alloca $ \bucket ->
    let at from = records `plusPtr` (from * recordSize)
        left from = fromIntegral (max 0 (total - from))
        go from = do
          status <- kernel (at from) (left from) (fromIntegral recordSize) buckets.kernel done bucket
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

-- | @haskoin_store_route_table@: answers a status of the C header, and
-- writes the count of the records that it copied and the bucket that is
-- full.
foreign import ccall safe "haskoin_store_route_table"
  c_routeTable ::
    Ptr Word8 -> CSize -> CSize -> Ptr Word32 -> CSize -> Ptr KernelBuckets -> Ptr CSize -> Ptr CSize -> IO CInt

-- | @haskoin_store_route_even@: the same, with a count of even parts in
-- place of the table.
foreign import ccall safe "haskoin_store_route_even"
  c_routeEven :: Ptr Word8 -> CSize -> CSize -> Word32 -> Ptr KernelBuckets -> Ptr CSize -> Ptr CSize -> IO CInt
