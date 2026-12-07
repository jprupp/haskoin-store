{-# LANGUAGE ForeignFunctionInterface #-}

-- |
-- Module      : Haskoin.Store.Settled.Kernel.Coins
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The binding of the coins kernel (@cbits\/haskoin_store_coins.h@): the
-- unspent outputs of a block, from its bytes, the places of its
-- transactions in @txs.dat@ and the bits of the join.
--
-- == Why a kernel
--
-- The coins step of a bootstrap ("Haskoin.Store.Bootstrap.Coins") walks
-- every transaction of the chain, 1.5 billion on a main network, to find
-- the one in ten that has an unspent output, and needs the id of that
-- one. In Haskell the walk was a few lists for each transaction and a
-- decoder for each one kept, and the id one hash at a time. The kernel
-- tests the bits of a transaction and steps over it, and hashes the ids
-- of those it keeps together: eight at once on a processor without the
-- SHA instructions.
--
-- == What it gives
--
-- 'unspentOutputs' gives the unspent outputs of a block as one byte
-- string of records of 'recordSize' bytes, and 'outputAt' reads one. The
-- kernel decides nothing about an output: whether it is a coin, its
-- digest and its hash are the caller's.
--
-- A block whose places or transactions are not what the scan left is
-- refused, with the position of the transaction: the files of the index
-- are then not those of these block files.
module Haskoin.Store.Settled.Kernel.Coins
  ( UnspentOutput (..),
    CoinsRefusal (..),
    unspentOutputs,
    recordSize,
    recordCount,
    outputAt,
  )
where

import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeIndex, unsafeUseAsCStringLen)
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CSize (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (peek)
import System.IO.Unsafe (unsafePerformIO)

-- | An unspent output of a block.
data UnspentOutput = UnspentOutput
  { -- | the position of its transaction in the block: 0 is the coinbase
    tx :: !Word32,
    -- | its index among the outputs of its transaction
    index :: !Word32,
    value :: !Word64,
    -- | where its script starts in the bytes of the block, and its size
    scriptAt :: !Int,
    scriptSize :: !Int,
    -- | the 32 bytes of the id of its transaction: a slice of the
    -- records, with no copy
    txid :: !ByteString
  }
  deriving (Eq, Show)

-- | Why the kernel refused a block.
data CoinsRefusal
  = -- | the place of a transaction is outside the block, or before the
    -- place of the transaction before it
    BadPlace
  | -- | the bytes at the place of a transaction are not one transaction
    NoTransaction
  | -- | a transaction has not the count of outputs that the places say
    OutputsDiffer
  | -- | the places are fewer than the transactions, or the block is too
    -- large for the kernel
    BadCall
  deriving (Eq, Show)

-- | The bytes of the record of an output.
recordSize :: Int
recordSize = 56

-- | The unspent outputs of a block, in their order, as records for
-- 'outputAt', or the position of the transaction that the kernel stopped
-- at and why.
--
-- The arguments: the bytes of the block from its header; the 8 bytes of
-- each of its transactions in @txs.dat@; the count of its outputs; the
-- bits of the unspent outputs of the chain
-- ("Haskoin.Store.Settled.Build.SpendersFiles"); and the number of its
-- first output in those bits.
unspentOutputs :: ByteString -> ByteString -> Word32 -> ByteString -> Word64 -> Either (Int, CoinsRefusal) ByteString
unspentOutputs block places outputs bits firstOutput
  | BS.length places `mod` 8 /= 0 || BS.length block > 0xffffffff = Left (0, BadCall)
  | otherwise = unsafePerformIO $
      unsafeUseAsCStringLen block $ \(blockPtr, blockSize) ->
        unsafeUseAsCStringLen places $ \(placesPtr, placesSize) ->
          unsafeUseAsCStringLen bits $ \(bitsPtr, bitsSize) -> do
            let txCount = fromIntegral (placesSize `div` 8)
            room <- c_count (castPtr bitsPtr) (fromIntegral bitsSize) firstOutput (fromIntegral outputs)
            alloca $ \written -> alloca $ \stopped -> do
              let call records =
                    c_block
                      (castPtr blockPtr)
                      (fromIntegral blockSize)
                      (castPtr placesPtr)
                      txCount
                      outputs
                      (castPtr bitsPtr)
                      (fromIntegral bitsSize)
                      firstOutput
                      records
                      room
                      written
                      stopped
              (records, status) <- BI.createUptoN' (recordSize * fromIntegral room) $ \records -> do
                status <- call records
                count <- peek written
                pure (if status == 0 then recordSize * fromIntegral count else 0, status)
              at <- fromIntegral <$> peek stopped
              pure $ case status of
                0 -> Right records
                1 -> Left (at, BadPlace)
                2 -> Left (at, NoTransaction)
                -- no room: the block has more unspent outputs than its
                -- count of outputs spans in the bits
                _ -> Left (at, OutputsDiffer)

-- | The count of the outputs of the records of 'unspentOutputs'.
recordCount :: ByteString -> Int
recordCount records = BS.length records `div` recordSize

-- | An output of the records of 'unspentOutputs', by its position there,
-- which must be below 'recordCount'.
outputAt :: ByteString -> Int -> UnspentOutput
outputAt records position =
  UnspentOutput
    { tx = fromIntegral (number 0 4),
      index = fromIntegral (number 4 4),
      value = number 8 8,
      scriptAt = fromIntegral (number 16 4),
      scriptSize = fromIntegral (number 20 4),
      txid = BS.take 32 (BS.drop (start + 24) records)
    }
  where
    start = recordSize * position
    -- A number of the record, in the byte order of the processor, which
    -- the kernel wrote it in: least significant byte first on every
    -- processor that the store is built for
    number :: Int -> Int -> Word64
    number at width = go (width - 1) 0
      where
        go i acc
          | i < 0 = acc
          | otherwise = go (i - 1) (acc `shiftL` 8 .|. fromIntegral (unsafeIndex records (start + at + i)))

-- | @haskoin_store_coins_count@: a few instructions for each byte of the
-- bits of one block.
foreign import ccall unsafe "haskoin_store_coins_count"
  c_count :: Ptr Word8 -> Word64 -> Word64 -> Word64 -> IO CSize

-- | @haskoin_store_coins_block@. Safe: a block of a few MiB whose every
-- transaction is kept hashes for milliseconds, during which the other
-- threads must be free to collect.
foreign import ccall safe "haskoin_store_coins_block"
  c_block ::
    Ptr Word8 ->
    Word32 ->
    Ptr Word8 ->
    Word32 ->
    Word32 ->
    Ptr Word8 ->
    Word64 ->
    Word64 ->
    Ptr Word8 ->
    CSize ->
    Ptr CSize ->
    Ptr Word32 ->
    IO Word32
