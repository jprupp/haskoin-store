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
-- the ids of its transactions, which are kept apart, in the slots of the
-- block in the file @txs.dat@ ("Haskoin.Store.Database.Rocks.TxSlots").
--
-- Most reads of a block want its height, its header or its time, and a
-- block of 20,000 transactions has 640 KB of ids. The row of a block is a
-- hundred bytes or so whatever the size of the block, and an answer that
-- lists the ids of a block reads them a page at a time.
module Haskoin.Store.BlockHead
  ( BlockHead (..),
    headOf,
    withTxIds,
  )
where

import Data.Bytewise (Serial (..), getBE, putBE)
import Data.Word (Word32, Word64, Word8)
import GHC.Generics (Generic)
import Haskoin (BlockHeader, BlockHeight, Satoshi (..), TxHash, getInteger, putInteger)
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
    -- | the slot of its first transaction in the file @txs.dat@
    -- ("Haskoin.Store.Database.Rocks.TxSlots"): the slots of a block follow each
    -- other, and a block is given fresh ones each time it is connected
    slot :: !Word64,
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
-- transaction (64 bits) and its slot (64 bits) after it.
instance Serial BlockHead where
  put b = do
    putBE @Word32 b.height
    put @Word8 (if b.main then 1 else 0)
    putInteger b.work
    put b.header
    putBE @Word32 b.size
    putBE @Word32 b.weight
    putBE @Word64 (fromIntegral b.count)
    putBE @Word64 b.first
    putBE @Word64 b.slot
    putBE @Word64 b.outputs
    putBE @Word64 b.fee
    putBE @Word64 b.subsidy
  get = do
    height <- getBE @Word32
    main <-
      get @Word8 >>= \case
        0 -> return False
        1 -> return True
        _ -> fail "BlockHead: not a Bool"
    work <- getInteger
    header <- get
    size <- getBE @Word32
    weight <- getBE @Word32
    n <- getBE @Word64
    count <-
      if n <= fromIntegral (maxBound :: Int)
        then return (fromIntegral n)
        else fail "BlockHead: count too large"
    first <- getBE @Word64
    slot <- getBE @Word64
    outputs <- getBE @Word64
    fee <- getBE @Word64
    subsidy <- getBE @Word64
    return BlockHead {..}

-- | What the database keeps of a block under its key, given the number of
-- its first transaction and its slot.
headOf :: Word64 -> Word64 -> BlockData n -> BlockHead
headOf first slot BlockData {..} =
  BlockHead {count = length txs, outputs = outputs.get, fee = fee.get, subsidy = subsidy.get, ..}

-- | A block whole, from its head and the ids of its transactions, in the
-- order of the block.
withTxIds :: BlockHead -> [TxHash] -> BlockData n
withTxIds BlockHead {..} txs =
  BlockData {outputs = Satoshi outputs, fee = Satoshi fee, subsidy = Satoshi subsidy, ..}
