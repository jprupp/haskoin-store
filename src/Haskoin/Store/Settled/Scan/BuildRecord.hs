-- |
-- Module      : Haskoin.Store.Settled.Scan.BuildRecord
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The records that the scan of the bootstrap writes: what the scan of a
-- block with its undo record gives, as arrays of plain records of fixed
-- size.
--
-- == The problem
--
-- The database is built from a few facts about the chain, which the
-- bootstrap must find for 1.5 billion transactions, 3.6 billion inputs
-- and 4 billion outputs:
--
-- * t'TxPlace': where each transaction is in its block, and where its
--   outputs start among those of the block.
-- * t'IdPrefix': the start of the id of each transaction, which a spend
--   names its output by.
-- * t'TxRow': the id of each transaction and where it is in the chain,
--   for the table of transactions.
-- * t'UndoOffset': where the coins that each transaction spends start in
--   the undo data of its block, so that they are a read of their own.
-- * t'SpendRecord': which output each input spends, for the spenders.
-- * t'AddressRecord': what each output pays to an address and what each
--   input spends from one, for the histories, the balances and the unspent
--   outputs.
-- * t'KeptOutput': what the unspent outputs need besides: the outputs
--   that can be spent and have no address, and the scripts with a token
--   prefix.
--
-- A value on the Haskell heap for each would cost more than the scan
-- itself. So the scanner kernel in C writes them into arrays, the later
-- steps sort and write these arrays with calls that work on a whole
-- array, and Haskell never reads one record of the billions.
--
-- == The design
--
-- Each record is the layout of a structure of
-- @cbits\/haskoin_store_scan.h@, which the C compiler checks against the
-- same numbers, and each array is a storable vector over the memory that
-- the kernel filled. Reading one record builds a value: this is for a
-- test, a request or a block of the tip.
--
-- A spend record names its spender by its number in the chain, of 4
-- bytes. The undo record of a block gives each output that the block
-- spends, with the height of the block that made it, so a block and its
-- undo record give all its records with no look at another block: the
-- files of the node are scanned in any order, on all cores.
--
-- == The bytes of a record
--
-- The rows of the transactions, the spend records and the address
-- records are sorted, by the sort kernel or by the database, by keys of
-- bytes compared as unsigned bytes ("Haskoin.Store.Settled.Kernel.Sort").
-- So the kernel writes every number of these records with its most
-- significant byte first, and puts what a record is sorted by at its
-- start:
--
-- * a t'TxRow' is the id, then the height and the position, inverted as
--   haskoin-core writes them in a @BlockRef@: the end of the key of a
--   transaction in the database, and the end of its value;
-- * a t'SpendRecord' is the height, the start of the id, the index of the
--   output, the spender and its input: its first 12 bytes sort the spends
--   of a range of heights by block, then by id;
-- * a t'AddressRecord' is the key of the address, then the inverted number
--   of the transaction: its first 16 bytes sort the history of each
--   address, the newest first.
--
-- A t'KeptOutput' is not sorted, and has the same order of bytes.
--
-- The first 4 bytes of a record name its bucket: the height of a spend
-- record, and the start of the key of an address record
-- ("Haskoin.Store.Settled.Kernel.Route"). A pass over billions of
-- records that only turned their bytes is what this layout saves.
--
-- A t'TxPlace' and a t'UndoOffset' are not sorted: they are read back by
-- the number of their transaction, with their numbers least significant
-- byte first, as the node writes its own.
--
-- "Haskoin.Store.Settled.Kernel.ScanRecords" is the scan that fills the
-- arrays, and @scanRecords@ of @Haskoin.Store.Settled.Scan.Reference@, of
-- the tests, the slow function that says what is right. Both answer with
-- t'BlockRecords', and a test compares them with @==@.
module Haskoin.Store.Settled.Scan.BuildRecord
  ( -- * The records of a transaction
    TxPlace (..),
    IdPrefix (..),
    idPrefixSize,
    TxRow (..),
    UndoOffset (..),

    -- * The records of an input or an output
    SpendRecord (..),
    AddressRecord (..),
    KeptOutput (..),

    -- * The scan of a block
    BlockResult (..),
    BlockRecords (..),
  )
where

import Control.Monad (forM_)
import Data.Bits (Bits, complement, shiftL, shiftR, (.|.))
import Data.ByteString.Short (ShortByteString, fromShort, toShort)
import Data.ByteString.Short qualified as SBS
import Data.Maybe (fromMaybe)
import Data.String (IsString (..))
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.Settled.Scan.Record (peekHash, pokeHash)
import Haskoin.Transaction.Common (TxHash)
import Haskoin.Util (decodeHex, encodeHex)

-- | The place of a transaction, for a flat file read back by the number
-- of the transaction. @struct haskoin_store_scan_tx_place@, 8 bytes: two
-- numbers of 4 bytes, each with its least significant byte first.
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
  fromString hex =
    IdPrefix (toShort (fromMaybe (error ("not the hex of the start of an id: " <> hex)) (decodeHex (fromString hex))))

instance Storable IdPrefix where
  sizeOf _ = idPrefixSize
  alignment _ = 1
  peek p = IdPrefix <$> peekBytes p 0 idPrefixSize
  poke p (IdPrefix bytes) = pokeBytes p 0 idPrefixSize bytes

-- | Bytes of the start of an id that a record keeps.
idPrefixSize :: Int
idPrefixSize = 8

-- | A transaction and where it is in the chain.
-- @struct haskoin_store_scan_tx_row@, 40 bytes: the id, then the height of
-- its block and its position there, each as 0xffffffff less the number,
-- most significant byte first.
--
-- The inverted numbers are the bytes that haskoin-core writes for them in
-- a @BlockRef@ (@Haskoin.Store.Data@), after its tag: the record is the
-- end of the key of the transaction in the database, the id, and the end
-- of its value, as they are, and the newest transactions sort first. The
-- value here holds the numbers themselves.
data TxRow = TxRow
  { -- | the id, in the byte order of the hash
    txid :: !TxHash,
    -- | the height of its block
    height :: !BlockHeight,
    -- | its position in its block, from 0 for the coinbase
    position :: !Word32
  }
  deriving (Eq, Show)

instance Storable TxRow where
  sizeOf _ = 40
  alignment _ = 1
  peek p = do
    txid <- peekHash (castPtr p)
    height <- complement <$> peekNumber MostFirst p 32 4
    position <- complement <$> peekNumber MostFirst p 36 4
    pure TxRow {txid, height, position}
  poke p row = do
    pokeHash (castPtr p) row.txid
    pokeNumber MostFirst p 32 4 (complement row.height)
    pokeNumber MostFirst p 36 4 (complement row.position)

-- | Where the coins that a transaction spends start in the undo data of
-- its block: the offset of the compact size that counts them.
-- @struct haskoin_store_scan_undo_offset@, 4 bytes, the least significant
-- first.
--
-- The coinbase spends nothing, and its list ends where it starts: its
-- offset is the one of the list of the second transaction, or the size of
-- the undo data in a block of a coinbase only, or 0 in a block with no
-- undo record. These are the offsets of
-- 'Haskoin.Store.NodeFiles.undoListOffsets', with the one of the coinbase
-- as 'Haskoin.Store.Database.Places.blockTxPlaces' gives it.
newtype UndoOffset = UndoOffset Word32
  deriving (Eq, Show)

instance Storable UndoOffset where
  sizeOf _ = 4
  alignment _ = 1
  peek p = UndoOffset <$> peekNumber LeastFirst p 0 4
  poke p (UndoOffset offset) = pokeNumber LeastFirst p 0 4 offset

-- | An input that spends an output: which output, and who spends it.
-- @struct haskoin_store_scan_spend@, 24 bytes: the height, the start of
-- the id, the index of the output, the spender and its input, each number
-- with its most significant byte first. The input of a coinbase spends
-- nothing and has no record.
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
    spender :: !Word32,
    -- | the index of the input in its transaction
    input :: !Word32
  }
  deriving (Eq, Show)

instance Storable SpendRecord where
  sizeOf _ = 24
  alignment _ = 1
  peek p = do
    height <- peekNumber MostFirst p 0 4
    txid <- peek (p `plusPtr` 4)
    output <- peekNumber MostFirst p 12 4
    spender <- peekNumber MostFirst p 16 4
    input <- peekNumber MostFirst p 20 4
    pure SpendRecord {txid, height, output, spender, input}
  poke p spend = do
    pokeNumber MostFirst p 0 4 spend.height
    poke (p `plusPtr` 4) spend.txid
    pokeNumber MostFirst p 12 4 spend.output
    pokeNumber MostFirst p 16 4 spend.spender
    pokeNumber MostFirst p 20 4 spend.input

-- | What a transaction pays to an address with one output, or spends from
-- it with one input. @struct haskoin_store_scan_address@, 28 bytes: the key
-- of the address, the number of the transaction inverted, the amount, and
-- the position of the output, each number with its most significant byte
-- first. So the records sort by address, the newest transaction first.
data AddressRecord = AddressRecord
  { -- | the 12 bytes of the key of the address in the database
    -- ('Haskoin.Store.Settled.Kernel.ScanRecords.scriptKey')
    key :: !ShortByteString,
    -- | the number of the transaction that pays or spends
    tx :: !Word32,
    -- | the amount of the output in satoshis
    amount :: !Word64,
    -- | For an output, its position among the outputs of its block: the
    -- count of the outputs of the transactions before, plus its index in
    -- its transaction. 'Nothing' for an input.
    output :: !(Maybe Word32)
  }
  deriving (Eq, Show)

instance Storable AddressRecord where
  sizeOf _ = 28
  alignment _ = 1
  peek p = do
    key <- peekBytes p 0 12
    tx <- complement <$> peekNumber MostFirst p 12 4
    amount <- peekNumber MostFirst p 16 8
    output <- peekNumber MostFirst p 24 4
    pure AddressRecord {key, tx, amount, output = if output == maxBound then Nothing else Just output}
  poke p record = do
    pokeBytes p 0 12 record.key
    pokeNumber MostFirst p 12 4 (complement record.tx)
    pokeNumber MostFirst p 16 8 record.amount
    pokeNumber MostFirst p 24 4 (fromMaybe maxBound record.output)

-- | An output that the unspent outputs of the database need more of than
-- its address record says. @struct haskoin_store_scan_kept@, 28 bytes: the
-- fields in their order, each number with its most significant byte first.
--
-- Either the output has no address and can be spent: it counts among the
-- unspent outputs of the node, and in no table. Or it has an address and a
-- token prefix (Bitcoin Cash): its script cannot be made again from the
-- address.
data KeptOutput = KeptOutput
  { height :: !BlockHeight,
    -- | the position of the transaction in its block
    position :: !Word32,
    -- | the amount of the output in satoshis
    amount :: !Word64,
    -- | the position of the output among the outputs of its block, as in an
    -- t'AddressRecord'
    output :: !Word32,
    -- | Where the script starts in the block, with its token prefix, and
    -- its bytes: both 0 for an output with no address.
    scriptOffset :: !Word32,
    scriptSize :: !Word32
  }
  deriving (Eq, Show)

instance Storable KeptOutput where
  sizeOf _ = 28
  alignment _ = 1
  peek p = do
    height <- peekNumber MostFirst p 0 4
    position <- peekNumber MostFirst p 4 4
    amount <- peekNumber MostFirst p 8 8
    output <- peekNumber MostFirst p 16 4
    scriptOffset <- peekNumber MostFirst p 20 4
    scriptSize <- peekNumber MostFirst p 24 4
    pure KeptOutput {height, position, amount, output, scriptOffset, scriptSize}
  poke p kept = do
    pokeNumber MostFirst p 0 4 kept.height
    pokeNumber MostFirst p 4 4 kept.position
    pokeNumber MostFirst p 8 8 kept.amount
    pokeNumber MostFirst p 16 4 kept.output
    pokeNumber MostFirst p 20 4 kept.scriptOffset
    pokeNumber MostFirst p 24 4 kept.scriptSize

-- | Which byte of a number comes first in a record.
data ByteOrder
  = -- | the order of the node's files and of the flat files of the index
    LeastFirst
  | -- | the order that a sort by bytes sorts as numbers
    MostFirst

-- | The number in this count of bytes at a place of a record. It is read
-- byte by byte, so the byte order of the processor does not matter.
peekNumber :: (Bits n, Num n) => ByteOrder -> Ptr a -> Int -> Int -> IO n
peekNumber order p at width = go 0 0
  where
    go rank !number
      | rank == width = pure number
      | otherwise = do
          byte <- peekByteOff p (placeOf order at width rank) :: IO Word8
          go (rank + 1) (number `shiftL` 8 .|. fromIntegral byte)
{-# INLINE peekNumber #-}

-- | Writes a number in this count of bytes at a place of a record.
pokeNumber :: (Bits n, Integral n) => ByteOrder -> Ptr a -> Int -> Int -> n -> IO ()
pokeNumber order p at width number =
  forM_ [0 .. width - 1] $ \rank ->
    pokeByteOff p (placeOf order at width rank) (fromIntegral (number `shiftR` (8 * (width - 1 - rank))) :: Word8)

-- | The place of the byte of a number of this rank, where 0 is its most
-- significant byte.
placeOf :: ByteOrder -> Int -> Int -> Int -> Int
placeOf order at width rank = case order of
  MostFirst -> at + rank
  LeastFirst -> at + width - 1 - rank
{-# INLINE placeOf #-}

-- | This count of bytes at a place of a record.
peekBytes :: Ptr a -> Int -> Int -> IO ShortByteString
peekBytes p at size = SBS.packCStringLen (p `plusPtr` at, size)

-- | Writes bytes at a place of a record: this count, and never more.
-- Bytes that are fewer leave the rest of the place as it was.
pokeBytes :: Ptr a -> Int -> Int -> ShortByteString -> IO ()
pokeBytes p at size bytes =
  SBS.useAsCStringLen bytes $ \(source, given) -> copyBytes (p `plusPtr` at) source (min size given)

-- | The totals of the scan of one block with its undo record: what the
-- table of blocks of the database keeps of it, and the counts of its
-- records.
--
-- It has no merkle root: the scan compared the root of the ids with the
-- one of the header of the map of the chain, and refused the block when
-- they differ.
data BlockResult = BlockResult
  { -- | the sum of the amounts of the outputs, in satoshis
    amount :: !Word64,
    -- | The sum of the amounts of the outputs of the coinbase, in
    -- satoshis: the rest of the amount is what the other transactions pay.
    coinbaseAmount :: !Word64,
    -- | The sum of the fees of the transactions but the coinbase, in
    -- satoshis: for each, the amounts of the outputs that it spends less
    -- the amounts of its outputs.
    fees :: !Word64,
    -- | The size of the block in bytes without the witness data. The
    -- weight of the block is three times this, plus its size.
    baseSize :: !Int,
    -- | the transactions, which is the count of the records of the block
    -- in each array of the transactions
    txCount :: !Int,
    -- | the transactions that have a witness (BIP 144)
    witnessTxCount :: !Int,
    -- | the inputs of all the transactions, those of the coinbase too
    inputCount :: !Int,
    outputCount :: !Int,
    -- | The t'SpendRecord' of the block: one for each input but those of
    -- its first transaction, which has one input in a block of a chain.
    spendCount :: !Int,
    -- | the t'AddressRecord' of the block
    addressCount :: !Int,
    -- | the t'KeptOutput' of the block
    keptCount :: !Int
  }
  deriving (Eq, Show)

-- | The totals of a block as the first build keeps them in a file until
-- it writes the table of blocks: 56 bytes, each number with its least
-- significant byte first. The amount, the amount of the coinbase and the
-- fees are 8 bytes each, at bytes 0, 8 and 16, and the 8 counts follow
-- in the order of the fields, 4 bytes each. A count that does not fit in
-- 4 bytes cannot be: a block has fewer than 2^32 bytes.
instance Storable BlockResult where
  sizeOf _ = 56
  alignment _ = 1
  peek p = do
    amount <- peekNumber LeastFirst p 0 8
    coinbaseAmount <- peekNumber LeastFirst p 8 8
    fees <- peekNumber LeastFirst p 16 8
    baseSize <- peekNumber LeastFirst p 24 4
    txCount <- peekNumber LeastFirst p 28 4
    witnessTxCount <- peekNumber LeastFirst p 32 4
    inputCount <- peekNumber LeastFirst p 36 4
    outputCount <- peekNumber LeastFirst p 40 4
    spendCount <- peekNumber LeastFirst p 44 4
    addressCount <- peekNumber LeastFirst p 48 4
    keptCount <- peekNumber LeastFirst p 52 4
    pure
      BlockResult
        { amount,
          coinbaseAmount,
          fees,
          baseSize,
          txCount,
          witnessTxCount,
          inputCount,
          outputCount,
          spendCount,
          addressCount,
          keptCount
        }
  poke p totals = do
    pokeNumber LeastFirst p 0 8 totals.amount
    pokeNumber LeastFirst p 8 8 totals.coinbaseAmount
    pokeNumber LeastFirst p 16 8 totals.fees
    forM_ (zip [24, 28 ..] counts) $ \(at, count) ->
      pokeNumber LeastFirst p at 4 count
    where
      counts =
        [ totals.baseSize,
          totals.txCount,
          totals.witnessTxCount,
          totals.inputCount,
          totals.outputCount,
          totals.spendCount,
          totals.addressCount,
          totals.keptCount
        ]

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
    -- | one for each transaction, in the order of the block
    txs :: !(VS.Vector TxRow),
    -- | one for each transaction, in the order of the block
    undoOffsets :: !(VS.Vector UndoOffset),
    -- | one for each input but the one of the coinbase
    spends :: !(VS.Vector SpendRecord),
    -- | one for each output that has an address, and for each input that
    -- spends one
    addresses :: !(VS.Vector AddressRecord),
    -- | the outputs that the scan keeps for the unspent outputs
    kept :: !(VS.Vector KeptOutput)
  }
  deriving (Eq, Show)
