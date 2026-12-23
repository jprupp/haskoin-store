{-# LANGUAGE DeriveAnyClass #-}

-- |
-- Module      : Haskoin.Store.Database.Types
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Values that the store keeps beside the records of its folder: the tags
-- of the folder ("Haskoin.Store.Database.Schema"), the places of a block in
-- the node's files, and what the pool of the fleet adds up in Redis. The
-- values of the records ("Haskoin.Store.Database.Records") that the rest
-- of the store uses are given again here.
module Haskoin.Store.Database.Types
  ( -- * Histories, balances and outputs
    Entry (..),
    spanOf,
    entryOf,
    plusEntry,
    encodeEntries,
    decodeEntries,
    newestEntries,
    rowNumbers,
    newerBytes,
    countEntries,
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

    -- * What the pool adds up
    MemSummary (..),
    PoolTokens (..),
    CategorySummary (..),

    -- * The node's files
    BlockFileVal (..),
    BlockMode (..),
    TxPlaces (..),
    txPlaces,
    txPlace,

    -- * Numeric transaction identifiers
    decodeTxKey,
  )
where

import Control.DeepSeq (NFData)
import Control.Monad (forM_)
import Data.Bits (shift, shiftR, (.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise
  ( Serial (..),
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
import GHC.Generics (Generic)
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
    rowNumbers,
    spanOf,
    valToBalance,
  )
import Haskoin.Store.NodeFiles (Place (..))

-- | Split a short numeric transaction identifier, as used by the Blockchain.info
-- compatibility API, into the first six bytes of the transaction hash and the
-- five high bits of the seventh byte. Only the low 53 bits of the identifier
-- are used.
decodeTxKey :: Word64 -> ((Word32, Word16), Word8)
decodeTxKey i =
  let masked = i .&. 0x001fffffffffffff
      wb = masked `shift` 11
   in ((fromIntegral (wb `shiftR` 32), fromIntegral (wb `shiftR` 16)), fromIntegral (wb `shiftR` 8))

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

-- | Where the store reads its blocks from: the files of the node that it
-- follows, read where they are, its blocks folder, then its block index,
-- as absolute paths. Every place of a block is in that folder: a store
-- cannot change it without building its folder again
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
