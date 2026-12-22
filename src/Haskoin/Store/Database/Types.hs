{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Database.Types
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Keys and values stored in RocksDB.
--
-- Every key type serializes to a distinct first byte, so that keys of different
-- types never collide even when they share a column family. Many key types
-- have short variants (suffixed @A@, @B@ or @S@) that serialize to a prefix of
-- the full key, for use with the prefix queries of "Database.RocksDB.Query".
--
-- +-----------+---------------+----------------------------------------+
-- | Prefix    | Key           | Value                                  |
-- +===========+===============+========================================+
-- | 32 x 0x00 | t'BestKey'    | hash of the best block                 |
-- +-----------+---------------+----------------------------------------+
-- | 0x01      | t'BlockKey'   | t'BlockHead': a block without its ids  |
-- +-----------+---------------+----------------------------------------+
-- | 0x02      | t'TxKey'      | t'BlockRef': where it is in the chain  |
-- +-----------+---------------+----------------------------------------+
-- | 0x03      | t'HeightKey'  | hashes of the blocks at a height       |
-- +-----------+---------------+----------------------------------------+
-- | 0x04      | t'BalKey'     | t'BalVal'                              |
-- +-----------+---------------+----------------------------------------+
-- | 0x05      | t'AddrTxKey'  | t'HistoryRow': entries of an address   |
-- +-----------+---------------+----------------------------------------+
-- | 0x06      | t'AddrOutKey' | t'OutVal'                              |
-- +-----------+---------------+----------------------------------------+
-- | 0x09      | t'UnspentKey' | t'UnspentVal'                          |
-- +-----------+---------------+----------------------------------------+
-- | 0x0a      | t'VersionKey' | database version                       |
-- +-----------+---------------+----------------------------------------+
--
-- = Later keys
--
-- +-----------+------------------+-------------------------------------------+
-- | Prefix    | Key              | Value                                     |
-- +===========+==================+===========================================+
-- | 0x10      | t'SpenderKey'    | t'SpenderVal': the input of a block that  |
-- |           |                  | spends an output of the chain             |
-- +-----------+------------------+-------------------------------------------+
-- | 0x13      | t'TokBalKey'     | t'TokBalVal': tokens of a category at an  |
-- |           |                  | address                                   |
-- +-----------+------------------+-------------------------------------------+
-- | 0x14      | t'HolderKey'     | t'TokBalVal': the same, category first    |
-- +-----------+------------------+-------------------------------------------+
-- | 0x15      | t'CatTxKey'      | nothing: a transaction of a category      |
-- +-----------+------------------+-------------------------------------------+
-- | 0x16      | t'CatOutKey'     | t'OutVal': an unspent output of a         |
-- |           |                  | category                                  |
-- +-----------+------------------+-------------------------------------------+
-- | 0x17      | t'BlockFileKey'  | t'BlockFileVal': where the records of a   |
-- |           |                  | block are in the block files              |
-- +-----------+------------------+-------------------------------------------+
-- | 0x1a      | t'BlockModeKey'  | t'BlockMode': where the node's files are  |
-- +-----------+------------------+-------------------------------------------+
-- | 0x1b      | t'TxPlacesKey'   | t'TxPlaces': where each transaction of a  |
-- |           |                  | block starts in its records               |
-- +-----------+------------------+-------------------------------------------+
-- | 0x1d      | t'LeftForGoodKey'| the first block file of the node that is  |
-- |           |                  | not left for good (4 bytes)               |
-- +-----------+------------------+-------------------------------------------+
-- | 0x1e      | t'BlockTxsKey'   | t'TxIdChunk': the ids of a chunk of the   |
-- |           |                  | transactions of a block                   |
-- +-----------+------------------+-------------------------------------------+
-- | 0x1f      | t'NumberKey'     | t'NumberVal': the block that holds a      |
-- |           |                  | number                                    |
-- +-----------+------------------+-------------------------------------------+
--
-- The values of t'BalKey' can also be written as merge records, which
-- RocksDB combines into the value: "Haskoin.Store.Database.Merge". So can
-- those of t'TokBalKey' and t'HolderKey', with an operator of the same
-- format whose amount received stops at 2^64 - 1 ('addTokBalVal'), and
-- those of t'AddrTxKey', whose operator puts entries in front of the row.
--
-- A transaction of the chain has a number: how many transactions came
-- before it. The history of an address keeps numbers, a row for each span
-- of @2^spanBits@ of them, and t'NumberKey' gives the block of a number.
--
-- The database says where each block is in the node's block files:
-- t'BlockFileKey' in the column family of the blocks, written in the batch
-- of the import of a block, read where the files are
-- (@docs\/shared-files.md@), and t'BlockModeKey' says where they are.
--
-- The row of a block under t'BlockKey' is a t'BlockHead', without the ids
-- of its transactions, which are under t'BlockTxsKey' in chunks of
-- 'txIdChunk', so that an answer reads them a page at a time.
--
-- The database holds no transaction: the record of a confirmed transaction
-- under t'TxKey' says where it is in the chain, and its bytes and the
-- outputs that it spends are read in the node's block and undo files,
-- where t'TxPlacesKey' says that they start
-- ("Haskoin.Store.Database.Bodies"). The history of an address (under
-- t'AddrTxKey') names a transaction by its number, and the spenders (under
-- t'SpenderKey') by its place in the chain.
module Haskoin.Store.Database.Types
  ( AddrTxKey (..),
    addrTxKeyBytes,
    HistoryRow (..),
    Entry (..),
    spanOf,
    maxSpan,
    entryOf,
    plusEntry,
    encodeEntries,
    putEntries,
    decodeEntries,
    newestEntries,
    rowNumbers,
    newerBytes,
    countEntries,
    NumberKey (..),
    NumberVal (..),
    AddrOutKey (..),
    BestKey (..),
    BlockKey (..),
    BlockTxsKey (..),
    TxIdChunk (..),
    txIdChunks,
    chunkTxIds,
    chunkTxIdsIn,
    BalKey (..),
    TokBalKey (..),
    HolderKey (..),
    TokBalVal (..),
    defaultTokBalVal,
    addTokBalVal,
    addReceived,
    CatTxKey (..),
    CatOutKey (..),
    HeightKey (..),
    HeightVal (..),
    MemSummary (..),
    PoolTokens (..),
    CategorySummary (..),
    SpenderKey (..),
    SpenderVal (..),
    TxKey (..),
    decodeTxKey,
    UnspentKey (..),
    VersionKey (..),
    BlockFileKey (..),
    BlockFileVal (..),
    BlockModeKey (..),
    LeftForGoodKey (..),
    BlockMode (..),
    TxPlacesKey (..),
    TxPlaces (..),
    txPlaces,
    txPlace,
    BalVal (..),
    defaultBalVal,
    valToBalance,
    balanceToVal,
    addBalVal,
    UnspentVal (..),
    toUnspent,
    unspentToVal,
    valToUnspent,
    OutVal (..),
    expectByte,
  )
where

import Control.DeepSeq (NFData)
import Control.Monad (forM_, replicateM, unless, void)
import Data.Bits
  ( complement,
    countLeadingZeros,
    shift,
    shiftL,
    shiftR,
    (.&.),
    (.|.),
  )
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe qualified as BU
import Data.Bytewise
  ( BigEndian,
    Get,
    Put,
    Serial (..),
    getBE,
    getByteString,
    getBytes,
    putBE,
    putByteString,
    putWith,
    remaining,
    runPut,
  )
import Data.Hashable (Hashable)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word16, Word32, Word64, Word8)
import Database.RocksDB.Query (Key, KeyValue)
import Foreign.Ptr (Ptr, plusPtr)
import Foreign.Storable (pokeByteOff)
import GHC.Generics (Generic)
import Haskoin
  ( Address,
    BlockHash,
    BlockHeight,
    KnownNetwork,
    Net,
    OutPoint (..),
    Satoshi (..),
    TxHash,
    eitherToMaybe,
    getLengthBytes,
    getList,
    putLengthBytes,
    putList,
    scriptToAddressBS,
  )
import Haskoin.Store.BlockHead (BlockHead, txIdChunk)
import Haskoin.Store.Data
  ( Balance (..),
    BlockRef,
    TxRef (..),
    Unspent (..),
  )
import Haskoin.Store.Database.Small (runGetSmall)
import Haskoin.Store.NodeFiles (Place (..))

-- | Key of a row of the history of an address, in the @addr-tx@ column
-- family: the address and a span, the number of a transaction shifted
-- right by the span bits ('Haskoin.Store.Database.Reader.spanBits'). The
-- span is written in three bytes with every bit turned, so that the newest
-- span of an address sorts first. Its value is a t'HistoryRow': the
-- entries of the address in that span.
--
-- The key has no id of a transaction: a number names one transaction of
-- the main chain, found by the block that holds it (under t'NumberKey'), and the
-- id is in the row of that block
-- ('Haskoin.Store.Database.Query.getTxIdsAt').
data AddrTxKey (n :: Net)
  = -- | the row of an address and a span, which is also where a scan of
    -- the address starts at a span; a span is below 2^24
    AddrTxKey !(Address n) !Word32
  | -- | short key that matches all rows of an address
    AddrTxKeyA !(Address n)
  | -- | short key that matches the rows of every address
    AddrTxKeyS
  deriving (Show, Eq, Ord, Generic, Hashable)

instance (KnownNetwork n) => Serial (AddrTxKey n) where
  -- 0x05 · Address · ~span (3 bytes)
  put (AddrTxKey a sp)
    | sp > maxSpan = error ("AddrTxKey: span " <> show sp <> " needs more than three bytes")
    | otherwise = do
        put (AddrTxKeyA a)
        let t = complement sp .&. maxSpan
        put @Word8 (fromIntegral (t `shiftR` 16))
        putBE @Word16 (fromIntegral (t .&. 0xffff))
  -- 0x05 · Address
  put (AddrTxKeyA a) = do
    put @Word8 0x05
    put a
  -- 0x05
  put AddrTxKeyS = put @Word8 0x05
  get = do
    expectByte 0x05
    a <- get
    hi <- get @Word8
    lo <- getBE @Word16
    let t = (fromIntegral hi `shiftL` 16) .|. fromIntegral lo :: Word32
    return (AddrTxKey a (complement t .&. maxSpan))

instance Key (AddrTxKey n)

instance KeyValue (AddrTxKey n) HistoryRow

-- | Read the first byte of a key, and fail unless it is the one given: the
-- byte that sets the keys of a type apart from all others.
expectByte :: Word8 -> Get ()
expectByte b = do
  a <- get @Word8
  unless (a == b) $ fail ("Expected the byte " <> show b <> " of a key, got " <> show a)

-- | The bytes of the key of the rows of a span (@encode@ of an t'AddrTxKey'),
-- for an address given by its bytes (@encode@ of the address, as the
-- address lists of a key hold them), made with one copy. A @Put@ starts a
-- buffer of kilobytes for each key, which costs more than the lookup of
-- the key in a multi-get of the thousands of addresses of a key
-- ('Haskoin.Store.Database.Query.getSpanEntries').
addrTxKeyBytes :: Word32 -> ByteString -> ByteString
addrTxKeyBytes sp
  | sp > maxSpan = error ("AddrTxKey: span " <> show sp <> " needs more than three bytes")
  | otherwise = \a -> BS.concat [BS.singleton 0x05, a, suffix]
  where
    t = complement sp .&. maxSpan
    suffix = BS.pack [fromIntegral (t `shiftR` 16), fromIntegral (t `shiftR` 8), fromIntegral t]

-- | The largest span that a key holds: three bytes.
maxSpan :: Word32
maxSpan = 0xffffff

-- | The value of a row of a history (under t'AddrTxKey'): its entries as
-- 'encodeEntries' writes them, and as the merge operator of @addr-tx@
-- joins them ("Haskoin.Store.Database.Merge"). Kept as bytes, since only
-- the span of the key says what numbers they are: 'decodeEntries'.
newtype HistoryRow = HistoryRow ByteString
  deriving stock (Show, Eq, Ord, Generic)

instance Serial HistoryRow where
  put (HistoryRow b) = putByteString b
  get = HistoryRow <$> (remaining >>= getBytes)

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
-- front, and the merge operator of @addr-tx@ puts the entries of a new
-- block in front of a row ("Haskoin.Store.Database.Merge"). Each entry is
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
  let lows = VU.unfoldrExactN n (\at -> (low at, entryEnd bytes at)) 0
      ordered = VU.and (VU.zipWith (>) lows (VU.drop 1 lows))
  if
    | VU.any (\l -> l `shiftR` bits /= 0) lows ->
        Left ("entry of a history: low bits outside a span of " <> show bits <> " bits")
    | not ordered -> Left "entries of a history out of order"
    | otherwise -> Right (VU.map (base .|.) lows)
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

-- | Key of the block that holds a number, in the column family @number@:
-- the number of the first transaction of a block of the main chain, in
-- five bytes with every bit turned, so that the newest block sorts first.
-- A seek to the key of any number lands on the block that holds it. The
-- value is a t'NumberVal'.
newtype NumberKey = NumberKey Word64
  deriving stock (Show, Eq, Ord, Generic)
  deriving anyclass (Hashable)

instance Serial NumberKey where
  -- 0x1f · ~first (5 bytes)
  put (NumberKey n)
    | n > maxNumber = error ("NumberKey: number " <> show n <> " needs more than five bytes")
    | otherwise = do
        put @Word8 0x1f
        let t = complement n .&. maxNumber
        put @Word8 (fromIntegral (t `shiftR` 32))
        putBE @Word32 (fromIntegral (t .&. 0xffffffff))
  get = do
    expectByte 0x1f
    hi <- get @Word8
    lo <- getBE @Word32
    let t = (fromIntegral hi `shiftL` 32) .|. fromIntegral lo :: Word64
    return (NumberKey (complement t .&. maxNumber))

instance Key NumberKey

instance KeyValue NumberKey NumberVal

-- | The largest number that a key of the @number@ family holds: five bytes.
maxNumber :: Word64
maxNumber = 0xffffffffff

-- | The block of the main chain whose first transaction has the number of
-- the key (see t'NumberKey'): its height and its hash.
data NumberVal = NumberVal
  { height :: !BlockHeight,
    hash :: !BlockHash
  }
  deriving (Show, Eq, Ord, Generic, NFData)

instance Serial NumberVal where
  -- height (4) · block hash (32)
  put v = putBE @Word32 v.height >> put v.hash
  get = NumberVal <$> getBE @Word32 <*> get

-- | Database key for an address output.
data AddrOutKey (n :: Net)
  = -- | full key
    AddrOutKey !(Address n) !BlockRef !OutPoint
  | -- | short key for all spent or unspent outputs
    AddrOutKeyA !(Address n)
  | -- | short key for the outputs of an address at a position in the chain
    AddrOutKeyB !(Address n) !BlockRef
  | -- | short key for the outputs of every address
    AddrOutKeyS
  deriving (Show, Eq, Ord, Generic, Hashable)

instance (KnownNetwork n) => Serial (AddrOutKey n) where
  -- 0x06 · StoreAddr · BlockRef · OutPoint

  put (AddrOutKey a b p) = do
    put (AddrOutKeyB a b)
    put p
  -- 0x06 · StoreAddr · BlockRef
  put (AddrOutKeyB a b) = do
    put (AddrOutKeyA a)
    put b
  -- 0x06 · StoreAddr
  put (AddrOutKeyA a) = do
    put @Word8 0x06
    put a
  -- 0x06
  put AddrOutKeyS = put @Word8 0x06
  get = do
    expectByte 0x06
    AddrOutKey <$> get <*> get <*> get

instance Key (AddrOutKey n)

-- | Value of an unspent output of an address: amount in satoshi (8 bytes,
-- most significant first) and output script (its length in 8 bytes, most
-- significant first, then its bytes).
data OutVal = OutVal !Word64 !ByteString
  deriving (Show, Read, Eq, Ord, Generic, Hashable)

instance Serial OutVal where
  put (OutVal v s) = putBE @Word64 v >> putLengthBytes s
  get = OutVal <$> getBE @Word64 <*> getLengthBytes

instance KeyValue (AddrOutKey n) OutVal

-- | Transaction database key.
data TxKey
  = -- | key of a transaction
    TxKey !TxHash
  | -- | short key that matches transactions whose hash starts with these six
    -- bytes; see 'decodeTxKey'
    TxKeyS !(Word32, Word16)
  deriving (Show, Read, Eq, Ord, Generic, Hashable)

instance Serial TxKey where
  -- 0x02 · TxHash
  put (TxKey h) = do
    put @Word8 0x02
    put h
  -- 0x02 · six bytes, most significant first
  put (TxKeyS (a, b)) = do
    put @Word8 0x02
    putBE @Word32 a
    putBE @Word16 b
  get = do
    expectByte 0x02
    TxKey <$> get

-- | Split a short numeric transaction identifier, as used by the Blockchain.info
-- compatibility API, into the first six bytes of the transaction hash and the
-- five high bits of the seventh byte. Only the low 53 bits of the identifier
-- are used.
decodeTxKey :: Word64 -> ((Word32, Word16), Word8)
decodeTxKey i =
  let masked = i .&. 0x001fffffffffffff
      wb = masked `shift` 11
   in ((fromIntegral (wb `shiftR` 32), fromIntegral (wb `shiftR` 16)), fromIntegral (wb `shiftR` 8))

instance Key TxKey

-- | The record of a confirmed transaction is where it is in the chain: the
-- height of its block and its position there. Its bytes, and the outputs
-- that it spends, are in the node's files ("Haskoin.Store.Database.Bodies").
-- It is written when a block confirms the transaction, and deleted when
-- the block is reverted.
instance KeyValue TxKey BlockRef

-- | Unspent output database key.
data UnspentKey
  = -- | key of an unspent output
    UnspentKey !OutPoint
  deriving (Show, Read, Eq, Ord, Generic, Hashable)

instance Serial UnspentKey where
  -- 0x09 · TxHash · Index (4 bytes, most significant first)
  put (UnspentKey OutPoint {hash = h, index = i}) = do
    put @Word8 0x09
    put h
    putBE @Word32 i
  get = do
    expectByte 0x09
    h <- get
    i <- getBE @Word32
    return $ UnspentKey OutPoint {hash = h, index = i}

instance Key UnspentKey

instance KeyValue UnspentKey UnspentVal

-- | Build an t'Unspent' from an address output entry. Returns 'Nothing' for a short key.
toUnspent :: AddrOutKey n -> OutVal -> Maybe (Unspent n)
toUnspent (AddrOutKey address block outpoint) (OutVal value script) =
  -- the key holds the address that 'scriptToAddressBS' gave the script
  -- when the output was indexed: no need to parse the script again
  Just
    Unspent
      { block = block,
        value = Satoshi value,
        script = script,
        outpoint = outpoint,
        address = Just address
      }
toUnspent _ _ = Nothing

-- | What the mempool does at an address, added up: what the pool of the
-- fleet gives for an address ("Haskoin.Store.Fleet.Pool.Decide"), so that its
-- balance is one read however many transactions touch it.
--
-- It is a function of the transactions of the pool that touch the address,
-- and of nothing else: not of the chain. Whether an output that the pool
-- spends is one of the chain or one that the pool made is the difference
-- between @spent@ and @both@, and @both@ only changes when one of the two
-- transactions enters or leaves the pool. So the summary stays right when
-- a block confirms some transactions and not others.
data MemSummary = MemSummary
  { -- | mempool transactions that touch the address
    txs :: !Word64,
    -- | amount of the outputs that the mempool pays to the address
    paid :: !Word64,
    -- | number of those outputs
    paidCount :: !Word64,
    -- | amount of the outputs of the address that the mempool spends
    spent :: !Word64,
    -- | number of those outputs
    spentCount :: !Word64,
    -- | amount of the outputs that the mempool both pays and spends
    both :: !Word64,
    -- | number of those outputs
    bothCount :: !Word64
  }
  deriving (Show, Read, Eq, Ord, Generic, Hashable, NFData)

-- | Seven numbers of 8 bytes, most significant first, in the order of the
-- fields.
instance Serial MemSummary where
  put v = mapM_ (putBE @Word64) [v.txs, v.paid, v.paidCount, v.spent, v.spentCount, v.both, v.bothCount]
  get =
    MemSummary
      <$> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64

-- | What the mempool does to the tokens of one category at one address,
-- added up, as the pool of the fleet keeps it
-- ("Haskoin.Store.Fleet.Pool.Decide"): what a token
-- balance of the chain needs to become one with the mempool.
--
-- Unlike t'MemSummary', it does not add up what is paid and what is spent
-- and take off what is both. Every output that holds tokens is counted at
-- most once: as free, while the pool makes it and does not use it up, or
-- as spent, while the pool uses it up and the chain made it. So no sum is
-- ever more than the tokens that exist, which a supply of the largest
-- amount that moves twice in the pool would be otherwise. The amount paid
-- is the exception, as the chain's amount received is.
data PoolTokens = PoolTokens
  { -- | mempool transactions that move tokens of the category at the
    -- address
    txs :: !Word64,
    -- | fungible tokens of the outputs that the mempool makes and does not
    -- use up
    free :: !Word64,
    -- | non-fungible tokens of those outputs
    freeNfts :: !Word64,
    -- | number of those outputs
    freeOutputs :: !Word64,
    -- | fungible tokens of the outputs of the chain that the mempool uses
    -- up
    spent :: !Word64,
    -- | non-fungible tokens of those outputs
    spentNfts :: !Word64,
    -- | number of those outputs
    spentOutputs :: !Word64,
    -- | fungible tokens of all the outputs that the mempool makes, as the
    -- amount received of the chain counts them
    received :: !Word64
  }
  deriving (Show, Read, Eq, Ord, Generic, Hashable, NFData)

-- | Eight numbers of 8 bytes, most significant first, in the order of the
-- fields.
instance Serial PoolTokens where
  put v =
    mapM_
      (putBE @Word64)
      [v.txs, v.free, v.freeNfts, v.freeOutputs, v.spent, v.spentNfts, v.spentOutputs, v.received]
  get =
    PoolTokens
      <$> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64
      <*> getBE @Word64

-- | What the mempool does to the tokens of one category, as the pool of the
-- fleet keeps it: enough to know whether a list of the category needs to
-- read the pool.
data CategorySummary = CategorySummary
  { -- | mempool transactions that move tokens of the category
    txs :: !Word64,
    -- | outputs that the mempool makes and does not use up
    free :: !Word64,
    -- | outputs of the chain that the mempool uses up
    spent :: !Word64
  }
  deriving (Show, Read, Eq, Ord, Generic, Hashable, NFData)

-- | Three numbers of 8 bytes, most significant first, in the order of the
-- fields.
instance Serial CategorySummary where
  put v = putBE @Word64 v.txs >> putBE @Word64 v.free >> putBE @Word64 v.spent
  get = CategorySummary <$> getBE @Word64 <*> getBE @Word64 <*> getBE @Word64

-- | Key of the input of a block that spends an output of the chain, in
-- the @spender@ column family: the place in the chain of the transaction
-- that made the output, and the number of the output. The value, a
-- t'SpenderVal', is the input. An output that no block spends has no key.
--
-- = Why by places
--
-- A place in the chain is 9 bytes where an id is 32, and names one
-- transaction of the main chain, whose id is in the row of its block
-- ('Haskoin.Store.Database.Query.getTxIdsAt'). With a key for each output,
-- a spend is one put and a revert one delete, and nothing is merged.
--
-- The import of a block knows the place of the transaction of each output
-- that it spends: the unspent output has it. A reader that has an id reads
-- its place first, under t'TxKey'.
--
-- The keys of the outputs of a transaction are next to each other, so all
-- its spenders can also be read with one scan of their common prefix,
-- which is what the prefix of the column family is.
data SpenderKey
  = -- | the spender of an output: the place of its transaction, and its
    -- number
    SpenderKey !BlockRef !Word32
  | -- | short key that matches the spent outputs of a transaction
    SpenderKeyS !BlockRef
  deriving (Show, Read, Eq, Ord, Generic, Hashable)

instance Serial SpenderKey where
  -- 0x10 · BlockRef · output
  put (SpenderKey b i) = do
    put (SpenderKeyS b)
    putBE @Word32 i
  -- 0x10 · BlockRef
  put (SpenderKeyS b) = do
    put @Word8 0x10
    put b
  get = do
    expectByte 0x10
    SpenderKey <$> get <*> getBE @Word32

instance Key SpenderKey

instance KeyValue SpenderKey SpenderVal

-- | The input of a block that spends an output: the place in the chain of
-- its transaction (nine bytes), and its number (four, most significant
-- first).
data SpenderVal = SpenderVal
  { block :: !BlockRef,
    index :: !Word32
  }
  deriving (Show, Eq, Generic)

instance Serial SpenderVal where
  put v = put v.block >> putBE @Word32 v.index
  get = SpenderVal <$> get <*> getBE @Word32

-- | Block entry database key.
newtype BlockKey = BlockKey BlockHash
  deriving stock (Show, Read, Eq, Ord, Generic)
  deriving anyclass (Hashable)

instance Serial BlockKey where
  -- 0x01 · BlockHash
  put (BlockKey h) = do
    put @Word8 0x01
    put h
  get = do
    expectByte 0x01
    BlockKey <$> get

instance Key BlockKey

instance KeyValue BlockKey BlockHead

-- | Key of a chunk of the ids of the transactions of a block, in the column
-- family of the blocks: the hash of the block and the number of the chunk,
-- from 0. Chunk @k@ holds the ids of the positions from @k * 'txIdChunk'@,
-- 'txIdChunk' of them, or the rest in the last chunk. A block of @n@
-- transactions has @ceiling (n \/ 'txIdChunk')@ chunks, whose count is in
-- its t'BlockHead'. Written beside the head, in the same batch, and never
-- deleted: a block that leaves the main chain keeps its ids.
data BlockTxsKey
  = -- | the key of a chunk of a block
    BlockTxsKey !BlockHash !Word32
  deriving stock (Show, Eq, Ord, Generic)
  deriving anyclass (Hashable)

instance Serial BlockTxsKey where
  -- 0x1e · BlockHash · chunk (four bytes, most significant first), so that
  -- the chunks of a block are in their order
  put (BlockTxsKey h k) = put @Word8 0x1e >> put h >> putBE @Word32 k
  get = do
    expectByte 0x1e
    BlockTxsKey <$> get <*> getBE @Word32

instance Key BlockTxsKey

instance KeyValue BlockTxsKey TxIdChunk

-- | The ids of a chunk of transactions of a block, in its order: their 32
-- bytes each, one after the other, as a list of ids would have them
-- without its count.
newtype TxIdChunk = TxIdChunk ByteString
  deriving stock (Show, Eq, Generic)

instance Serial TxIdChunk where
  put (TxIdChunk bytes) = putByteString bytes
  get = TxIdChunk <$> (remaining >>= getBytes)

-- | The chunks of the ids of a block, in its order, with their numbers.
txIdChunks :: [TxHash] -> [(Word32, TxIdChunk)]
txIdChunks = zip [0 ..] . map (TxIdChunk . runPut . mapM_ put) . chunks
  where
    chunks [] = []
    chunks hs = let (a, b) = splitAt txIdChunk hs in a : chunks b

-- | The ids of a chunk, or 'Left' for bytes that are not a whole number
-- of ids.
chunkTxIds :: TxIdChunk -> Either String [TxHash]
chunkTxIds (TxIdChunk bytes)
  | BS.length bytes `mod` 32 /= 0 = Left "a chunk of ids is not a whole number of ids"
  | otherwise = runGetSmall (replicateM (BS.length bytes `div` 32) get) bytes

-- | The ids of so many positions of a chunk from one, counted in the
-- chunk, or 'Left' if the chunk does not have them all: only their bytes
-- are read, not those of the rest of the chunk.
chunkTxIdsIn :: Int -> Int -> TxIdChunk -> Either String [TxHash]
chunkTxIdsIn from n (TxIdChunk bytes)
  | from < 0 || n < 0 || 32 * (from + n) > BS.length bytes = Left "a chunk of ids does not have the positions asked"
  | otherwise = runGetSmall (replicateM n get) (BS.take (32 * n) (BS.drop (32 * from) bytes))

-- | Key of the places of the records of a block in the block files
-- ("Haskoin.Store.BlockFiles"), in the column family of the blocks.
data BlockFileKey
  = -- | the key of a block
    BlockFileKey !BlockHash
  deriving stock (Show, Eq, Ord, Generic)
  deriving anyclass (Hashable)

instance Serial BlockFileKey where
  -- 0x17 · BlockHash
  put (BlockFileKey h) = put @Word8 0x17 >> put h
  get = do
    expectByte 0x17
    BlockFileKey <$> get

instance Key BlockFileKey

instance KeyValue BlockFileKey BlockFileVal

-- | Where the records of a block are, as @CBlockIndex@ of Bitcoin Core
-- keeps it (@nFile@, @nDataPos@, @nUndoPos@): the place of its block
-- record, and of its undo record if it has one, which is in the undo file
-- of the same number. Each place starts after the frame of its record,
-- and the size of an undo record does not count its checksum. The genesis
-- block has no undo record.
data BlockFileVal = BlockFileVal
  { block :: !Place,
    undo :: !(Maybe Place)
  }
  deriving stock (Show, Eq, Generic)

instance Serial BlockFileVal where
  put v = do
    putPlace v.block
    case v.undo of
      Nothing -> put @Word8 0
      Just u -> put @Word8 1 >> putBE @Word32 (fromIntegral u.offset) >> putBE @Word32 (fromIntegral u.size)
    where
      putPlace p = mapM_ (putBE @Word32 . fromIntegral) [p.file, p.offset, p.size]
  get = do
    file <- int
    block <- Place file <$> int <*> int
    get @Word8 >>= \case
      0 -> return BlockFileVal {block, undo = Nothing}
      1 -> (\o n -> BlockFileVal {block, undo = Just (Place file o n)}) <$> int <*> int
      _ -> fail "Not a place of an undo record"
    where
      int = fromIntegral <$> getBE @Word32

-- | Key of where the store reads its blocks from, t'BlockMode', in the
-- default column family. Written once, by the first start of a store or
-- by the bootstrap that filled the database.
data BlockModeKey = BlockModeKey
  deriving stock (Show, Eq, Ord, Generic)
  deriving anyclass (Hashable)

instance Serial BlockModeKey where
  -- 0x1a
  put BlockModeKey = put @Word8 0x1a
  get = do
    expectByte 0x1a
    return BlockModeKey

instance Key BlockModeKey

instance KeyValue BlockModeKey BlockMode

-- | Key of the first block file of the node that may not be left for
-- good, in the default column family: the node writes no block in any
-- file below it, even after an unclean stop, and every place below it is
-- durable ("Haskoin.Store.Node.Watch"). The value is the number of the
-- file, 4 bytes, most significant first. Written by the bootstrap and by
-- the follower as the watch of the node's files sees flushes; read at a
-- start, so that the watch walks only the files from it, and the check of
-- the store's chain looks only at the blocks that may be above it. A
-- database without it has every file walked and every block checked.
data LeftForGoodKey = LeftForGoodKey
  deriving stock (Show, Eq, Ord, Generic)
  deriving anyclass (Hashable)

instance Serial LeftForGoodKey where
  -- 0x1d
  put LeftForGoodKey = put @Word8 0x1d
  get = do
    expectByte 0x1d
    return LeftForGoodKey

instance Key LeftForGoodKey

-- | The number of the file, most significant byte first: persist writes a
-- plain 'Word32' least significant first.
instance KeyValue LeftForGoodKey (BigEndian Word32)

-- | Where the store reads its blocks from: the files of the node that it
-- follows, read where they are, its blocks folder, then its block index,
-- as absolute paths. Every place of t'BlockFileKey' is in that folder: a
-- store cannot change it without building its database again
-- (@docs\/shared-files.md@).
--
-- The first byte of the value is 1.
data BlockMode
  = SharedFilesMode !FilePath !FilePath
  deriving stock (Show, Eq, Generic)

instance Serial BlockMode where
  put = \case
    SharedFilesMode blocks index -> put @Word8 1 >> path blocks >> path index
    where
      path p = do
        let bytes = encodeUtf8 (T.pack p)
        putBE @Word32 (fromIntegral (BS.length bytes))
        putByteString bytes
  get =
    get @Word8 >>= \case
      1 -> SharedFilesMode <$> path <*> path
      _ -> fail "Not the place of a node's block files"
    where
      path = getBE @Word32 >>= getByteString . fromIntegral >>= either (fail . show) (return . T.unpack) . decodeUtf8'

-- | Key of where each transaction of a block starts in the records of the
-- block in the node's files, t'TxPlaces', in the column family of the
-- blocks. Written in the batch of the import of the block, beside its
-- t'BlockFileKey' ('Haskoin.Store.Logic.importBlockAt'), and left as it
-- is when the block is reverted, as the records are.
data TxPlacesKey
  = -- | the key of a block
    TxPlacesKey !BlockHash
  deriving stock (Show, Eq, Ord, Generic)
  deriving anyclass (Hashable)

instance Serial TxPlacesKey where
  -- 0x1b · BlockHash
  put (TxPlacesKey h) = put @Word8 0x1b >> put h
  get = do
    expectByte 0x1b
    TxPlacesKey <$> get

instance Key TxPlacesKey

instance KeyValue TxPlacesKey TxPlaces

-- | Where each transaction of a block starts: in the bytes of the block,
-- and in the undo data of the block, the list of the coins that it spends.
-- With the places of the two records, a t'BlockFileVal', the bytes of one
-- transaction and its coins are one read each, of their own size: the
-- next one starts where they end, and the last ones end with their record.
--
-- The value is eight bytes a transaction, in the order of the block: the
-- offset in the block (four bytes, most significant first), then the
-- offset in the undo data (four, the same). The coinbase spends nothing:
-- its offset in the undo data is where the list of the second transaction
-- starts, or the end of the undo data, so that it has no bytes there. The
-- value is read where it is ('txPlace'), not decoded whole: a block of
-- thousands of transactions is read for one of them.
newtype TxPlaces = TxPlaces ByteString
  deriving stock (Show, Eq, Generic)

instance Serial TxPlaces where
  put (TxPlaces bytes) = putByteString bytes
  get = TxPlaces <$> (remaining >>= getBytes)

-- | The places of the transactions of a block, in its order: the offset
-- of each in the block, and of its coins in the undo data.
txPlaces :: [(Word32, Word32)] -> TxPlaces
txPlaces offsets = TxPlaces (runPut (forM_ offsets (\(t, c) -> putBE @Word32 t >> putBE @Word32 c)))

-- | The places of the transaction of a position in its block: its offset
-- in the block, and the offset of its coins in the undo data.
txPlace :: TxPlaces -> Int -> Maybe (Word32, Word32)
txPlace (TxPlaces bytes) i
  | i < 0 || 8 * i + 8 > BS.length bytes = Nothing
  | otherwise = Just (word (8 * i), word (8 * i + 4))
  where
    word at = BS.foldl' (\acc w -> acc * 256 + fromIntegral w) 0 (BS.take 4 (BS.drop at bytes))

-- | Block height database key.
newtype HeightKey = HeightKey BlockHeight
  deriving stock (Show, Read, Eq, Ord, Generic)
  deriving anyclass (Hashable)

instance Serial HeightKey where
  -- 0x03 · BlockHeight (4 bytes, most significant first)
  put (HeightKey h) = do
    put @Word8 0x03
    putBE @Word32 h
  get = do
    expectByte 0x03
    HeightKey <$> getBE @Word32

instance Key HeightKey

instance KeyValue HeightKey HeightVal

-- | The hashes of the blocks at a height: their count (8 bytes, most
-- significant first), then their 32 bytes each.
newtype HeightVal = HeightVal [BlockHash]
  deriving stock (Show, Eq, Ord, Generic)

instance Serial HeightVal where
  put (HeightVal hs) = putList put hs
  get = HeightVal <$> getList get

-- | Address balance database key.
data BalKey (n :: Net)
  = -- | key of the balance of an address
    BalKey !(Address n)
  deriving (Show, Eq, Ord, Generic, Hashable)

instance (KnownNetwork n) => Serial (BalKey n) where
  -- 0x04 · Address
  put (BalKey a) = do
    put @Word8 0x04
    put a
  get = do
    expectByte 0x04
    BalKey <$> get

instance Key (BalKey n)

instance KeyValue (BalKey n) BalVal

-- | Key of the tokens of one category that an address holds, in the column
-- family @tok-bal@ (CashTokens, @docs\/cashtokens.md@). The same values are
-- kept under t'HolderKey' too, category first, to list the holders of a
-- category.
data TokBalKey (n :: Net)
  = -- | the tokens of a category at an address
    TokBalKey !(Address n) !TxHash
  | -- | short key that matches the token balances of an address
    TokBalKeyA !(Address n)
  deriving (Show, Eq, Ord, Generic, Hashable)

instance (KnownNetwork n) => Serial (TokBalKey n) where
  -- 0x13 · Address · category
  put (TokBalKey a c) = put (TokBalKeyA a) >> put c
  -- 0x13 · Address
  put (TokBalKeyA a) = put @Word8 0x13 >> put a
  get = do
    expectByte 0x13
    TokBalKey <$> get <*> get

instance Key (TokBalKey n)

instance KeyValue (TokBalKey n) TokBalVal

-- | Key of the tokens of a category at an address, category first, in the
-- column family @holder@: the holders of a category are a scan of its
-- prefix. Written with the same values as t'TokBalKey'.
data HolderKey (n :: Net)
  = -- | the tokens of a category at an address
    HolderKey !TxHash !(Address n)
  | -- | short key that matches the holders of a category
    HolderKeyC !TxHash
  deriving (Show, Eq, Ord, Generic, Hashable)

instance (KnownNetwork n) => Serial (HolderKey n) where
  -- 0x14 · category · Address
  put (HolderKey c a) = put @Word8 0x14 >> put c >> put a
  -- 0x14 · category
  put (HolderKeyC c) = put @Word8 0x14 >> put c
  get = do
    expectByte 0x14
    HolderKey <$> get <*> get

instance Key (HolderKey n)

instance KeyValue (HolderKey n) TokBalVal

-- | The tokens of a category that an address holds in the chain: five
-- numbers, as a t'BalVal' has, so that a merge operator of the same format
-- adds them ("Haskoin.Store.Database.Merge"). The tokens in the mempool are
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
-- of two sets of differences, as the merge operator of the tokens adds them
-- ('Haskoin.Store.Database.Merge.tokenOperator'): the first four numbers
-- modulo 2^64, so that a number goes down by adding its two's complement,
-- and the amount received with 'addReceived', which stops at 2^64 - 1.
--
-- No difference ever takes from the amount received: the import adds an
-- output's amount and nothing else, and a revert reads the value and writes
-- it whole. So the amount received is a sum of numbers that are none of
-- them below zero, and a sum that stops at a ceiling gives the same however
-- the records are grouped and ordered, as RocksDB may group them.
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
-- ceiling, whichever is smaller. The merge operator of the tokens, in C,
-- does the same (@cbits\/haskoin_store_merge.c@).
addReceived :: Word64 -> Word64 -> Word64
addReceived a b
  | s < a = maxBound
  | otherwise = s
  where
    s = a + b

-- | Database key of a transaction that moved tokens of a category, in the
-- column family @cat-tx@: as t'AddrTxKey', with the category in place of
-- the address.
data CatTxKey
  = -- | a transaction of a category
    CatTxKey !TxHash !TxRef
  | -- | short key that matches the transactions of a category
    CatTxKeyC !TxHash
  | -- | short key that matches the transactions of a category at a position
    -- in the chain
    CatTxKeyB !TxHash !BlockRef
  deriving (Show, Eq, Ord, Generic, Hashable)

instance Serial CatTxKey where
  -- 0x15 · category · BlockRef · TxHash
  put (CatTxKey c TxRef {block = b, txid = t}) = put (CatTxKeyB c b) >> put t
  -- 0x15 · category · BlockRef
  put (CatTxKeyB c b) = put (CatTxKeyC c) >> put b
  -- 0x15 · category
  put (CatTxKeyC c) = put @Word8 0x15 >> put c
  get = do
    expectByte 0x15
    c <- get
    b <- get
    t <- get
    return $ CatTxKey c TxRef {block = b, txid = t}

instance Key CatTxKey

instance KeyValue CatTxKey ()

-- | Database key of an unspent output that holds tokens of a category, in
-- the column family @cat-out@: as t'AddrOutKey', with the category in place
-- of the address.
data CatOutKey
  = -- | an unspent output of a category
    CatOutKey !TxHash !BlockRef !OutPoint
  | -- | short key that matches the unspent outputs of a category
    CatOutKeyC !TxHash
  | -- | short key that matches the unspent outputs of a category at a
    -- position in the chain
    CatOutKeyB !TxHash !BlockRef
  deriving (Show, Read, Eq, Ord, Generic, Hashable)

instance Serial CatOutKey where
  -- 0x16 · category · BlockRef · OutPoint
  put (CatOutKey c b p) = put (CatOutKeyB c b) >> put p
  -- 0x16 · category · BlockRef
  put (CatOutKeyB c b) = put (CatOutKeyC c) >> put b
  -- 0x16 · category
  put (CatOutKeyC c) = put @Word8 0x16 >> put c
  get = do
    expectByte 0x16
    CatOutKey <$> get <*> get <*> get

instance Key CatOutKey

instance KeyValue CatOutKey OutVal

-- | Key for best block in database.
data BestKey = BestKey
  deriving (Show, Read, Eq, Ord, Generic, Hashable)

instance Serial BestKey where
  -- 0x00 × 32
  put BestKey = putByteString (BS.replicate 32 0x00)
  get = do
    b <- getBytes 32
    unless (b == BS.replicate 32 0x00) $ fail "Not the key of the best block"
    return BestKey

instance Key BestKey

instance KeyValue BestKey BlockHash

-- | Key for database version.
data VersionKey = VersionKey
  deriving (Eq, Show, Read, Ord, Generic, Hashable)

instance Serial VersionKey where
  -- 0x0a
  put VersionKey = put @Word8 0x0a
  get = do
    expectByte 0x0a
    return VersionKey

instance Key VersionKey

-- | The version, most significant byte first: persist writes a plain
-- 'Word32' least significant first.
instance KeyValue VersionKey (BigEndian Word32)

-- | Balance of an address as stored in the database. The address itself is in
-- the key.
--
-- The value is the five numbers, each of eight bytes with the most
-- significant first: forty bytes.
--
-- The column family has merge records too, which
-- the import of a block writes instead of reading a balance to change it
-- ("Haskoin.Store.Database.Merge"). A merge record is of this type and
-- these bytes, with five differences in place of the five numbers: each is
-- added to its number modulo 2^64, so that a number goes down by the two's
-- complement of what is taken off. RocksDB adds them up when the balance
-- is read ('addBalVal' is the same sum), and a reader never sees one.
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
-- or of two sets of differences: each number modulo 2^64. It is what the
-- merge operator of the column family does
-- ('Haskoin.Store.Database.Merge.balanceOperator').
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

-- | Unspent output as stored in the database. The outpoint is in the key.
data UnspentVal = UnspentVal
  { -- | block or mempool position of the transaction
    block :: !BlockRef,
    -- | amount in satoshi
    value :: !Word64,
    -- | output script
    script :: !ByteString
  }
  deriving (Show, Read, Eq, Ord, Generic, Hashable, NFData)

-- | The position (as t'BlockRef' writes it), the amount (8 bytes, most
-- significant first) and the script (its length in 8 bytes, most
-- significant first, then its bytes).
instance Serial UnspentVal where
  put v = put v.block >> putBE @Word64 v.value >> putLengthBytes v.script
  get = UnspentVal <$> get <*> getBE @Word64 <*> getLengthBytes

-- | Split an t'Unspent' into its key and its stored value.
unspentToVal :: Unspent n -> (OutPoint, UnspentVal)
unspentToVal u = (u.outpoint, UnspentVal {block = u.block, value = u.value.get, script = u.script})

-- | Build an t'Unspent' from its outpoint and stored value, decoding the address from the script.
valToUnspent :: (KnownNetwork n) => OutPoint -> UnspentVal -> Unspent n
valToUnspent outpoint v =
  Unspent
    { block = v.block,
      outpoint,
      value = Satoshi v.value,
      script = v.script,
      address = eitherToMaybe (scriptToAddressBS v.script)
    }
