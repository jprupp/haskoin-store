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
-- | 0x1d      | t'LeftForGoodKey'| the first block file of the node that is  |
-- |           |                  | not left for good (4 bytes)               |
-- +-----------+------------------+-------------------------------------------+
-- | 0x1f      | t'NumberKey'     | t'NumberVal': the block that holds a      |
-- |           |                  | number                                    |
-- +-----------+------------------+-------------------------------------------+
--
-- The values of t'BalKey' can also be written as merge records, which
-- RocksDB combines into the value: "Haskoin.Store.Database.Rocks.Merge". So can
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
-- of its transactions, which are in the file @txs.dat@ beside the
-- database, one record of a transaction a slot, with where it starts in
-- the records of its block ("Haskoin.Store.Database.Rocks.TxSlots"). The head
-- names the slot of the first transaction of the block. The prefixes
-- @0x1b@ and @0x1e@, which held the places and the ids of the
-- transactions of a block before version 34, are no longer used.
--
-- The database holds no transaction: the record of a confirmed transaction
-- under t'TxKey' says where it is in the chain, and its bytes and the
-- outputs that it spends are read in the node's block and undo files,
-- where the slots of its block say that they start
-- ("Haskoin.Store.Database.Rocks.Bodies"). The history of an address (under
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
import Control.Monad (forM_, unless)
import Data.Bits
  ( complement,
    shift,
    shiftL,
    shiftR,
    (.&.),
    (.|.),
  )
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise
  ( BigEndian,
    Get,
    Serial (..),
    getBE,
    getByteString,
    getBytes,
    putBE,
    putByteString,
    remaining,
    runPut,
  )
import Data.Hashable (Hashable)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import Data.Word (Word16, Word32, Word64, Word8)
import Database.RocksDB.Query (Key, KeyValue)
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
import Haskoin.Store.BlockHead (BlockHead)
import Haskoin.Store.Data
  ( BlockRef,
    TxRef (..),
    Unspent (..),
  )
import Haskoin.Store.Database.Records
  ( BalVal (..),
    Entry (..),
    OutVal (..),
    TokBalVal (..),
    addBalVal,
    addReceived,
    addTokBalVal,
    balanceToVal,
    countEntries,
    decodeEntries,
    defaultBalVal,
    defaultTokBalVal,
    encodeEntries,
    entryOf,
    newerBytes,
    newestEntries,
    plusEntry,
    putEntries,
    rowNumbers,
    spanOf,
    valToBalance,
  )
import Haskoin.Store.NodeFiles (Place (..))

-- | Key of a row of the history of an address, in the @addr-tx@ column
-- family: the address and a span, the number of a transaction shifted
-- right by the span bits ('Haskoin.Store.Database.Rocks.Reader.spanBits'). The
-- span is written in three bytes with every bit turned, so that the newest
-- span of an address sorts first. Its value is a t'HistoryRow': the
-- entries of the address in that span.
--
-- The key has no id of a transaction: a number names one transaction of
-- the main chain, found by the block that holds it (under t'NumberKey'), and the
-- id is in the row of that block
-- ('Haskoin.Store.Database.Rocks.Query.getTxIdsAt').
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
-- ('Haskoin.Store.Database.Rocks.Query.getSpanEntries').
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
-- joins them ("Haskoin.Store.Database.Rocks.Merge"). Kept as bytes, since only
-- the span of the key says what numbers they are: 'decodeEntries'.
newtype HistoryRow = HistoryRow ByteString
  deriving stock (Show, Eq, Ord, Generic)

instance Serial HistoryRow where
  put (HistoryRow b) = putByteString b
  get = HistoryRow <$> (remaining >>= getBytes)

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
-- the key (see t'NumberKey'): its height, its hash, and the slot of its
-- first transaction ("Haskoin.Store.Database.Rocks.TxSlots").
data NumberVal = NumberVal
  { height :: !BlockHeight,
    hash :: !BlockHash,
    slot :: !Word64
  }
  deriving (Show, Eq, Ord, Generic, NFData)

instance Serial NumberVal where
  -- height (4) · block hash (32) · slot (8)
  put v = putBE @Word32 v.height >> put v.hash >> putBE @Word64 v.slot
  get = NumberVal <$> getBE @Word32 <*> get <*> getBE @Word64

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
-- that it spends, are in the node's files ("Haskoin.Store.Database.Rocks.Bodies").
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
-- ('Haskoin.Store.Database.Rocks.Query.getTxIdsAt'). With a key for each output,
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
