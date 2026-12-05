{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Scan.BuildRecord
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The records that step 2 of the first build writes: what the scan of a
-- block with its undo record gives, as arrays of plain records of fixed
-- size.
--
-- == The problem
--
-- The index is built from five facts about the chain, which the first
-- build must find for 1.5 billion transactions, 3.6 billion inputs and 4
-- billion outputs:
--
-- * t'TxPlace': where each transaction is in its block, and where its
--   outputs start among those of the block. For the file of transactions.
-- * t'IdPrefix': the start of the id of each transaction. For the file
--   that finds a transaction by its id.
-- * t'SpendRecord': which output each input spends. For the file of
--   spenders.
-- * t'FundingRecord' and t'HistoryRecord': which outputs pay to each
--   address, and which transactions spend from it. For the address file.
--
-- A value on the Haskell heap for each would cost more than the scan
-- itself. So the scanner kernel in C writes them into arrays, the later
-- steps sort and write these arrays with calls that work on a whole
-- array, and Haskell never reads one record of the 11 billion.
--
-- == The design
--
-- Each record is the layout of a structure of
-- @cbits\/haskoin_store_scan.h@, which the C compiler checks against the
-- same numbers, and each array is a storable vector over the memory that
-- the kernel filled. Reading one record builds a value: this is for a
-- test, a request or a block of the tip.
--
-- A record names a transaction by its number in the chain, of 4 bytes,
-- and never by its id. The undo record of a block gives each output that
-- the block spends, with the height of the block that made it, so a
-- block and its undo record give all its records with no look at another
-- block: the files of the node are scanned in any order, on all cores.
--
-- == The bytes of a record
--
-- A spend, a funding and a history record go to bucket files, and the
-- sort kernel sorts each bucket by a key of bytes, compared as unsigned
-- bytes ("Haskoin.Store.Settled.Kernel.Sort"). So the kernel writes every
-- number of these three records with its most significant byte first,
-- and puts what a record is sorted by at its start:
--
-- * a t'SpendRecord' is the height, the start of the id, the index of the
--   output and the spender: its first 12 bytes sort the spends of a range
--   of heights by block, then by id;
-- * a t'FundingRecord' is the address key, the transaction, the position
--   of the output and the amount: its first 20 bytes sort the outputs of
--   an address in the order of the chain;
-- * a t'HistoryRecord' is the first 16 bytes of a funding record, so one
--   sort by key and transaction serves both.
--
-- The first 4 bytes of each are the number that names its bucket: the
-- height, or the start of the address key
-- ("Haskoin.Store.Settled.Kernel.Route"). A pass over 11 billion records that
-- only turned their bytes is what this layout saves.
--
-- A t'TxPlace' is not sorted: it is the record of the file of
-- transactions, with its numbers least significant byte first, as the
-- node writes its own.
--
-- A record is not a format of the index. The modules of the settled files
-- choose what they keep of it.
--
-- "Haskoin.Store.Settled.Kernel.ScanRecords" is the scan that fills the arrays,
-- and 'Haskoin.Store.Settled.Scan.Reference.scanRecords' the slow function that
-- says what is right. Both answer with t'BlockRecords', and a test
-- compares them with @==@.
module Haskoin.Store.Settled.Scan.BuildRecord
  ( -- * The records
    TxPlace (..),
    IdPrefix (..),
    idPrefixSize,
    SpendRecord (..),
    FundingRecord (..),
    digestRestSize,
    HistoryRecord (..),

    -- * The scan of a block
    BlockResult (..),
    BlockRecords (..),
  )
where

import Control.Monad (forM_)
import Data.Bits (Bits, shiftL, shiftR, (.|.))
import Data.ByteString.Short (ShortByteString, fromShort, toShort)
import Data.ByteString.Short qualified as SBS
import Data.Maybe (fromMaybe)
import Data.String (IsString (..))
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, plusPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Util (decodeHex, encodeHex)

-- | The place of a transaction: the record of the file of transactions of
-- the index. @struct haskoin_store_scan_tx_place@, 8 bytes: two numbers
-- of 4 bytes, each with its least significant byte first.
data TxPlace = TxPlace
  { -- | the offset of the first byte of the transaction in its block
    offset :: !Word32,
    -- | The position of its first output among the outputs of its block:
    -- the count of the outputs of the transactions before it.
    firstOutput :: !Word32
  }
  deriving (Eq, Show)

instance Storable TxPlace where
  sizeOf _ = 8
  alignment _ = 1
  peek p = TxPlace <$> peekNumber LeastFirst p 0 4 <*> peekNumber LeastFirst p 4 4
  poke p place = pokeNumber LeastFirst p 0 4 place.offset >> pokeNumber LeastFirst p 4 4 place.firstOutput

-- | The first 8 bytes of the id of a transaction, in the byte order of
-- the hash, which is the order of an outpoint: the id as the node prints
-- it ends with these bytes, reversed. @struct haskoin_store_scan_tx_id@.
--
-- Two transactions can share them. Whoever finds a transaction by its
-- prefix reads the transaction and compares the whole id.
--
-- It shows and reads as the hex of its bytes. A literal that is not hex
-- is a mistake in the program and stops it.
newtype IdPrefix = IdPrefix ShortByteString
  deriving (Eq, Ord)

-- | The hex of the 8 bytes, in quotes.
instance Show IdPrefix where
  showsPrec _ (IdPrefix bytes) = shows (encodeHex (fromShort bytes))

-- | From the hex of the 8 bytes.
instance IsString IdPrefix where
  fromString hex = IdPrefix (toShort (fromMaybe (error ("not the hex of the start of an id: " <> hex)) (decodeHex (fromString hex))))

instance Storable IdPrefix where
  sizeOf _ = idPrefixSize
  alignment _ = 1
  peek p = IdPrefix <$> peekBytes p 0 idPrefixSize
  poke p (IdPrefix bytes) = pokeBytes p 0 idPrefixSize bytes

-- | Bytes of the start of an id that a record keeps.
idPrefixSize :: Int
idPrefixSize = 8

-- | An input that spends an output: which output, and who spends it.
-- @struct haskoin_store_scan_spend@, 20 bytes: the height, the start of
-- the id, the index of the output and the spender, each number with its
-- most significant byte first. The input of a coinbase spends nothing and
-- has no record.
--
-- The output is named by the start of the id of the transaction that made
-- it, as the input has it, and by the height of the block of that
-- transaction, which the undo data gives. Step 3 of the first build finds
-- the number of the output from both, with the ids of a few blocks in
-- memory, and with no search in the ids of the whole chain.
data SpendRecord = SpendRecord
  { -- | the start of the id of the transaction that made the output
    txid :: !IdPrefix,
    -- | The height of the block that made the output: above 0, and at
    -- most the height of the block of the input.
    height :: !BlockHeight,
    -- | the index of the output in the transaction that made it
    output :: !Word32,
    -- | the number of the transaction of the input
    spender :: !Word32
  }
  deriving (Eq, Show)

instance Storable SpendRecord where
  sizeOf _ = 20
  alignment _ = 1
  peek p = do
    height <- peekNumber MostFirst p 0 4
    txid <- peek (p `plusPtr` 4)
    output <- peekNumber MostFirst p 12 4
    spender <- peekNumber MostFirst p 16 4
    pure SpendRecord {txid, height, output, spender}
  poke p spend = do
    pokeNumber MostFirst p 0 4 spend.height
    poke (p `plusPtr` 4) spend.txid
    pokeNumber MostFirst p 12 4 spend.output
    pokeNumber MostFirst p 16 4 spend.spender

-- | An output that pays to an address. @struct
-- haskoin_store_scan_funding@, 48 bytes: the address key, then the
-- transaction, the position and the amount, each number with its most
-- significant byte first, then the rest of the SHA-256 of the script of
-- the address. Step 4 compares the rests of the records of a key: two
-- scripts that share a key make it a key of the exact path
-- ("Haskoin.Store.Settled.Files.Manifest", "The keys of the exact path").
data FundingRecord = FundingRecord
  { key :: !AddressKey,
    -- | the number of the transaction of the output
    tx :: !Word32,
    -- | The position of the output among the outputs of its block: the
    -- count of the outputs of the transactions before, plus its index in
    -- its transaction. With the number of the first output of the block,
    -- which the table of blocks holds, it gives the number of the output
    -- in the chain with no read of the file of transactions. The index of
    -- the output is this position less the one of the first output of its
    -- transaction, which its t'TxPlace' holds.
    position :: !Word32,
    -- | the amount, in satoshis
    amount :: !Word64,
    -- | bytes 12 to 31 of the SHA-256 of the script of the address, after
    -- those of the key: 'digestRestSize' bytes
    rest :: !ShortByteString
  }
  deriving (Eq, Show)

-- | Bytes of the rest of the SHA-256 of a script, after its address key.
digestRestSize :: Int
digestRestSize = 20

instance Storable FundingRecord where
  sizeOf _ = 48
  alignment _ = 1
  peek p =
    FundingRecord
      <$> peekKey p
      <*> peekNumber MostFirst p 12 4
      <*> peekNumber MostFirst p 16 4
      <*> peekNumber MostFirst p 20 8
      <*> peekBytes p 28 digestRestSize
  poke p funding = do
    pokeKey p funding.key
    pokeNumber MostFirst p 12 4 funding.tx
    pokeNumber MostFirst p 16 4 funding.position
    pokeNumber MostFirst p 20 8 funding.amount
    pokeBytes p 28 digestRestSize funding.rest

-- | A transaction that spends an output of an address. @struct
-- haskoin_store_scan_history@, 16 bytes: the address key, then the
-- transaction with its most significant byte first. An address that a
-- transaction spends from with several inputs has one record for each
-- input: the step that writes the history of an address keeps one.
--
-- A transaction that pays to an address is in its history too, and has
-- no record of this kind: its t'FundingRecord' says so.
data HistoryRecord = HistoryRecord
  { key :: !AddressKey,
    -- | the number of the transaction of the input
    tx :: !Word32
  }
  deriving (Eq, Show)

instance Storable HistoryRecord where
  sizeOf _ = 16
  alignment _ = 1
  peek p = HistoryRecord <$> peekKey p <*> peekNumber MostFirst p 12 4
  poke p history = pokeKey p history.key >> pokeNumber MostFirst p 12 4 history.tx

-- | Which byte of a number comes first in a record.
data ByteOrder
  = -- | the order of the node's files and of the flat files of the index
    LeastFirst
  | -- | the order that a sort by bytes sorts as numbers
    MostFirst

-- | The number in this count of bytes at a place of a record. It is read
-- byte by byte, so the byte order of the processor does not matter.
peekNumber :: (Bits n, Num n) => ByteOrder -> Ptr a -> Int -> Int -> IO n
peekNumber order p at width = foldl' (\number byte -> number `shiftL` 8 .|. fromIntegral (byte :: Word8)) 0 <$> mapM (peekByteOff p) (mostFirst order at width)

-- | Writes a number in this count of bytes at a place of a record.
pokeNumber :: (Bits n, Integral n) => ByteOrder -> Ptr a -> Int -> Int -> n -> IO ()
pokeNumber order p at width number =
  forM_ (zip (mostFirst order at width) [width - 1, width - 2 ..]) $ \(place, rank) ->
    pokeByteOff p place (fromIntegral (number `shiftR` (8 * rank)) :: Word8)

-- | The places of the bytes of a number, from its most significant byte
-- to its least.
mostFirst :: ByteOrder -> Int -> Int -> [Int]
mostFirst order at width = case order of
  MostFirst -> [at .. at + width - 1]
  LeastFirst -> [at + width - 1, at + width - 2 .. at]

-- | The address key at the start of a record.
peekKey :: Ptr a -> IO AddressKey
peekKey p = AddressKey <$> peekBytes p 0 addressKeySize

-- | Writes the address key at the start of a record.
pokeKey :: Ptr a -> AddressKey -> IO ()
pokeKey p (AddressKey bytes) = pokeBytes p 0 addressKeySize bytes

-- | This count of bytes at a place of a record.
peekBytes :: Ptr a -> Int -> Int -> IO ShortByteString
peekBytes p at size = SBS.packCStringLen (p `plusPtr` at, size)

-- | Writes bytes at a place of a record: this count, and never more.
-- Bytes that are fewer leave the rest of the place as it was.
pokeBytes :: Ptr a -> Int -> Int -> ShortByteString -> IO ()
pokeBytes p at size bytes = SBS.useAsCStringLen bytes $ \(source, given) -> copyBytes (p `plusPtr` at) source (min size given)

-- | The totals of the scan of one block with its undo record: what the
-- table of blocks of the index keeps of it, and the counts of its
-- records.
--
-- It has no merkle root: the scan compared the root of the ids with the
-- one of the header of the map of the chain, and refused the block when
-- they differ.
data BlockResult = BlockResult
  { -- | the sum of the amounts of the outputs, in satoshis
    amount :: !Word64,
    -- | The sum of the fees of the transactions but the coinbase, in
    -- satoshis: for each, the amounts of the outputs that it spends less
    -- the amounts of its outputs.
    fees :: !Word64,
    -- | The size of the block in bytes without the witness data. The
    -- weight of the block is three times this, plus its size.
    baseSize :: !Int,
    -- | the transactions, which is the count of the t'TxPlace' and of the
    -- t'IdPrefix' of the block
    txCount :: !Int,
    -- | the transactions that have a witness (BIP 144)
    witnessTxCount :: !Int,
    -- | the inputs of all the transactions, those of the coinbase too
    inputCount :: !Int,
    outputCount :: !Int,
    -- | The t'SpendRecord' of the block: one for each input but those of
    -- its first transaction, which has one input in a block of a chain.
    spendCount :: !Int,
    -- | the t'FundingRecord' of the block
    fundingCount :: !Int,
    -- | the t'HistoryRecord' of the block
    historyCount :: !Int
  }
  deriving (Eq, Show)

-- | The totals of a block as the first build keeps them in a file until
-- it writes the table of blocks: 48 bytes, each number with its least
-- significant byte first. The amount and the fees are 8 bytes each, at
-- bytes 0 and 8, and the 8 counts follow in the order of the fields, 4
-- bytes each. A count that does not fit in 4 bytes cannot be: a block
-- has fewer than 2^32 bytes.
instance Storable BlockResult where
  sizeOf _ = 48
  alignment _ = 1
  peek p = do
    amount <- peekNumber LeastFirst p 0 8
    fees <- peekNumber LeastFirst p 8 8
    [baseSize, txCount, witnessTxCount, inputCount, outputCount, spendCount, fundingCount, historyCount] <-
      mapM (\at -> fromIntegral <$> (peekNumber LeastFirst p at 4 :: IO Word32)) [16, 20 .. 44]
    pure BlockResult {amount, fees, baseSize, txCount, witnessTxCount, inputCount, outputCount, spendCount, fundingCount, historyCount}
  poke p totals = do
    pokeNumber LeastFirst p 0 8 totals.amount
    pokeNumber LeastFirst p 8 8 totals.fees
    forM_ (zip [16, 20 ..] [totals.baseSize, totals.txCount, totals.witnessTxCount, totals.inputCount, totals.outputCount, totals.spendCount, totals.fundingCount, totals.historyCount]) $ \(at, count) ->
      pokeNumber LeastFirst p at 4 count

-- | What the scan of one block with its undo record gives: its totals and
-- its records. The records of each array are in the order of the
-- transactions, then of their inputs or outputs.
--
-- After a scan by the kernel, the arrays can be parts of the memory of
-- the records of many blocks: see
-- 'Haskoin.Store.Settled.Kernel.ScanRecords.batchBlocks'.
data BlockRecords = BlockRecords
  { totals :: !BlockResult,
    -- | one for each transaction, in the order of the block
    txPlaces :: !(VS.Vector TxPlace),
    -- | one for each transaction, in the order of the block
    txIds :: !(VS.Vector IdPrefix),
    -- | one for each input but the one of the coinbase
    spends :: !(VS.Vector SpendRecord),
    -- | one for each output that has an address
    fundings :: !(VS.Vector FundingRecord),
    -- | one for each input, but the one of the coinbase, that spends an
    -- output that has an address
    histories :: !(VS.Vector HistoryRecord)
  }
  deriving (Eq, Show)
