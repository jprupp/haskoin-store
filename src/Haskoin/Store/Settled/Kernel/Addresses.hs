-- |
-- Module      : Haskoin.Store.Settled.Kernel.Addresses
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The kernel in C of the address step of the first build,
-- @cbits\/haskoin_store_addresses.c@: puts the address records of a bucket in
-- the order of the database ('sortedBucket'), and finds the coins among them
-- ('findCoins'). The C header says how, and why it is not a sort.
--
-- The calls are @safe@: a collection of the garbage collector does not wait
-- for them. So the memory that they are given does not move: it is of the C
-- heap, or pinned.
module Haskoin.Store.Settled.Kernel.Addresses
  ( -- * The order
    sortedBucket,
    padding,
    sortMemory,

    -- * The coins
    ChainOutputs (..),
    CoinsError (..),
    findCoins,
  )
where

import Control.Monad (foldM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Marshal.Array (allocaArray, pokeArray)
import Foreign.Marshal.Utils (fillBytes)
import Foreign.Ptr (Ptr, WordPtr, castPtr, ptrToWordPtr)
import Foreign.Storable (peek, peekElemOff, pokeElemOff)
import Haskoin.Store.Settled.Build.Drive (withMemory)
import Haskoin.Store.Settled.Build.Packed
  ( Form (..),
    PackedBlock (..),
    addressForm,
    blocksOf,
    firstTx,
    packBufferBytes,
  )

-- | The bytes after the packed records that 'sortedBucket' may read and
-- write: @HASKOIN_STORE_ADDRESSES_PADDING@ of the C header, and enough that a
-- small bucket is sorted in the memory of its packed records.
padding :: Int
padding = 1024 * 1024

-- | The memory, in bytes, that 'sortedBucket' takes itself: the records of a
-- block.
sortMemory :: Int
sortMemory = packBufferBytes

-- | The records of a group are about these bytes, which the second cache of a
-- processor holds with the memory that sorts them.
groupBytes :: Int
groupBytes = 32 * 1024

-- | Unpacks the address records of a bucket and puts them in the order of
-- their keys, the newest transaction of a key first; the records of one
-- transaction and one key are in no order. The bucket is one of so many
-- even parts of the keys ('Haskoin.Store.Settled.Kernel.Route.routeEvenly').
--
-- The packed records are lost: their memory, with 'padding' bytes after them,
-- is what the sort works in. The action gets the records of each block before
-- that, the block of the oldest transactions first. 'False' when the bytes
-- are not this many whole records of the bucket: what the action got is then
-- worth nothing.
sortedBucket ::
  -- | the count of the buckets, and which one this is
  (Int, Int) ->
  -- | the packed records, and their bytes
  (Ptr Word8, Int) ->
  -- | the count of the records, and the memory for them
  (Int, Ptr Word8) ->
  (Ptr Word8 -> Int -> IO ()) ->
  IO Bool
sortedBucket (buckets, bucket) (packed, size) (count, records) also =
  blocksOf packed size >>= \case
    Just blocks | sum (map (.records) blocks) == count -> allocaArray groups $ \places -> do
      fillBytes places 0 (4 * groups)
      whole <- foldM (\good block -> if good then counted places block else pure False) True blocks
      if not whole
        then pure False
        else do
          _ <- foldM (\before group -> toEnds places before group) 0 [0 .. groups - 1]
          oldestFirst <- map snd . sortOn (Down . fst) <$> mapM (\block -> (,block) <$> firstTx block) blocks
          withMemory sortMemory $ \plain -> forM_ oldestFirst $ \block -> do
            c_place block.body (fromIntegral block.records) parts bits places plain records
            also plain block.records
          c_sort records (fromIntegral count) parts bits places packed (fromIntegral (size + padding))
          pure True
    _ -> pure False
  where
    parts = fromIntegral buckets
    bits = fromIntegral groupBits
    groups = 2 ^ groupBits
    groupBits = length (takeWhile (> groupBytes) (take 11 (iterate (`div` 2) allBytes))) :: Int
    allBytes = count * addressForm.recordBytes

    counted :: Ptr Word32 -> PackedBlock -> IO Bool
    counted places block =
      (== 0) <$> c_count block.body blockBytes blockRecords parts (fromIntegral bucket) bits places
      where
        blockBytes = fromIntegral (block.bytes - 8)
        blockRecords = fromIntegral block.records

    -- Makes the count of a group the place of its end
    toEnds :: Ptr Word32 -> Word32 -> Int -> IO Word32
    toEnds places before group = do
      end <- (before +) <$> peekElemOff places group
      end <$ pokeElemOff places group end

-- | The outputs of the chain, and which of them nothing spends.
data ChainOutputs = ChainOutputs
  { -- | A bit for each output, 1 when nothing spends it: output N is bit
    -- N mod 8 of byte N div 8 ('Haskoin.Store.Settled.Build.SpendersFiles.unspentFile')
    unspent :: !ByteString,
    -- | the number of the first output and of the first transaction of each
    -- height, then the counts of the chain
    firstOutputs :: !(VS.Vector Word64),
    firstTxs :: !(VS.Vector Word64)
  }

-- | What is wrong with an address record. The order is the one of the C
-- header, from 3.
data CoinsError
  = NoTransaction
  | NoOutput
  deriving (Eq, Show)

-- | Finds the outputs that nothing spends among so many address records, and
-- writes a record of 28 bytes for each to the second pointer: the number of
-- the transaction and the position of the output in its block, most
-- significant byte first, then the amount and the key of the address. Gives
-- their count.
findCoins :: ChainOutputs -> Ptr Word8 -> Int -> Ptr Word8 -> IO (Either CoinsError Int)
findCoins outputs records count coins =
  unsafeUseAsCStringLen outputs.unspent $ \(unspent, unspentSize) ->
    VS.unsafeWith outputs.firstOutputs $ \firstOutputs -> VS.unsafeWith outputs.firstTxs $ \firstTxs ->
      allocaArray 5 $ \chain -> alloca $ \found -> do
        pokeArray
          chain
          [ ptrToWordPtr unspent,
            fromIntegral unspentSize,
            ptrToWordPtr firstOutputs,
            ptrToWordPtr firstTxs,
            fromIntegral (VS.length outputs.firstTxs - 1)
          ]
        c_coins records (fromIntegral count) (castPtr chain) coins found >>= \case
          0 -> Right . fromIntegral <$> peek found
          3 -> pure (Left NoTransaction)
          _ -> pure (Left NoOutput)

foreign import ccall safe "haskoin_store_addresses_count"
  c_count :: Ptr Word8 -> CSize -> Word32 -> Word32 -> Word32 -> Word32 -> Ptr Word32 -> IO CInt

foreign import ccall safe "haskoin_store_addresses_place"
  c_place :: Ptr Word8 -> Word32 -> Word32 -> Word32 -> Ptr Word32 -> Ptr Word8 -> Ptr Word8 -> IO ()

foreign import ccall safe "haskoin_store_addresses_sort"
  c_sort :: Ptr Word8 -> Word32 -> Word32 -> Word32 -> Ptr Word32 -> Ptr Word8 -> CSize -> IO ()

foreign import ccall safe "haskoin_store_addresses_coins"
  c_coins :: Ptr Word8 -> CSize -> Ptr WordPtr -> Ptr Word8 -> Ptr CSize -> IO CInt
