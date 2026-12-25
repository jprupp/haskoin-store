{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.Database.Records
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The bytes of every record of the sediment folder of the store, and how
-- the records of a sorted run combine. The tables are listed in
-- "Haskoin.Store.Database.Schema".
--
-- = The problem
--
-- The store keeps its chain data in a sediment folder: flat files written
-- once, and sorted runs whose records for one key combine (a balance and
-- the differences of a block add up). The library knows sizes and bytes
-- only. The store says what the bytes mean, and how two records of one
-- key become one.
--
-- = The records
--
-- * __Arrays__ (@blocks@, @txs@) and __slots__ (@spenders@): records
--   of a fixed size, numbers most significant byte first, as the stamp
--   of a slot must be (the sediment library reads stamps most significant
--   byte first).
-- * __Index__ @txids@: the payload is a tx number, 4 bytes.
-- * __Runs__ (@addresses@, @coins@, @tokens@): keys of a fixed size,
--   numbers most significant byte first, so that the bytes sort as the
--   numbers do. @~x@ is @x@ with every bit inverted, so that newer sorts
--   first. Only the output index of a coin or of an output of a category
--   is least significant byte first, to keep the order of the pool.
--
-- A tx number is the count of transactions before a transaction in the
-- main chain. An output number is the same for outputs.
--
-- = The address key
--
-- An address is named by 12 bytes in every key: the first 12 bytes of a
-- keyed hash of its bytes ('addressKey'). The folder holds the key of the
-- hash, so a person cannot choose addresses that collide. The one
-- exception is the key of a holder of a category in @tokens@, which holds
-- the 'addressBytes' themselves, because the API lists the holders in the
-- order of those bytes.
--
-- = Combine
--
-- The library joins the records of one key, older and newer, with the
-- @combine@ function of the run: 'combineAddresses', 'combineCoins',
-- 'combineTokens'. Each is associative. An empty result means the key is
-- gone:
--
-- * A balance and a token balance add up, each number modulo 2^64, the
--   amount of tokens received stopping at 2^64 - 1. An empty record adds
--   nothing. A balance of all zeros stays; the import never writes one
--   (it counts a transaction).
-- * A history row puts the newer entries in front of the older ones. If the last entry of the newer record and the
--   first of the older are of the same number, they become one entry
--   ('plusEntry'), as the writer of a batch does.
-- * Every other record: the newer wins, and an empty newer deletes.
--
-- A record that does not decode in a combine is an error: the folder is
-- not what the store wrote.
module Haskoin.Store.Database.Records
  ( -- * Numbers in few bytes
    vlq,
    pokeVlq,
    Number (..),
    vlqAt,

    -- * The address key
    AddressKey,
    addressKeyBytes,
    addressKeyFrom,
    addressKeySize,
    addressBytes,
    addressKey,

    -- * Blocks
    BlockRecord (..),
    blockRecordSize,
    encodeBlockRecord,
    decodeBlockRecord,
    word64At,
    recordHead,

    -- * Transactions
    TxRecord (..),
    txRecordSize,
    txPlaceSize,
    encodeTxRecord,
    decodeTxRecord,
    encodeTxId,
    txidKey,
    txidKeyOfIndex,
    pokeTxidKey,
    decodeTxId,
    txNumber32,
    encodeTxNumber,
    decodeTxNumber,
    encodeSpender,
    decodeSpender,

    -- * Keys of the run @addresses@
    balanceKey,
    rowKey,
    AddressesKey (..),
    decodeAddressesKey,

    -- * Keys of the run @coins@
    coinKey,
    coinPrefix,
    decodeCoinKey,
    coinOrder,

    -- * Keys of the run @tokens@
    TokensKey (..),
    tokensKey,
    tokensKeyLength,
    decodeTokensKey,
    tokBalPrefix,
    holderPrefix,
    catTxPrefix,
    catOutPrefix,

    -- * Values of the runs
    encodeBalance,
    pokeBalance,
    decodeBalance,
    encodeCoin,
    decodeCoin,
    encodeTokBal,
    decodeTokBal,
    catTxMarker,
    encodeOutVal,
    decodeOutVal,

    -- * Combine
    combineAddresses,
    combineCoins,
    combineTokens,

    -- * History entries
    Entry (..),
    entryOf,
    plusEntry,
    spanOf,
    encodeEntries,
    putEntries,
    pokeEntry,
    decodeEntries,
    newestEntries,
    rowNumbers,
    newerBytes,
    countEntries,

    -- * Balances
    BalVal (..),
    defaultBalVal,
    valToBalance,
    balanceToVal,
    addBalVal,
    TokBalVal (..),
    defaultTokBalVal,
    addTokBalVal,
    addReceived,
    OutVal (..),
  )
where

import Control.Applicative ((<|>))
import Control.DeepSeq (NFData)
import Control.Monad (forM_, void)
import Control.Monad.ST (runST)
import Data.Bits
  ( complement,
    countLeadingZeros,
    shiftL,
    shiftR,
    (.&.),
    (.|.),
  )
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe qualified as BU
import Data.Bytewise
  ( Put,
    Serial (..),
    decode,
    encode,
    getBE,
    getBytes,
    putBE,
    putByteString,
    putLE,
    putWith,
    runGet,
    runPut,
  )
import Data.Hashable (Hashable)
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as VUM
import Data.Word (Word32, Word64, Word8, byteSwap64)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import GHC.ByteOrder (ByteOrder (..), targetByteOrder)
import GHC.Generics (Generic)
import Haskoin
  ( Address,
    BlockHash,
    BlockHeader,
    BlockHeight,
    KnownNetwork,
    Satoshi (..),
    TxHash,
    addressToScriptBS,
    getLengthBytes,
    putLengthBytes,
  )
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Data (Balance (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.Settled.Files.Spenders (Spender (..), spenderSize)
import System.IO.Unsafe (unsafeDupablePerformIO)

-------------------------------------------------------------------------------
-- Numbers in few bytes
-------------------------------------------------------------------------------

-- | A number in as few bytes as it needs: groups of 7 bits, the most
-- significant first, each in a byte whose high bit is set but in the
-- last. The variable-length quantity of MIDI files, as @Sediment.Vlq@ has
-- it: 127 is @7f@, 128 is @8100@, 300 is @822c@. One to ten bytes.
vlq :: Word64 -> ByteString
vlq n = BS.pack (go (vlqSize n - 1))
  where
    go :: Int -> [Word8]
    go 0 = [vlqGroup n 0]
    go rank = (0x80 .|. vlqGroup n rank) : go (rank - 1)

-- | Bytes of a number as 'vlq' writes it.
vlqSize :: Word64 -> Int
vlqSize n = (70 - countLeadingZeros (n .|. 1)) `div` 7

-- | The 7 bits of a number of a rank, 0 the least significant.
vlqGroup :: Word64 -> Int -> Word8
vlqGroup n rank = fromIntegral ((n `shiftR` (7 * rank)) .&. 0x7f)

-- | Writes a number as 'vlq' does, at a place with room for ten bytes;
-- the place after it.
pokeVlq :: Word64 -> Ptr Word8 -> IO (Ptr Word8)
pokeVlq n = go (vlqSize n - 1)
  where
    go !rank !at
      | rank == 0 = at `plusPtr` 1 <$ pokeByteOff at 0 (vlqGroup n 0)
      | otherwise = pokeByteOff at 0 (0x80 .|. vlqGroup n rank) >> go (rank - 1) (at `plusPtr` 1)

-- | What 'vlqAt' finds at an offset: a number and the offset after it, or
-- why it refuses the bytes, and then the other two say nothing. A record of
-- one constructor and not an 'Either', so that a compiled function gives
-- back its three parts and makes neither a record nor a pair.
data Number = Number !Word64 !Int !(Maybe String)
  deriving stock (Show, Eq)

-- | The number that 'vlq' wrote at an offset, and the offset after it.
-- Refuses a number cut short, a first group of zeros (a number has one
-- form only) and a number of more than 64 bits.
vlqAt :: ByteString -> Int -> Number
vlqAt bytes start
  | start < size && BU.unsafeIndex bytes start == 0x80 = refuse start "a number with a first group of zeros"
  | otherwise = go 0 start
  where
    size = BS.length bytes
    refuse at why = Number 0 at (Just why)
    go :: Word64 -> Int -> Number
    go acc at
      | at >= size = refuse at "a number cut short"
      | acc `shiftR` 57 /= 0 = refuse at "a number of more than 64 bits"
      | b .&. 0x80 == 0 = Number next (at + 1) Nothing
      | otherwise = go next (at + 1)
      where
        b = BU.unsafeIndex bytes at
        next = acc `shiftL` 7 .|. fromIntegral (b .&. 0x7f)

-------------------------------------------------------------------------------
-- The address key
-------------------------------------------------------------------------------

-- | The 12 bytes that name an address in the keys of the runs.
newtype AddressKey = AddressKey ByteString
  deriving stock (Show, Eq, Ord, Generic)
  deriving anyclass (Hashable, NFData)

-- | Bytes of an address key: 12. Two addresses of mainnet share one with a
-- chance of about 1 in 10^11.
addressKeySize :: Int
addressKeySize = 12

-- | The 12 bytes of an address key.
addressKeyBytes :: AddressKey -> ByteString
addressKeyBytes (AddressKey bytes) = bytes

-- | An address key from its 12 bytes, as a key of a run holds them.
addressKeyFrom :: ByteString -> Either String AddressKey
addressKeyFrom bytes
  | BS.length bytes == addressKeySize = Right (AddressKey bytes)
  | otherwise = Left ("an address key of " <> show (BS.length bytes) <> " bytes")

-- | The bytes of an address that its key hashes: the @Serial@ instance
-- of haskoin-core. Two addresses that the store tells apart have two byte
-- strings.
addressBytes :: (KnownNetwork n) => Address n -> ByteString
addressBytes = encode

-- | The key of an address: the first 12 bytes of a keyed hash of
-- 'addressBytes'. The hash is SipHash-2-4 of 128 bits keyed with the
-- folder's seed (@Sediment.Seeded.keyed@); the caller gives it. An
-- error if the hash gives fewer than 12 bytes.
addressKey :: (KnownNetwork n) => (ByteString -> ByteString) -> Address n -> AddressKey
addressKey keyed address
  | BS.length hash < addressKeySize = error ("address key: a hash of " <> show (BS.length hash) <> " bytes")
  | otherwise = AddressKey (BS.take addressKeySize hash)
  where
    hash = keyed (addressBytes address)

-------------------------------------------------------------------------------
-- Blocks
-------------------------------------------------------------------------------

-- | A block of the main chain, the record of its height in the array
-- @blocks@. The memory holds a part of each record
-- ("Haskoin.Store.Database.Blocks").
data BlockRecord = BlockRecord
  { header :: !BlockHeader,
    hash :: !BlockHash,
    -- | chain work up to and with this block. Lazy: most reads of a
    -- record do not want it, and a large number is slow to make.
    work :: Integer,
    size :: !Word32,
    weight :: !Word32,
    -- | transactions of the block
    count :: !Word32,
    -- | tx number of its first transaction
    first :: !Word64,
    -- | output number of its first output
    firstOutput :: !Word64,
    -- | outputs of the block, of all its transactions
    outputCount :: !Word32,
    -- | amount of its outputs, in satoshis
    outputs :: !Word64,
    fee :: !Word64,
    subsidy :: !Word64,
    -- | where its block record is in the node's files
    block :: !Place,
    -- | where its undo record is: in the undo file of the same number.
    -- The genesis block has none.
    undo :: !(Maybe Place)
  }
  deriving stock (Show, Eq, Generic)

-- | Bytes of a record of @blocks@: 224.
--
-- +------+------+-----------------------------------------------+
-- | Byte | Size | Field                                         |
-- +======+======+===============================================+
-- | 0    | 80   | header                                        |
-- +------+------+-----------------------------------------------+
-- | 80   | 32   | hash                                          |
-- +------+------+-----------------------------------------------+
-- | 112  | 32   | chain work                                    |
-- +------+------+-----------------------------------------------+
-- | 144  | 12   | size, weight, tx count (4 each)               |
-- +------+------+-----------------------------------------------+
-- | 156  | 16   | first tx number, first output number (8 each) |
-- +------+------+-----------------------------------------------+
-- | 172  | 4    | output count                                  |
-- +------+------+-----------------------------------------------+
-- | 176  | 24   | outputs, fee, subsidy (8 each)                |
-- +------+------+-----------------------------------------------+
-- | 200  | 12   | block place: file, offset, size               |
-- +------+------+-----------------------------------------------+
-- | 212  | 8    | undo place: offset, size                      |
-- +------+------+-----------------------------------------------+
-- | 220  | 1    | 1 if there is an undo record, else 0          |
-- +------+------+-----------------------------------------------+
-- | 221  | 3    | zeros                                         |
-- +------+------+-----------------------------------------------+
blockRecordSize :: Int
blockRecordSize = 224

-- | The bytes of a record of @blocks@. An error for a number that does
-- not fit its field, or an undo record in another file than the block:
-- the store never makes one.
encodeBlockRecord :: BlockRecord -> ByteString
encodeBlockRecord r = runPut $ do
  put r.header
  put r.hash
  putByteString (workBytes r.work)
  mapM_ (putBE @Word32) [r.size, r.weight, r.count]
  mapM_ (putBE @Word64) [r.first, r.firstOutput]
  putBE @Word32 r.outputCount
  mapM_ (putBE @Word64) [r.outputs, r.fee, r.subsidy]
  mapM_ (putBE @Word32 . word32 "block place") [r.block.file, r.block.offset, r.block.size]
  case r.undo of
    Nothing -> mapM_ (putBE @Word32) [0, 0] >> putBE @Word8 0
    Just u
      | u.file /= r.block.file -> error "block record: an undo record in another file than its block"
      | otherwise -> mapM_ (putBE @Word32 . word32 "undo place") [u.offset, u.size] >> putBE @Word8 1
  putByteString (BS.replicate 3 0)

-- | A record of @blocks@ from its bytes.
decodeBlockRecord :: ByteString -> Either String BlockRecord
decodeBlockRecord bytes
  | BS.length bytes /= blockRecordSize = Left ("a block record of " <> show (BS.length bytes) <> " bytes")
  | otherwise = flip runGet bytes $ do
      header <- get
      hash <- get
      work <- workOf <$> getBytes 32
      size <- getBE @Word32
      weight <- getBE @Word32
      count <- getBE @Word32
      first <- getBE @Word64
      firstOutput <- getBE @Word64
      outputCount <- getBE @Word32
      outputs <- getBE @Word64
      fee <- getBE @Word64
      subsidy <- getBE @Word64
      block <- Place <$> int <*> int <*> int
      undoPlace <- Place block.file <$> int <*> int
      undo <-
        getBE @Word8 >>= \case
          0 -> pure Nothing
          1 -> pure (Just undoPlace)
          b -> fail ("block record: " <> show b <> " for whether it has an undo record")
      pure BlockRecord {..}
  where
    int = fromIntegral <$> getBE @Word32

-- | Chain work in 32 bytes, most significant first. An error outside
-- 0 to 2^256 - 1.
workBytes :: Integer -> ByteString
workBytes w
  | w < 0 || w >= 2 ^ (256 :: Int) = error ("block record: chain work " <> show w <> " outside 256 bits")
  | otherwise = BS.pack [fromIntegral (w `shiftR` (8 * i)) | i <- [31, 30 .. 0]]

-- | Chain work from its 32 bytes.
workOf :: ByteString -> Integer
workOf bytes = foldl' (\acc at -> acc `shiftL` 64 .|. fromIntegral (word64At bytes at)) 0 [0, 8, 16, 24]

-- | The 8 bytes at an offset of some bytes, which must have them, as a number, most
-- significant byte first. It keeps nothing alive by a closure, as a read of
-- memory always ends (@unsafeWithForeignPtr@).
word64At :: ByteString -> Int -> Word64
word64At (BI.BS memory _) offset = case targetByteOrder of
  LittleEndian -> byteSwap64 word
  BigEndian -> word
  where
    word = unsafeDupablePerformIO (BI.unsafeWithForeignPtr memory (`peekByteOff` offset))

-- | A number of a place in 4 bytes, or an error.
word32 :: String -> Int -> Word32
word32 what n
  | n < 0 || n > fromIntegral (maxBound :: Word32) =
      error ("block record: " <> what <> " " <> show n <> " outside 4 bytes")
  | otherwise = fromIntegral n

-- | The head of a block of the main chain at a height: its slot is its
-- first tx number.
recordHead :: BlockHeight -> BlockRecord -> BlockHead
recordHead height r =
  BlockHead
    { height,
      main = True,
      work = r.work,
      header = r.header,
      size = r.size,
      weight = r.weight,
      count = fromIntegral r.count,
      first = r.first,
      slot = r.first,
      outputs = r.outputs,
      fee = r.fee,
      subsidy = r.subsidy
    }

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | A transaction, the record of its tx number in the array @txs@: its id
-- and where it is in its block. Its block is the one whose range of tx
-- numbers holds it.
data TxRecord = TxRecord
  { txid :: !TxHash,
    -- | where its bytes start in the block record
    offset :: !Word32,
    -- | where the coins that it spends start in the undo record
    coins :: !Word32,
    -- | position of its first output among the outputs of the block
    firstOutput :: !Word32
  }
  deriving stock (Show, Eq, Generic)

-- | Bytes of a record of @txs@: the id of the transaction
-- ('encodeTxId'), then its place.
txRecordSize :: Int
txRecordSize = 32 + txPlaceSize

-- | Bytes of the place of a transaction at the end of its record: three
-- numbers of 4 bytes, most significant first.
txPlaceSize :: Int
txPlaceSize = 12

-- | The bytes of a record of @txs@.
encodeTxRecord :: TxRecord -> ByteString
encodeTxRecord r = encodeTxId r.txid <> runPut (mapM_ (putBE @Word32) [r.offset, r.coins, r.firstOutput])

-- | A record of @txs@ from its bytes.
decodeTxRecord :: ByteString -> Either String TxRecord
decodeTxRecord bytes
  | BS.length bytes /= txRecordSize = Left ("a tx record of " <> show (BS.length bytes) <> " bytes")
  | otherwise = do
      let (h, place) = BS.splitAt 32 bytes
      txid <- decodeTxId h
      runGet (TxRecord txid <$> getBE @Word32 <*> getBE @Word32 <*> getBE @Word32) place

-- | The 32 bytes of a txid at the start of its record, in the order of the
-- @Serial@ instance of haskoin-core.
encodeTxId :: TxHash -> ByteString
encodeTxId = encode

-- | The key of a transaction in the index @txids@: the first 53 bits of its
-- txid, in 7 bytes, the 3 bits after them 0. Those 53 bits are the numeric
-- transaction identifier of the Blockchain.info API, so the index answers it
-- too ('txidKeyOfIndex'). About a hundred pairs of transactions of mainnet
-- share a key, and every candidate is confirmed in @txs@.
txidKey :: TxHash -> ByteString
txidKey h =
  let bytes = encodeTxId h
   in BS.snoc (BS.take 6 bytes) (BS.index bytes 6 .&. 0xf8)

-- | Writes the key of a txid as 'txidKey' gives it, from the 32 bytes of
-- the txid at the second place, 7 bytes. The bootstrap writes one for each
-- transaction of the chain.
pokeTxidKey :: Ptr Word8 -> Ptr Word8 -> IO ()
pokeTxidKey to id32 = do
  copyBytes to id32 6
  end <- peekByteOff id32 6 :: IO Word8
  pokeByteOff to 6 (end .&. 0xf8)

-- | The key in @txids@ of the transactions with a numeric identifier, of
-- which the low 53 bits count.
txidKeyOfIndex :: Word64 -> ByteString
txidKeyOfIndex i = BS.take 7 (runPut (putBE @Word64 (i `shiftL` 11)))

-- | A txid from its 32 bytes.
decodeTxId :: ByteString -> Either String TxHash
decodeTxId bytes
  | BS.length bytes /= 32 = Left ("a txid of " <> show (BS.length bytes) <> " bytes")
  | otherwise = decode bytes

-- | A tx number in the 4 bytes that the tables keep. 'Left' above 2^32 -
-- 2: 2^32 - 1 in the slot of an output says that nothing spends it.
txNumber32 :: Word64 -> Either String Word32
txNumber32 n
  | n > 0xfffffffe = Left ("the tx number " <> show n <> " does not fit in the 4 bytes of the tables")
  | otherwise = Right (fromIntegral n)

-- | The payload of the index @txids@: a tx number in 4 bytes, most
-- significant first.
encodeTxNumber :: Word32 -> ByteString
encodeTxNumber n = runPut (putBE @Word32 n)

-- | A tx number from a payload of @txids@.
decodeTxNumber :: ByteString -> Either String Word32
decodeTxNumber bytes
  | BS.length bytes /= 4 = Left ("a tx number of " <> show (BS.length bytes) <> " bytes")
  | otherwise = runGet (getBE @Word32) bytes

-- | A record of the slots @spenders@: the spender's tx number (the stamp)
-- and its input index, 4 bytes each, most significant first: the
-- library reads a stamp most significant byte first. (The file of
-- spenders of the bootstrap, "Haskoin.Store.Settled.Files.Spenders",
-- still has them least significant first.)
encodeSpender :: Spender -> ByteString
encodeSpender s = runPut (putBE @Word32 s.tx >> putBE @Word32 s.input)

-- | A spender from a record of @spenders@.
decodeSpender :: ByteString -> Either String Spender
decodeSpender bytes
  | BS.length bytes /= spenderSize = Left ("a spender of " <> show (BS.length bytes) <> " bytes")
  | otherwise = runGet (Spender <$> getBE @Word32 <*> getBE @Word32) bytes

-------------------------------------------------------------------------------
-- Keys of the runs
-------------------------------------------------------------------------------

-- | A number of 4 bytes, most significant first.
be32 :: Word32 -> ByteString
be32 n = runPut (putBE @Word32 n)

-- | The number that 'be32' wrote at an offset; the bytes are there.
be32At :: ByteString -> Int -> Word32
be32At bytes at = BS.foldl' (\acc b -> acc `shiftL` 8 .|. fromIntegral b) 0 (BS.take 4 (BS.drop at bytes))

-- | An output index in 4 bytes, least significant first: the outputs of
-- a transaction then sort by the serialized outpoint, whose index is
-- little-endian. The merges of the
-- chain and the pool rely on that order ('Haskoin.Store.Common.unspentKey').
le32 :: Word32 -> ByteString
le32 n = runPut (putLE @Word32 n)

-- | The number that @le32@ wrote at an offset; the bytes are there.
le32At :: ByteString -> Int -> Word32
le32At bytes at = BS.foldr (\b acc -> acc `shiftL` 8 .|. fromIntegral b) 0 (BS.take 4 (BS.drop at bytes))

-- | The key of the balance of an address in @addresses@: its address key,
-- then sub 0 (4 zero bytes).
balanceKey :: AddressKey -> ByteString
balanceKey (AddressKey a) = a <> BS.replicate 4 0

-- | The key of a row of the history of an address in @addresses@: its
-- address key, then @~span@ in 4 bytes, so that the newest row sorts
-- first, after the balance. A span is a tx number shifted right by at
-- least one bit, so @~span@ is never 0. An error for span 2^32 - 1.
rowKey :: AddressKey -> Word32 -> ByteString
rowKey (AddressKey a) sp
  | sp == maxBound = error "row key: span 2^32 - 1 has sub 0, the sub of the balance"
  | otherwise = a <> be32 (complement sp)

-- | What a key of @addresses@ names.
data AddressesKey
  = -- | the balance of an address
    BalanceOf !AddressKey
  | -- | the row of an address and a span
    RowOf !AddressKey !Word32
  deriving stock (Show, Eq)

-- | What a key of @addresses@ names, from its 16 bytes.
decodeAddressesKey :: ByteString -> Either String AddressesKey
decodeAddressesKey key
  | BS.length key /= 16 = Left ("a key of addresses of " <> show (BS.length key) <> " bytes")
  | sub == 0 = Right (BalanceOf a)
  | otherwise = Right (RowOf a (complement sub))
  where
    a = AddressKey (BS.take addressKeySize key)
    sub = be32At key addressKeySize

-- | The key of an unspent output of an address in @coins@: its address
-- key, @~tx number@ (4 bytes, most significant first) and the output
-- index (4 bytes, least significant first, @le32@): newest transaction
-- first, then the outputs in the order of the pool, which
-- is that of the index's bytes least significant first (output 256 comes
-- before output 1). The design had the index most significant first.
coinKey :: AddressKey -> Word32 -> Word32 -> ByteString
coinKey a n i = coinPrefix a <> be32 (complement n) <> le32 i

-- | The first bytes of the keys of the unspent outputs of an address.
coinPrefix :: AddressKey -> ByteString
coinPrefix (AddressKey a) = a

-- | The address key, tx number and output index of a key of @coins@.
decodeCoinKey :: ByteString -> Either String (AddressKey, Word32, Word32)
decodeCoinKey key
  | BS.length key /= 20 = Left ("a key of coins of " <> show (BS.length key) <> " bytes")
  | otherwise = Right (AddressKey (BS.take addressKeySize key), complement (be32At key 12), le32At key 16)

-- | Where the unspent output of a key of @coins@, which must be one that
-- 'decodeCoinKey' reads, comes among those of all addresses: the newest
-- first ('Haskoin.Store.Common.unspentKey'), so a smaller number is a newer
-- output. It is what the key has after the address, and no two addresses
-- have an output with the same.
coinOrder :: ByteString -> Word64
coinOrder key = word64At key addressKeySize

-- | What a key of @tokens@ names. Its first byte is the kind.
data TokensKey
  = -- | @13@: the tokens of a category at an address
    TokBalOf !AddressKey !TxHash
  | -- | @14@: the same, category first, for the holders of a category. The
    -- address is its own 'addressBytes' (21 or 33 bytes), not its key, so
    -- that the holders come in the order of the addresses' bytes.
    HolderOf !TxHash !ByteString
  | -- | @15@: a transaction of a category, by tx number
    CatTxOf !TxHash !Word32
  | -- | @16@: an unspent output of a category, by tx number and output
    -- index (least significant byte first, as in 'coinKey')
    CatOutOf !TxHash !Word32 !Word32
  deriving stock (Show, Eq)

-- | Bytes of a key of @tokens@: kind (1) and 65 bytes. The longest is that
-- of a holder: category (32) and the 33 bytes of the address of a pay to
-- script hash of 32 bytes, the longest address that a script gives on
-- Bitcoin Cash.
tokensKeyLength :: Int
tokensKeyLength = 66

-- | The 66 bytes of a key of @tokens@: kind, then 65 bytes, zeros at the
-- end where the kind has fewer.
--
-- +------+---------------------------------------------------------+
-- | Kind | Rest of the key                                         |
-- +======+=========================================================+
-- | 13   | address key (12) · category (32)                        |
-- +------+---------------------------------------------------------+
-- | 14   | category (32) · address bytes (21 or 33)                |
-- +------+---------------------------------------------------------+
-- | 15   | category (32) · ~tx number (4)                          |
-- +------+---------------------------------------------------------+
-- | 16   | category (32) · ~tx number (4) · output index (4)       |
-- +------+---------------------------------------------------------+
--
-- An error for the key of a holder whose address bytes are not those of
-- an address that a script gives: the first byte is a kind of address
-- (0 to 3 or 5) and the length is that of the kind.
tokensKey :: TokensKey -> ByteString
tokensKey key = BS.take tokensKeyLength (body <> BS.replicate tokensKeyLength 0)
  where
    body = case key of
      TokBalOf a c -> tokBalPrefix a <> encode c
      HolderOf c a
        | addressBytesLength a == Just (BS.length a) -> holderPrefix c <> a
        | otherwise -> error ("a holder key of an address of " <> show (BS.length a) <> " bytes")
      CatTxOf c n -> catTxPrefix c <> be32 (complement n)
      CatOutOf c n i -> catOutPrefix c <> be32 (complement n) <> le32 i

-- | How many bytes the 'addressBytes' of an address have, from the first:
-- 21 for a hash of 20 bytes (kinds 0, 1 and 2), 33 for one of 32 (kinds 3
-- and 5). 'Nothing' for the sized kinds, which no script gives.
addressBytesLength :: ByteString -> Maybe Int
addressBytesLength bytes = case BS.uncons bytes of
  Just (t, _) | t <= 2 -> Just 21
  Just (t, _) | t == 3 || t == 5 -> Just 33
  _ -> Nothing

-- | What a key of @tokens@ names, from its 66 bytes. It refuses a key
-- whose end is not zeros, so that one key has one form.
decodeTokensKey :: ByteString -> Either String TokensKey
decodeTokensKey key
  | BS.length key /= tokensKeyLength = Left ("a key of tokens of " <> show (BS.length key) <> " bytes")
  | otherwise = case BS.head key of
      0x13 -> zeroFrom 45 >> (TokBalOf (AddressKey (part 1 12)) <$> decode (part 13 32))
      0x14 -> do
        let address = BS.drop 33 key
        len <- maybe (Left "a holder key of an unknown kind of address") Right (addressBytesLength address)
        zeroFrom (33 + len)
        (\c -> HolderOf c (BS.take len address)) <$> decode (part 1 32)
      0x15 -> zeroFrom 37 >> ((\c -> CatTxOf c (complement (be32At key 33))) <$> decode (part 1 32))
      0x16 -> zeroFrom 41 >> ((\c -> CatOutOf c (complement (be32At key 33)) (le32At key 37)) <$> decode (part 1 32))
      k -> Left ("a key of tokens of kind " <> show k)
  where
    part at n = BS.take n (BS.drop at key)
    zeroFrom at
      | BS.all (== 0) (BS.drop at key) = Right ()
      | otherwise = Left "a key of tokens whose end is not zeros"

-- | The first bytes of the keys of the token balances of an address.
tokBalPrefix :: AddressKey -> ByteString
tokBalPrefix (AddressKey a) = BS.cons 0x13 a

-- | The first bytes of the keys of the holders of a category.
holderPrefix :: TxHash -> ByteString
holderPrefix c = BS.cons 0x14 (encode c)

-- | The first bytes of the keys of the transactions of a category.
catTxPrefix :: TxHash -> ByteString
catTxPrefix c = BS.cons 0x15 (encode c)

-- | The first bytes of the keys of the unspent outputs of a category.
catOutPrefix :: TxHash -> ByteString
catOutPrefix c = BS.cons 0x16 (encode c)

-------------------------------------------------------------------------------
-- Values of the runs
-------------------------------------------------------------------------------

-- | A balance in @addresses@: the five numbers of a t'BalVal' (confirmed,
-- unconfirmed, utxo, txs, received), each a 'vlq'. A difference that takes
-- from a number is its two's complement, ten bytes.
encodeBalance :: BalVal -> ByteString
encodeBalance v = BS.concat (map vlq [v.confirmed, v.unconfirmed, v.utxo, v.txs, v.received])

-- | Writes a balance as 'encodeBalance' does, at a place with room for 50
-- bytes; the place after it. The bootstrap writes one for each address of
-- the chain.
pokeBalance :: BalVal -> Ptr Word8 -> IO (Ptr Word8)
pokeBalance v at =
  pokeVlq v.confirmed at >>= pokeVlq v.unconfirmed >>= pokeVlq v.utxo >>= pokeVlq v.txs >>= pokeVlq v.received

-- | A balance from its bytes: five numbers, nothing after.
decodeBalance :: ByteString -> Either String BalVal
decodeBalance bytes
  | Just refused <- r1 <|> r2 <|> r3 <|> r4 <|> r5 = Left refused
  | e == BS.length bytes = Right BalVal {..}
  | otherwise = Left ("a balance with " <> show (BS.length bytes - e) <> " bytes after it")
  where
    !(Number confirmed a r1) = vlqAt bytes 0
    !(Number unconfirmed b r2) = vlqAt bytes a
    !(Number utxo c r3) = vlqAt bytes b
    !(Number txs d r4) = vlqAt bytes c
    !(Number received e r5) = vlqAt bytes d

-- | An unspent output of an address in @coins@: its amount (8 bytes, most
-- significant first), its txid (32 bytes), then its script only if it is
-- not the script that haskoin-core makes of the address (outputs with
-- tokens). The txid is in @txs@ too, under the tx number
-- of the key: here a list of unspent outputs reads it with the row, and
-- not once more for each output.
encodeCoin :: Address n -> TxHash -> Word64 -> ByteString -> ByteString
encodeCoin address txid amount script
  | addressToScriptBS address == Just script = fixed
  | otherwise = fixed <> script
  where
    fixed = runPut (putBE @Word64 amount) <> encodeTxId txid

-- | The txid, amount and script of an unspent output of an address, from its
-- bytes in @coins@.
decodeCoin :: Address n -> ByteString -> Either String (TxHash, Word64, ByteString)
decodeCoin address = coin
  where
    -- made once for all the outputs that one application to an address decodes
    own = addressToScriptBS address
    coin bytes
      | BS.length bytes < 40 = Left ("an unspent output of " <> show (BS.length bytes) <> " bytes")
      | otherwise = do
          txid <- decodeTxId (BS.take 32 (BS.drop 8 bytes))
          script <- case own of
            -- a copy, so that an output in hand does not keep what was read
            -- of the file with its row
            _ | BS.length bytes > 40 -> Right (BS.copy (BS.drop 40 bytes))
            Just script -> Right script
            Nothing -> Left "an unspent output without its script, of an address that has none"
          Right (txid, word64At bytes 0, script)

-- | A token balance in @tokens@ (kind 13): 40 bytes.
encodeTokBal :: TokBalVal -> ByteString
encodeTokBal = encode

-- | A token balance from its 40 bytes.
decodeTokBal :: ByteString -> Either String TokBalVal
decodeTokBal bytes
  | BS.length bytes /= 40 = Left ("a token balance of " <> show (BS.length bytes) <> " bytes")
  | otherwise = decode bytes

-- | The value of a transaction of a category in @tokens@ (kind 15): one
-- byte, @01@, since an empty value deletes.
catTxMarker :: ByteString
catTxMarker = BS.singleton 1

-- | An unspent output of a category in @tokens@ (kind 16): the bytes
-- of a t'OutVal' (the amount, 8 bytes, the length of the
-- script, 8 bytes, and the script).
encodeOutVal :: OutVal -> ByteString
encodeOutVal = encode

-- | An unspent output of a category from its bytes.
decodeOutVal :: ByteString -> Either String OutVal
decodeOutVal bytes = do
  v@(OutVal _ script) <- decode bytes
  if 16 + BS.length script == BS.length bytes
    then Right v
    else Left "an unspent output of a category with bytes after it"

-------------------------------------------------------------------------------
-- Combine
-------------------------------------------------------------------------------

-- | The combine of @addresses@: key, older, newer. Balances (sub 0) add
-- up ('addBalVal'); rows of a history join, the newer entries first, and
-- where the last newer entry and the first older one are of one
-- transaction they become one entry ('plusEntry'). An empty record is
-- nothing to add: the store never deletes a key of @addresses@.
combineAddresses :: ByteString -> ByteString -> ByteString -> ByteString
combineAddresses key older newer
  | BS.null older = newer
  | BS.null newer = older
  | otherwise = case decodeAddressesKey key of
      Right (BalanceOf _) -> encodeBalance (addBalVal (valueOf decodeBalance older) (valueOf decodeBalance newer))
      Right (RowOf _ _) -> joinRows older newer
      Left e -> error ("combine of addresses: " <> e)

-- | The combine of @coins@: the newer record wins, and an empty one
-- deletes.
combineCoins :: ByteString -> ByteString -> ByteString -> ByteString
combineCoins _ _ newer = newer

-- | The combine of @tokens@: token balances and holders add up
-- ('addTokBalVal'), an empty record adding nothing; the transactions and unspent outputs of a category are the
-- newer record, an empty one deleting.
combineTokens :: ByteString -> ByteString -> ByteString -> ByteString
combineTokens key older newer = case BS.uncons key of
  Just (0x13, _) -> sums
  Just (0x14, _) -> sums
  Just (0x15, _) -> newer
  Just (0x16, _) -> newer
  _ -> error ("combine of tokens: a key of kind " <> show (BS.take 1 key))
  where
    sums
      | BS.null older = newer
      | BS.null newer = older
      | otherwise =
          encodeTokBal (addTokBalVal (valueOf decodeTokBal older) (valueOf decodeTokBal newer))

-- | A value that a combine reads, or an error: the folder is not what
-- the store wrote.
valueOf :: (ByteString -> Either String a) -> ByteString -> a
valueOf f bytes = either (\e -> error ("combine: " <> e)) id (f bytes)

-- | Two rows of one history as one: the newer entries in front of the
-- older ones. If the last newer entry and the first older one have one
-- number, they become one entry ('plusEntry'). Rows of one key are of
-- one span, so the 2 bytes of the low bits of the number tell.
joinRows :: ByteString -> ByteString -> ByteString
joinRows older newer
  | BS.take 2 (BS.drop lastAt newer) /= BS.take 2 older = newer <> older
  | otherwise =
      BS.concat
        [ BS.take lastAt newer,
          encodeEntries 16 [plusEntry (entryAt newer lastAt) (entryAt older 0)],
          BS.drop (entryEnd older 0) older
        ]
  where
    lastAt
      | BS.length older < 3 = error "combine of a history: a row cut short"
      | otherwise = lastEntry 0
    lastEntry at
      | at + 3 > BS.length newer || next > BS.length newer = error "combine of a history: a row cut short"
      | next == BS.length newer = at
      | otherwise = lastEntry next
      where
        next = entryEnd newer at
    entryAt bytes at = case newestEntries 16 0 (BS.drop at bytes) of
      Right e : _ -> e
      Left e : _ -> error ("combine of a history: " <> e)
      [] -> error "combine of a history: no entry"

-------------------------------------------------------------------------------
-- History entries
-------------------------------------------------------------------------------

-- | What one transaction does at one address: its number in the chain
-- (how many transactions came before it), the amount that it pays to the
-- address, the amount that it spends from it, and its fee if it spends
-- from it, in satoshis. The fee is kept with a spend only, and is 0
-- otherwise ('entryOf'): with it a wallet tells whether a transaction that
-- takes from it sent or received, as the filters of Blockchain.info count
-- the fee, without reading the transaction.
data Entry = Entry
  { number :: !Word64,
    paid :: !Word64,
    spent :: !Word64,
    fee :: !Word64
  }
  deriving (Show, Eq, Ord, Generic, NFData)

-- | An entry as a row keeps it: the fee only with a spend.
entryOf :: Word64 -> Word64 -> Word64 -> Word64 -> Entry
entryOf number paid spent fee = Entry {number, paid, spent, fee = if spent > 0 then fee else 0}

-- | Two entries of one transaction at one address as one: the amounts
-- added up, and the fee of the transaction.
plusEntry :: Entry -> Entry -> Entry
plusEntry a b = entryOf a.number (a.paid + b.paid) (a.spent + b.spent) (max a.fee b.fee)

-- | The span of a number: the row of a history that holds it.
spanOf :: Int -> Word64 -> Word32
spanOf bits n = fromIntegral (n `shiftR` bits)

-- | The bytes of entries of one span, in the order given, which must be
-- newest first: a page of the newest entries of a row reads only its
-- front, and 'combineAddresses' puts the entries of a new block in front
-- of a row. Each entry is
-- the low @bits@ bits of its number (2 bytes, most significant first); one
-- byte, the length of the amount paid in its high four bits and of the
-- amount spent in the low four; and the two amounts, most significant byte
-- first, without leading zeros (none for zero). An entry that spends, an
-- amount spent of one byte or more, then has one byte, the length of the
-- fee, and the fee, as the amounts.
encodeEntries :: Int -> [Entry] -> ByteString
encodeEntries bits = runPut . putEntries bits

-- | 'encodeEntries' as a @Put@, for a batch that writes a row with the
-- bytes of the other changes of the batch, without a buffer of its own:
-- the import writes a row for each address of a block.
putEntries :: Int -> [Entry] -> Put ()
putEntries bits = mapM_ (putEntry bits)

-- | One entry of a row, as 'encodeEntries' writes it, in one write of at
-- most 28 bytes: a row has an entry for each transaction of its address.
putEntry :: Int -> Entry -> Put ()
putEntry bits e = putWith (entryLength e) (void . pokeEntry bits e)

-- | Bytes of an entry, as 'pokeEntry' writes it: 28 at most.
entryLength :: Entry -> Int
entryLength e
  | s == 0 = 3 + p
  | otherwise = 3 + p + s + 1 + amountLength e.fee
  where
    p = amountLength e.paid
    s = amountLength e.spent

-- | Write an entry at a place with room for 28 bytes; the place after it.
pokeEntry :: Int -> Entry -> Ptr Word8 -> IO (Ptr Word8)
pokeEntry bits e at = do
  let l = e.number .&. low
      p = amountLength e.paid
      s = amountLength e.spent
  pokeByteOff at 0 (fromIntegral (l `shiftR` 8) :: Word8)
  pokeByteOff at 1 (fromIntegral l :: Word8)
  pokeByteOff at 2 (fromIntegral (p `shiftL` 4 .|. s) :: Word8)
  next <- pokeAmount (at `plusPtr` 3) p e.paid >>= \q -> pokeAmount q s e.spent
  if s == 0
    then return next
    else do
      let f = amountLength e.fee
      pokeByteOff next 0 (fromIntegral f :: Word8)
      pokeAmount (next `plusPtr` 1) f e.fee
  where
    low = (1 `shiftL` bits) - 1 :: Word64

-- | Bytes of an amount without leading zeros: none for zero.
amountLength :: Word64 -> Int
amountLength n = (64 - countLeadingZeros n + 7) `shiftR` 3

-- | The low bytes of an amount, as many as given, most significant first;
-- the place after them.
pokeAmount :: Ptr Word8 -> Int -> Word64 -> IO (Ptr Word8)
pokeAmount at len n = do
  forM_ [0 .. len - 1] $ \i -> pokeByteOff at i (fromIntegral (n `shiftR` (8 * (len - 1 - i))) :: Word8)
  return (at `plusPtr` len)

-- | The entries of the row of a span, newest first, as 'encodeEntries'
-- wrote them. Fails on bytes that are not entries of numbers in
-- decreasing order, of fewer than @bits@ low bits, with amounts of eight
-- bytes at most.
decodeEntries :: Int -> Word32 -> ByteString -> Either String [Entry]
decodeEntries bits sp = sequence . newestEntries bits sp

-- | The entries of a row as 'decodeEntries' gives them, each decoded only
-- when it is used: a page of the newest entries of a long row reads only
-- the front of the row. Bytes that 'decodeEntries' refuses end the list
-- with a 'Left', where they are found.
newestEntries :: Int -> Word32 -> ByteString -> [Either String Entry]
newestEntries bits sp bytes = go Nothing 0
  where
    size = BS.length bytes
    base = fromIntegral sp `shiftL` bits :: Word64
    byte at = BU.unsafeIndex bytes at
    amount :: Int -> Int -> Word64
    amount at len = BS.foldl' (\n b -> n `shiftL` 8 .|. fromIntegral b) 0 (BU.unsafeTake len (BU.unsafeDrop at bytes))
    go :: Maybe Int -> Int -> [Either String Entry]
    go after at
      | at == size = []
      | at + 3 > size = [Left "entry of a history cut short"]
      | l `shiftR` bits /= 0 =
          [Left ("entry of a history: low bits " <> show l <> " outside a span of " <> show bits <> " bits")]
      | pl > 8 || sl > 8 = [Left ("entry of a history: amounts of " <> show pl <> " and " <> show sl <> " bytes")]
      | maybe False (<= l) after = [Left "entries of a history out of order"]
      | sl > 0 && amounts < size && fl > 8 = [Left ("entry of a history: a fee of " <> show fl <> " bytes")]
      | next > size = [Left "entry of a history cut short"]
      | otherwise = Right e : go (Just l) next
      where
        l = fromIntegral (byte at) `shiftL` 8 .|. fromIntegral (byte (at + 1)) :: Int
        lengths = byte (at + 2)
        pl = fromIntegral (lengths `shiftR` 4) :: Int
        sl = fromIntegral (lengths .&. 0x0f) :: Int
        amounts = at + 3 + pl + sl
        fl = fromIntegral (byte amounts) :: Int
        next = entryEnd bytes at
        e =
          Entry
            { number = base .|. fromIntegral l,
              paid = amount (at + 3) pl,
              spent = amount (at + 3 + pl) sl,
              fee = if sl == 0 then 0 else amount (amounts + 1) fl
            }

-- | The numbers of the entries of the row of a span, newest first, as
-- 'newestEntries' gives them, in one array and without their amounts: for
-- the pages of a history that show only the transactions. Fails on a row
-- cut short, on low bits outside the span and on numbers out of order; the
-- amounts are not read.
rowNumbers :: Int -> Word32 -> ByteString -> Either String (VU.Vector Word64)
rowNumbers bits sp bytes = do
  n <- countEntries bytes
  runST $ do
    numbers <- VUM.unsafeNew n
    let go !i !at !before !inSpan !ordered
          | i < n = do
              let l = low at
              VUM.unsafeWrite numbers i (base .|. l)
              go (i + 1) (entryEnd bytes at) l (inSpan && l `shiftR` bits == 0) (ordered && l < before)
          | not inSpan = return (Left ("entry of a history: low bits outside a span of " <> show bits <> " bits"))
          | not ordered = return (Left "entries of a history out of order")
          | otherwise = Right <$> VU.unsafeFreeze numbers
    go 0 0 maxBound True True
  where
    base = fromIntegral sp `shiftL` bits :: Word64
    low at =
      fromIntegral (BU.unsafeIndex bytes at) `shiftL` 8
        .|. fromIntegral (BU.unsafeIndex bytes (at + 1)) ::
        Word64

-- | How many bytes at the front of the row of a span hold its entries
-- numbered at or after a number: the row without those entries is the
-- rest of its bytes, for the row is newest first. Only the head of each
-- of those entries is read, not its amounts: the revert of a block takes
-- its entries off the front of every row that it touched. Fails on a row
-- cut short.
newerBytes :: Int -> Word32 -> Word64 -> ByteString -> Either String Int
newerBytes bits sp n bytes = go 0
  where
    size = BS.length bytes
    base = fromIntegral sp `shiftL` bits :: Word64
    byte at = BU.unsafeIndex bytes at
    go at
      | at == size = Right at
      | at + 3 > size = Left "entry of a history cut short"
      | base .|. low < n = Right at
      | next > size = Left "entry of a history cut short"
      | otherwise = go next
      where
        low = fromIntegral (byte at) `shiftL` 8 .|. fromIntegral (byte (at + 1)) :: Word64
        next = entryEnd bytes at

-- | Where the entry at a place of a row ends: the place of the next one,
-- past the end of the row if the row cuts it short. The three bytes of its
-- head are in the row.
entryEnd :: ByteString -> Int -> Int
entryEnd bytes at
  | spentLen == 0 = amounts
  | amounts >= BS.length bytes = amounts + 1
  | otherwise = amounts + 1 + fromIntegral (BU.unsafeIndex bytes amounts)
  where
    lengths = BU.unsafeIndex bytes (at + 2)
    spentLen = fromIntegral (lengths .&. 0x0f)
    amounts = at + 3 + fromIntegral (lengths `shiftR` 4) + spentLen

-- | How many entries the row of a span holds, as 'encodeEntries' wrote
-- them, found from the lengths of their amounts without reading the
-- amounts: for an offset that passes over whole rows. 'Left' for bytes that
-- do not end where an entry ends.
countEntries :: ByteString -> Either String Int
countEntries bytes = go 0 0
  where
    size = BS.length bytes
    go :: Int -> Int -> Either String Int
    go n at
      | at == size = Right n
      | at + 3 > size = Left "entry of a history cut short"
      | otherwise =
          let lengths = BS.index bytes (at + 2)
              spentLen = fromIntegral (lengths .&. 0x0f)
              amounts = at + 3 + fromIntegral (lengths `shiftR` 4) + spentLen
              next
                | spentLen == 0 = amounts
                | amounts < size = amounts + 1 + fromIntegral (BS.index bytes amounts)
                | otherwise = size + 1
           in if next > size then Left "entry of a history cut short" else go (n + 1) next

-------------------------------------------------------------------------------
-- Balances and outputs
-------------------------------------------------------------------------------

-- | Balance of an address as stored in the database. The address itself is in
-- the key.
--
-- The value is the five numbers, each of eight bytes with the most
-- significant first: forty bytes.
--
-- The import of a block writes a difference instead of reading a balance
-- to change it. A difference is of this type and these bytes, with five differences in place of
-- the five numbers: each is
-- added to its number modulo 2^64, so that a number goes down by the two's
-- complement of what is taken off. 'combineAddresses' adds them up, and a
-- reader never sees one.
data BalVal = BalVal
  { -- | confirmed balance in satoshi
    confirmed :: !Word64,
    -- | unconfirmed balance in satoshi
    unconfirmed :: !Word64,
    -- | number of unspent outputs
    utxo :: !Word64,
    -- | number of transactions
    txs :: !Word64,
    -- | total amount received in satoshi, including unconfirmed
    received :: !Word64
  }
  deriving (Show, Read, Eq, Ord, Generic, Hashable, NFData)

instance Serial BalVal where
  put v = mapM_ (putBE @Word64) [v.confirmed, v.unconfirmed, v.utxo, v.txs, v.received]
  get = BalVal <$> getBE @Word64 <*> getBE @Word64 <*> getBE @Word64 <*> getBE @Word64 <*> getBE @Word64

-- | Build a t'Balance' from an address and its stored value.
valToBalance :: Address n -> BalVal -> Balance n
valToBalance address v =
  Balance
    { address,
      confirmed = Satoshi v.confirmed,
      unconfirmed = Satoshi v.unconfirmed,
      utxo = v.utxo,
      txs = v.txs,
      received = Satoshi v.received
    }

-- | Stored value of a t'Balance'.
balanceToVal :: Balance n -> BalVal
balanceToVal b =
  BalVal
    { confirmed = b.confirmed.get,
      unconfirmed = b.unconfirmed.get,
      utxo = b.utxo,
      txs = b.txs,
      received = b.received.get
    }

-- | The sum of two stored balances, or of a balance and its differences,
-- or of two sets of differences: each number modulo 2^64.
addBalVal :: BalVal -> BalVal -> BalVal
addBalVal a b =
  BalVal
    { confirmed = a.confirmed + b.confirmed,
      unconfirmed = a.unconfirmed + b.unconfirmed,
      utxo = a.utxo + b.utxo,
      txs = a.txs + b.txs,
      received = a.received + b.received
    }

-- | Default balance for an address.
defaultBalVal :: BalVal
defaultBalVal =
  BalVal
    { confirmed = 0,
      unconfirmed = 0,
      utxo = 0,
      txs = 0,
      received = 0
    }

-- | The tokens of a category that an address holds in the chain: five
-- numbers, as a t'BalVal' has. The tokens in the mempool are
-- in the pool that the fleet shares, not here.
data TokBalVal = TokBalVal
  { -- | fungible tokens in unspent outputs
    amount :: !Word64,
    -- | non-fungible tokens in unspent outputs
    nfts :: !Word64,
    -- | unspent outputs that hold tokens of the category
    outputs :: !Word64,
    -- | transactions that moved tokens of the category to or from the
    -- address
    count :: !Word64,
    -- | fungible tokens that the outputs of the address ever received,
    -- counted again each time they come back. Exact up to 2^64 - 1, where
    -- it stops ('addReceived'): from then on it is a lower bound, never a
    -- sum that wrapped around to a small number. The amounts held cannot
    -- pass it, since a category has at most 2^63 - 1 tokens; this one can.
    received :: !Word64
  }
  deriving (Show, Read, Eq, Ord, Generic, Hashable, NFData)

-- | Five numbers of 8 bytes, most significant first, in the order of the
-- fields, as t'BalVal'.
instance Serial TokBalVal where
  put v = mapM_ (putBE @Word64) [v.amount, v.nfts, v.outputs, v.count, v.received]
  get = TokBalVal <$> getBE @Word64 <*> getBE @Word64 <*> getBE @Word64 <*> getBE @Word64 <*> getBE @Word64

-- | A token balance of five zeros: what an address holds of a category before
-- anything is added.
defaultTokBalVal :: TokBalVal
defaultTokBalVal = TokBalVal {amount = 0, nfts = 0, outputs = 0, count = 0, received = 0}

-- | The sum of two token balances, or of a balance and its differences, or
-- of two sets of differences: the first four numbers
-- modulo 2^64, so that a number goes down by adding its two's complement,
-- and the amount received with 'addReceived', which stops at 2^64 - 1.
--
-- No difference ever takes from the amount received: the import adds an
-- output's amount and nothing else, and a revert reads the value and writes
-- it whole. So the amount received is a sum of numbers that are none of
-- them below zero, and a sum that stops at a ceiling gives the same however
-- the records are grouped and ordered, as the folder may group them.
addTokBalVal :: TokBalVal -> TokBalVal -> TokBalVal
addTokBalVal a b =
  TokBalVal
    { amount = a.amount + b.amount,
      nfts = a.nfts + b.nfts,
      outputs = a.outputs + b.outputs,
      count = a.count + b.count,
      received = addReceived a.received b.received
    }

-- | Add to an amount of tokens received, stopping at 2^64 - 1 instead of
-- wrapping around.
--
-- = Why
--
-- A category of tokens has at most 2^63 - 1 of them, but the amount that
-- an address received counts them again each time they come back: the
-- whole supply received three times is more than 64 bits hold. Wrapping
-- around would give a small number that looks right and is not. Stopping
-- at the ceiling keeps the figure exact below it and makes it a lower bound
-- (\"at least this much\") above, with no change to the format of the
-- database or of the API. A wider number or a flag that says \"stopped\"
-- would change both, for amounts that no real category has moved.
--
-- It is associative and commutative, with 0 as its unit: the sum of any
-- numbers, grouped and ordered in any way, is their true sum or the
-- ceiling, whichever is smaller.
addReceived :: Word64 -> Word64 -> Word64
addReceived a b
  | s < a = maxBound
  | otherwise = s
  where
    s = a + b

-- | Value of an unspent output of an address: amount in satoshi (8 bytes,
-- most significant first) and output script (its length in 8 bytes, most
-- significant first, then its bytes).
data OutVal = OutVal !Word64 !ByteString
  deriving (Show, Read, Eq, Ord, Generic, Hashable)

instance Serial OutVal where
  put (OutVal v s) = putBE @Word64 v >> putLengthBytes s
  get = OutVal <$> getBE @Word64 <*> getLengthBytes
