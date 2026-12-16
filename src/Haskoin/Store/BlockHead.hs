{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.BlockHead
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A block as the database keeps it under its key: a t'BlockData' without
-- the ids of its transactions, which are kept apart, in chunks of
-- 'txIdChunk' ids ("Haskoin.Store.Database.Types", t'Haskoin.Store.Database.Types.BlockTxsKey').
--
-- Most reads of a block want its height, its header or its time, and a
-- block of 20,000 transactions has 640 KB of ids. The row of a block is a
-- hundred bytes or so whatever the size of the block, and an answer that
-- lists the ids of a block reads them a page at a time.
module Haskoin.Store.BlockHead
  ( BlockHead (..),
    headOf,
    withTxIds,
    txIdChunk,
  )
where

import Data.Bytes.Serial (deserialize, serialize)
import Data.Serialize (Serialize (..), getWord32be, getWord64be, putWord32be, putWord64be)
import Data.Word (Word32, Word64)
import GHC.Generics (Generic)
import Haskoin (BlockHeader, BlockHeight, TxHash, getInteger, putInteger)
import Haskoin.Store.Data (BlockData (..))

-- | A block without the ids of its transactions: the fields of a
-- t'BlockData', with the count of its transactions where the list was.
data BlockHead = BlockHead
  { -- | height of the block in the chain
    height :: !BlockHeight,
    -- | whether the block is in the main chain
    main :: !Bool,
    -- | accumulated work in that block
    work :: !Integer,
    -- | the header of the block
    header :: !BlockHeader,
    -- | size of the block, witnesses included
    size :: !Word32,
    -- | weight of the block
    weight :: !Word32,
    -- | how many transactions the block has
    count :: !Int,
    -- | the number of its first transaction: how many transactions the
    -- blocks before it in its chain have, 0 for the genesis block. The
    -- histories of the addresses name transactions by number
    -- ("Haskoin.Store.Database.Types", t'Haskoin.Store.Database.Types.AddrTxKey')
    first :: !Word64,
    -- | sum of the outputs of its transactions
    outputs :: !Word64,
    -- | sum of the fees of its transactions
    fee :: !Word64,
    -- | the subsidy of the block
    subsidy :: !Word64
  }
  deriving stock (Show, Eq, Generic)

-- | The encoding of a t'BlockData' in haskoin-core, with a count of 64
-- bits in place of the list of ids, and the number of the first
-- transaction (64 bits) after it.
instance Serialize BlockHead where
  put b = do
    putWord32be b.height
    serialize b.main
    putInteger b.work
    serialize b.header
    putWord32be b.size
    putWord32be b.weight
    putWord64be (fromIntegral b.count)
    putWord64be b.first
    putWord64be b.outputs
    putWord64be b.fee
    putWord64be b.subsidy
  get = do
    height <- getWord32be
    main <- deserialize
    work <- getInteger
    header <- deserialize
    size <- getWord32be
    weight <- getWord32be
    n <- getWord64be
    count <-
      if n <= fromIntegral (maxBound :: Int)
        then return (fromIntegral n)
        else fail "BlockHead: count too large"
    first <- getWord64be
    outputs <- getWord64be
    fee <- getWord64be
    subsidy <- getWord64be
    return BlockHead {..}

-- | What the database keeps of a block under its key, given the number of
-- its first transaction.
headOf :: Word64 -> BlockData -> BlockHead
headOf first BlockData {..} = BlockHead {count = length txs, ..}

-- | A block whole, from its head and the ids of its transactions, in the
-- order of the block.
withTxIds :: BlockHead -> [TxHash] -> BlockData
withTxIds BlockHead {..} txs = BlockData {..}

-- | How many ids one chunk of the ids of a block holds: 256, 8 KiB. The
-- last chunk of a block holds the rest.
txIdChunk :: Int
txIdChunk = 256
