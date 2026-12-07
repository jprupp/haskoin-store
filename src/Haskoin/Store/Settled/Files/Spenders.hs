{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Spenders
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The file of spenders, @spenders.dat@: for each output of the chain up
-- to the end of a bootstrap, the transaction that spends it, and its
-- input.
--
-- == The problem
--
-- The bootstrap needs the spender of every output: for the unspent outputs
-- and balances that it writes, and for the spenders of the database. A
-- transaction names the outputs that it spends, and nothing in the chain
-- goes the other way.
--
-- == The format
--
-- A flat array: the record of output number N is the 8 bytes at offset 8
-- × N. The output number is the number of the first output of its block,
-- from the table of blocks, plus the position of the output in the block.
-- So the spenders of all the outputs of a block, or of a range of blocks,
-- are one range of the file and one read.
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 4    | the transaction number of the spender, or          |
-- |      |      | @ffffffff@ for an output that nothing spends       |
-- +------+------+----------------------------------------------------+
-- | 4    | 4    | the index of the input of the spender; nothing of  |
-- |      |      | use for an output that nothing spends              |
-- +------+------+----------------------------------------------------+
--
-- The numbers have their least significant byte first, on every machine,
-- as the numbers of the other flat files. The record is the part of a
-- range of the spend kernel as it is ("Haskoin.Store.Settled.Kernel.Spend"),
-- which writes both numbers, so that a spender is a key of the database
-- with no read of its transaction. Transaction number @ffffffff@
-- ('noSpender') is never used, since the count that follows it does not
-- fit in 4 bytes.
--
-- For mainnet at height 978,160: 4.04 billion outputs, 32.3 GB. The file
-- is read at a place and never held in memory.
module Haskoin.Store.Settled.Files.Spenders
  ( Spender (..),
    spenderSize,
    noSpender,
  )
where

import Data.Word (Word32, byteSwap32)
import Foreign.Storable (Storable (..))
import GHC.ByteOrder (ByteOrder (..), targetByteOrder)

-- | The spender of an output: the number of its transaction, and the index
-- of its input there.
data Spender = Spender
  { -- | the number of the transaction, or 'noSpender'
    tx :: !Word32,
    -- | the index of the input in that transaction
    input :: !Word32
  }
  deriving (Eq, Show)

-- | The 8 bytes of a record, each number with its least significant byte
-- first on any processor: the layout of the part of a range of the spend
-- kernel.
instance Storable Spender where
  sizeOf _ = spenderSize
  alignment _ = 1
  peek p = Spender <$> (fromLittle <$> peekByteOff p 0) <*> (fromLittle <$> peekByteOff p 4)
  poke p spender = pokeByteOff p 0 (fromLittle spender.tx) >> pokeByteOff p 4 (fromLittle spender.input)

-- | A number of 4 bytes read with the least significant first, as the
-- processor has it, and back.
fromLittle :: Word32 -> Word32
fromLittle = case targetByteOrder of
  LittleEndian -> id
  BigEndian -> byteSwap32

-- | Bytes of a record.
spenderSize :: Int
spenderSize = 8

-- | What a record holds as the transaction of an output that nothing
-- spends.
noSpender :: Word32
noSpender = maxBound
