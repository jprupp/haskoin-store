-- |
-- Module      : Haskoin.Store.Settled.Kernel.Spend
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The spend kernel in C, @cbits\/haskoin_store_spend.c@: the join of
-- step 3 of the first build, which gives each output of a range of
-- heights the transaction that spends it, and its input.
--
-- == The problem
--
-- The chain has billions of spend records and of transactions, and
-- step 3 handles each once: a transaction goes into an index by the
-- start of its id, and a record is a search in that index and a write at
-- the place of its output ("Haskoin.Store.Settled.Build.SpendJoin" has
-- the rules). Both are at places of memory that the processor cannot
-- guess, in large arrays.
--
-- == Why it is in C
--
-- A loop in Haskell over the same memory, with the same table, waits for
-- the memory at each step. The kernel works on 16 records at a
-- time and asks for the memory of all of them before it uses it, which
-- Haskell has no good way to say. With many tasks the memory of the
-- machine is the limit, not the loop. The C header has the layout of the
-- table.
--
-- == The design
--
-- 'indexTxs' fills the index of the transactions of a range, in memory
-- that the caller gives: 'slotCount' slots of 'slotSize' bytes. Then
-- 'joinSpends' takes the spend records of a packed block
-- ("Haskoin.Store.Settled.Build.Packed"), unpacks them as it goes, and
-- writes the spenders, each a t'Spender' of 8 bytes with its input, to
-- the part of the file of spenders of the range,
-- which the caller holds in memory too. It stops at the first record
-- that is wrong or names twins. 'placeSpender' places one spender, for
-- the caller that settled twins.
--
-- == The foreign calls
--
-- The calls are @safe@: the index of a range takes a while, and a task
-- that joins must not hold the other threads at a collection. So every pointer that the kernel gets is to memory that
-- the collector does not move: the C heap, and a storable vector.
module Haskoin.Store.Settled.Kernel.Spend
  ( -- * The index of the transactions
    slotSize,
    slotCount,
    indexTxs,

    -- * The join
    spendSize,
    PackedPlace,
    withPackedPlace,
    joinSpends,
    placeSpender,
    spenderAt,
  )
where

import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca, allocaBytesAligned)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (peek, peekElemOff, poke, pokeElemOff)
import Haskoin.Store.Settled.Build.SpendJoin
import Haskoin.Store.Settled.Files.Spenders (Spender (..), noSpender)
import Haskoin.Store.Settled.Scan.BuildRecord (SpendRecord)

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
spendSize = 24

-- | Fills the index of the transactions of a range.
--
-- The starts of the ids are 8 bytes for each transaction of the range,
-- in the order of the chain, and the places 8 bytes for each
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
          status <-
            c_index
              txStarts
              outputStarts
              (fromIntegral (blockCount blocks))
              ids
              places
              table
              (fromIntegral slots)
              twins
              failed
          at <- fromIntegral <$> peek failed
          case status of
            0 -> Right . fromIntegral <$> peek twins
            2 -> pure (Left (BadPlace at))
            3 -> pure (Left (TooLarge at))
            _ -> pure (Left BadLayout)

-- | A place between two records of a packed block of spend records, which
-- 'joinSpends' moves: @struct haskoin_store_spend_place@ of the C header,
-- the pointer to the next record and two numbers of 4 bytes.
newtype PackedPlace = PackedPlace (Ptr Word64)

-- | Runs an action with the place of the first record, from the pointer
-- to the records of a packed block.
withPackedPlace :: Ptr Word8 -> (PackedPlace -> IO a) -> IO a
withPackedPlace body action =
  allocaBytesAligned 16 8 $ \place -> do
    poke (castPtr place) body
    pokeElemOff place 1 0
    action (PackedPlace place)

-- | Goes through spend records and writes the number of each spender at
-- the place of the output that it spends, in the part of the file of
-- spenders of a range.
--
-- The arguments after the blocks of the range, which are those that the
-- table was filled for: the count of the transactions of the whole
-- chain, the table of 'indexTxs' and the count of its slots, the place
-- of the first record and the count of the records from there, and the part,
-- with a t'Spender' for each output of the range, whose transaction is
-- 'Haskoin.Store.Settled.Files.Spenders.noSpender' for an output that no
-- record spent yet.
--
-- Gives the count of the records that were placed, which are the first
-- ones, and the record that it stopped at, with the reason, when that is not
-- all of them: that record was not placed, and the place is after it.
joinSpends ::
  RangeBlocks -> Word32 -> Ptr Word8 -> Int -> PackedPlace -> Int -> Ptr Spender -> IO (Int, Maybe (SpendRecord, Stop))
joinSpends blocks chainTxs table slots (PackedPlace place) count part =
  VS.unsafeWith blocks.outputStarts $ \outputStarts ->
    alloca $ \done -> alloca $ \earlier -> alloca $ \stopped -> do
      status <-
        c_join
          blocks.firstHeight
          outputStarts
          (fromIntegral (blockCount blocks))
          chainTxs
          table
          (fromIntegral slots)
          place
          (fromIntegral (max 0 count))
          (castPtr part)
          done
          earlier
          stopped
      placed <- fromIntegral <$> peek done
      spender <- peek earlier
      let stop = case status of
            1 -> Twins
            2 -> Refused HeightOutside
            3 -> Refused UnknownSpender
            5 -> Refused NoOutput
            6 -> Refused (SpentTwice spender)
            -- A status that is added to the header and not here still stops
            -- the build
            _ -> Refused NoTransaction
      if status == 0 then pure (placed, Nothing) else (\spend -> (placed, Just (spend, stop))) <$> peek stopped

-- | Writes a spender at the place of an output of the part of a range,
-- by the rank of the output in the range, as the kernel does. An output
-- that has a spender keeps it: the number of its transaction is given,
-- and nothing is written.
placeSpender :: Ptr Spender -> Int -> Spender -> IO (Maybe Word32)
placeSpender part output spender =
  spenderAt part output >>= \case
    Nothing -> Nothing <$ pokeElemOff part output spender
    earlier -> pure earlier

-- | The number of the transaction that spends an output of the part of a
-- range, by the rank of the output in the range, or nothing when it has
-- none yet.
spenderAt :: Ptr Spender -> Int -> IO (Maybe Word32)
spenderAt part output = do
  earlier <- peekElemOff part output
  pure (if earlier.tx == noSpender then Nothing else Just earlier.tx)

-- | @haskoin_store_spend_index@: answers a status of the C header, and
-- writes the count of the twins and the rank of the transaction that it
-- refused.
foreign import ccall safe "haskoin_store_spend_index"
  c_index ::
    Ptr Word64 ->
    Ptr Word64 ->
    CSize ->
    Ptr Word8 ->
    Ptr Word8 ->
    Ptr Word8 ->
    CSize ->
    Ptr CSize ->
    Ptr CSize ->
    IO CInt

-- | @haskoin_store_spend_join@: answers a status of the C header, and
-- writes the count of the records that it placed and the spender that
-- an output had already.
foreign import ccall safe "haskoin_store_spend_join"
  c_join ::
    Word32 ->
    Ptr Word64 ->
    CSize ->
    Word32 ->
    Ptr Word8 ->
    CSize ->
    Ptr Word64 ->
    CSize ->
    Ptr Word8 ->
    Ptr CSize ->
    Ptr Word32 ->
    Ptr SpendRecord ->
    IO CInt
