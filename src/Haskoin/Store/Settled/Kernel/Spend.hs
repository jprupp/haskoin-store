{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Kernel.Spend
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The spend kernel in C, @cbits\/haskoin_store_spend.c@: the join of
-- step 3 of the first build, which gives each output of a range of
-- heights the number of the transaction that spends it.
--
-- == The problem
--
-- The chain has 3.6 billion spend records and 1.5 billion transactions,
-- and step 3 handles each once: a transaction goes into an index by
-- the start of its id, and a record is a search in that index and a
-- write at the place of its output
-- ("Haskoin.Store.Settled.Build.SpendJoin" has the rules). Both are at places
-- of memory that the processor cannot guess, in arrays of 100 to 200
-- MB.
--
-- == Why it is in C
--
-- The join was first written in Haskell, as a loop over the same
-- memory, with the same table. On the whole of mainnet it took 142 ns
-- for a record and 99 ns for a transaction of the index with 24 tasks,
-- and 57 and 48 ns with 4: the loop waits for the memory at each step.
-- The index and the join were three quarters of the time of the tasks
-- of the step, on both machines. The kernel works on 16 records at a
-- time and asks for the memory of all of them before it uses it, which
-- Haskell has no good way to say. With 4 tasks it takes 25 ns for a
-- record and 27 ns for a transaction, and the step 59 seconds where it
-- took 99. With 24 tasks the memory of the machine is the limit, not
-- the loop: 100 ns for a record, and the step takes 42 seconds where it
-- took 49. The C header has the layout of the table, and what it
-- rejected.
--
-- == The design
--
-- 'indexTxs' fills the index of the transactions of a range, in memory
-- that the caller gives: 'slotCount' slots of 'slotSize' bytes. Then
-- 'joinSpends' takes spend records, as many as the caller has read, and
-- writes the spenders to the part of the file of spenders of the range,
-- which the caller holds in memory too. It stops at the first record
-- that is wrong or names twins. 'placeSpender' places one spender, for
-- the caller that settled twins.
--
-- 'kernelSpenders' does a whole range with vectors, for tests and
-- small ranges, and answers as
-- 'Haskoin.Store.Settled.Build.SpendJoin.rangeSpenders' does.
--
-- == The foreign calls
--
-- The calls are @safe@: the index of a range of mainnet takes a tenth
-- of a second, and a task that joins must not hold the other threads at
-- a collection. So every pointer that the kernel gets is to memory that
-- the collector does not move: the C heap, and a storable vector.
module Haskoin.Store.Settled.Kernel.Spend
  ( -- * The index of the transactions
    slotSize,
    slotCount,
    indexTxs,

    -- * The join
    spendSize,
    joinSpends,
    placeSpender,
    spenderAt,

    -- * A whole range at once
    kernelSpenders,
  )
where

import Control.Exception (bracket)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Word (Word32, Word64, Word8, byteSwap32)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca, free, mallocBytes)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (peek, peekElemOff, pokeElemOff)
import GHC.ByteOrder (ByteOrder (..), targetByteOrder)
import Haskoin.Store.Settled.Build.SpendJoin
import Haskoin.Store.Settled.Files.Spenders (noSpender)
import Haskoin.Store.Settled.Scan.BuildRecord (IdPrefix, SpendRecord, TxPlace)
import System.IO.Unsafe (unsafePerformIO)

-- | Bytes of a slot of the index: @HASKOIN_STORE_SPEND_SLOT@ of the C
-- header.
slotSize :: Int
slotSize = 16

-- | The slots of the index of this count of transactions: 3 for 2, and
-- one more, so that one slot at least is free and a search ends.
--
-- Half as many again keeps a search short: 2 slots are read for a
-- transaction that is there, in one or two lines of the cache of the
-- processor. Twice as many would be 1.5 slots, for 8 bytes more for
-- each transaction.
slotCount :: Int -> Int
slotCount txs = txs + txs `div` 2 + 1

-- | Bytes of a spend record: @HASKOIN_STORE_SPEND_RECORD@ of the C
-- header.
spendSize :: Int
spendSize = 20

-- | Fills the index of the transactions of a range.
--
-- The starts of the ids are 8 bytes for each transaction of the range,
-- in the order of the chain, as @txids.dat@ of step 2 has them, and the
-- places 8 bytes for each, as @txs.dat@ has them
-- ('Haskoin.Store.Settled.Scan.BuildRecord.TxPlace'). The table is memory for
-- this count of slots of 'slotSize' bytes, at least 'slotCount' of the
-- transactions. Gives the count of the transactions that have the
-- start of id of a transaction before them in their block.
--
-- All the memory must be memory that the collector does not move.
indexTxs :: RangeBlocks -> Ptr Word8 -> Ptr Word8 -> Int -> Ptr Word8 -> IO (Either IndexError Int)
indexTxs blocks ids places slots table
  | not (wellFormed blocks) || slots < 0 = pure (Left BadLayout)
  | otherwise =
      VS.unsafeWith blocks.txStarts $ \txStarts -> VS.unsafeWith blocks.outputStarts $ \outputStarts ->
        alloca $ \twins -> alloca $ \failed -> do
          status <- c_index txStarts outputStarts (fromIntegral (blockCount blocks)) ids places table (fromIntegral slots) twins failed
          at <- fromIntegral <$> peek failed
          case status of
            0 -> Right . fromIntegral <$> peek twins
            2 -> pure (Left (BadPlace at))
            3 -> pure (Left (TooLarge at))
            _ -> pure (Left BadLayout)

-- | Goes through spend records and writes the number of each spender at
-- the place of the output that it spends, in the part of the file of
-- spenders of a range.
--
-- The arguments after the blocks of the range, which are those that the
-- table was filled for: the count of the transactions of the whole
-- chain, the table of 'indexTxs' and the count of its slots, the
-- records, of 'spendSize' bytes each, and their count, and the part,
-- with 4 bytes for each output of the range, which hold
-- 'Haskoin.Store.Settled.Files.Spenders.noSpender' for an output that no
-- record spent yet.
--
-- Gives the count of the records that were placed, which are the first
-- ones, and why it stopped when that is not all of them: the record at
-- that rank was not placed.
joinSpends :: RangeBlocks -> Word32 -> Ptr Word8 -> Int -> Ptr Word8 -> Int -> Ptr Word32 -> IO (Int, Maybe Stop)
joinSpends blocks chainTxs table slots records count part =
  VS.unsafeWith blocks.outputStarts $ \outputStarts ->
    alloca $ \done -> alloca $ \earlier -> do
      status <- c_join blocks.firstHeight outputStarts (fromIntegral (blockCount blocks)) chainTxs table (fromIntegral slots) records (fromIntegral (max 0 count)) (castPtr part) done earlier
      placed <- fromIntegral <$> peek done
      spender <- peek earlier
      pure . (placed,) $ case status of
        0 -> Nothing
        1 -> Just Twins
        2 -> Just (Refused HeightOutside)
        3 -> Just (Refused UnknownSpender)
        5 -> Just (Refused NoOutput)
        6 -> Just (Refused (SpentTwice spender))
        -- A status that is added to the header and not here still stops
        -- the build
        _ -> Just (Refused NoTransaction)

-- | Writes the number of a spender at the place of an output of the
-- part of a range, by the rank of the output in the range, as the
-- kernel does: least significant byte first. An output that has a
-- spender keeps it: its number is given, and nothing is written.
placeSpender :: Ptr Word32 -> Int -> Word32 -> IO (Maybe Word32)
placeSpender part output spender =
  spenderAt part output >>= \case
    Nothing -> Nothing <$ pokeElemOff part output (fromLittle spender)
    earlier -> pure earlier

-- | The spender that an output of the part of a range has, by the rank
-- of the output in the range, or nothing when it has none yet.
spenderAt :: Ptr Word32 -> Int -> IO (Maybe Word32)
spenderAt part output = do
  earlier <- peekElemOff part output
  pure (if earlier == noSpender then Nothing else Just (fromLittle earlier))

-- | A number of 4 bytes that was read from bytes with the least
-- significant first, as the processor has it, and back.
fromLittle :: Word32 -> Word32
fromLittle = case targetByteOrder of
  LittleEndian -> id
  BigEndian -> byteSwap32

-- | The spender of each output of a range, by the kernel: the same
-- arguments and the same answer as
-- 'Haskoin.Store.Settled.Build.SpendJoin.rangeSpenders'.
--
-- For tests and small ranges: it copies nothing but the part, and holds
-- the table beside the vectors.
kernelSpenders :: RangeBlocks -> Word32 -> VS.Vector IdPrefix -> VS.Vector TxPlace -> VS.Vector SpendRecord -> Either RangeError (VS.Vector Word32)
kernelSpenders blocks chainTxs ids places spends
  | not (wellFormed blocks) || VS.length ids /= rangeTxs blocks || VS.length places /= rangeTxs blocks = Left (NotIndexed BadLayout)
  | otherwise = unsafePerformIO . bracket (mallocBytes (slotSize * slots)) free $ \table ->
      VS.unsafeWith ids $ \idBytes -> VS.unsafeWith places $ \placeBytes ->
        indexTxs blocks (castPtr idBytes) (castPtr placeBytes) slots table >>= \case
          Left failed -> pure (Left (NotIndexed failed))
          Right _ -> do
            part <- VSM.replicate (rangeOutputs blocks) noSpender
            stopped <- VS.unsafeWith spends $ \records ->
              VSM.unsafeWith part (joinSpends blocks chainTxs table slots (castPtr records) (VS.length spends))
            case stopped of
              (rank, Just stop) -> pure (Left (Stopped rank stop))
              -- As the file has them: least significant byte first
              (_, Nothing) -> Right . VS.map fromLittle <$> VS.freeze part
  where
    slots = slotCount (rangeTxs blocks)

-- | @haskoin_store_spend_index@: answers a status of the C header, and
-- writes the count of the twins and the rank of the transaction that it
-- refused.
foreign import ccall safe "haskoin_store_spend_index"
  c_index :: Ptr Word64 -> Ptr Word64 -> CSize -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> CSize -> Ptr CSize -> Ptr CSize -> IO CInt

-- | @haskoin_store_spend_join@: answers a status of the C header, and
-- writes the count of the records that it placed and the spender that
-- an output had already.
foreign import ccall safe "haskoin_store_spend_join"
  c_join :: Word32 -> Ptr Word64 -> CSize -> Word32 -> Ptr Word8 -> CSize -> Ptr Word8 -> CSize -> Ptr Word8 -> Ptr CSize -> Ptr Word32 -> IO CInt
