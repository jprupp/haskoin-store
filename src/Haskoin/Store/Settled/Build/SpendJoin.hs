{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.SpendJoin
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the join of step 3 of the first build must answer, for one range
-- of heights: from the spend records of the range, the spender of each
-- of its outputs.
--
-- == The problem
--
-- A spend record of step 2 names the output that an input spends as the
-- node's files do: the height of the block that made it, the first 8
-- bytes of the id of its transaction, and its index in that transaction
-- ('Haskoin.Store.Settled.Scan.BuildRecord.SpendRecord'). The file of
-- spenders wants the number of the output in the chain. The chain has
-- 3.6 billion spend records, and the spend kernel in C handles each
-- once ("Haskoin.Store.Settled.Kernel.Spend").
--
-- This module is the same join as a slow, pure function,
-- 'rangeSpenders', with maps where the kernel has a table of its own
-- making. It says what is right: the tests compare the kernel with it,
-- and it is the place to read what each refusal means.
--
-- == The rules
--
-- The work is done for one range of heights at a time: a t'RangeBlocks'
-- says where the transactions and the outputs of each of its blocks
-- start. A record names the transaction of the block of its height
-- that has its start of id, and the output of that transaction at its
-- index. The number of its spender goes to the place of that output.
--
-- Every record is checked, because this is where undo data that does
-- not fit its chain shows up, which the scanner of step 2 cannot see.
-- The join stops at the first record that is wrong, with a
-- t'SpendRefusal'.
-- A record that is wrong in several ways gets the first refusal in the
-- order of the constructors.
--
-- == Two transactions with the same start of id
--
-- The start of an id does not name a transaction. Two of the same range
-- can share it: by chance once in a few thousand chains of the size of
-- mainnet, by the work of somebody who looks for such a pair, which is
-- 2^32 hashes, and in the two pairs of coinbase transactions of 2010
-- that have the same id whole.
--
-- The height of the record tells them apart when they are in two
-- blocks, which is the case of the coinbases of 2010: the undo data
-- gives the height of the later one, since it took the place of the
-- earlier one in the node's set of unspent outputs. Two transactions of
-- one block that share the start of their id are /twins/. The join
-- stops at a record that names twins, and places nothing for it
-- ('Twins'): the caller reads the whole ids in the node's files
-- ("Haskoin.Store.Settled.Build.Twins").
module Haskoin.Store.Settled.Build.SpendJoin
  ( -- * The blocks of a range
    RangeBlocks (..),
    wellFormed,
    blockCount,
    rangeTxs,
    rangeOutputs,

    -- * What the join answers
    IndexError (..),
    mostOutputs,
    Stop (..),
    SpendRefusal (..),
    RangeError (..),

    -- * The join
    rangeSpenders,
  )
where

import Control.Monad (foldM, unless, when, zipWithM)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.Settled.Files.Spenders (noSpender)
import Haskoin.Store.Settled.Scan.BuildRecord (IdPrefix, SpendRecord (..), TxPlace (..))

-- | Where the blocks of a range of heights start among the transactions
-- and the outputs of the range. Each array has one number for each
-- block, in the order of the heights, and one more: the count of the
-- whole range. The numbers are counted from the first transaction and
-- from the first output of the range, so they start at 0, and they
-- rise.
data RangeBlocks = RangeBlocks
  { -- | the height of the first block of the range
    firstHeight :: !BlockHeight,
    -- | the first transaction of each block
    txStarts :: !(VS.Vector Word64),
    -- | the first output of each block
    outputStarts :: !(VS.Vector Word64)
  }
  deriving (Eq, Show)

-- | Whether the arrays of a range have a number for each block and one
-- more, at least one, start at 0 and rise.
wellFormed :: RangeBlocks -> Bool
wellFormed blocks =
  VS.length blocks.txStarts >= 1
    && VS.length blocks.txStarts == VS.length blocks.outputStarts
    && rising blocks.txStarts
    && rising blocks.outputStarts
  where
    rising numbers = VS.head numbers == 0 && VS.and (VS.zipWith (<=) numbers (VS.drop 1 numbers))

-- | The count of the blocks of a range.
blockCount :: RangeBlocks -> Int
blockCount blocks = max 0 (VS.length blocks.txStarts - 1)

-- | The count of the transactions of a range.
rangeTxs :: RangeBlocks -> Int
rangeTxs blocks = if VS.null blocks.txStarts then 0 else fromIntegral (VS.last blocks.txStarts)

-- | The count of the outputs of a range: the records of its part of the
-- file of spenders.
rangeOutputs :: RangeBlocks -> Int
rangeOutputs blocks = if VS.null blocks.outputStarts then 0 else fromIntegral (VS.last blocks.outputStarts)

-- | Why the transactions of a range cannot be joined with anything.
data IndexError
  = -- | The arrays of the blocks are not 'wellFormed', or the starts of
    -- the ids or the places are not one for each transaction of the
    -- range.
    BadLayout
  | -- | The transaction at this rank of the range has its first output
    -- after the one of the next transaction of its block, or after the
    -- last output of the block: the file of transactions is not the one
    -- of this chain.
    BadPlace !Int
  | -- | The transaction at this rank has more outputs than the kernel
    -- counts for one ('mostOutputs'), or its first output is 2^40
    -- outputs or more after the first one of the range. No block of a
    -- chain of today comes near.
    TooLarge !Int
  deriving (Eq, Show)

-- | The most outputs of a transaction that the kernel counts:
-- 8,388,607. A block of 4 million bytes has fewer than half a million.
mostOutputs :: Word64
mostOutputs = 0x7fffff

-- | Why the join stopped before the last record.
data Stop
  = -- | the record is wrong: the build cannot go on
    Refused !SpendRefusal
  | -- | The block of the record has several transactions with the start
    -- of id of the record: the whole ids tell which one is spent. The
    -- record is not placed.
    Twins
  deriving (Eq, Show)

-- | What is wrong with a spend record. A record that is wrong in
-- several ways gets the first of these, and a record that names twins
-- is stopped for that before the last two are looked at.
data SpendRefusal
  = -- | The height of the record is not one of the range: the record is
    -- in the file of another range.
    HeightOutside
  | -- | The number of the spender is not below the count of the
    -- transactions of the chain.
    UnknownSpender
  | -- | The block at the height of the record has no transaction with
    -- that start of id.
    NoTransaction
  | -- | The transaction has no output with the index of the record.
    NoOutput
  | -- | Another record gave the output a spender already: the number of
    -- that transaction.
    SpentTwice !Word32
  deriving (Eq, Show)

-- | Why a join gives no spenders.
data RangeError
  = NotIndexed !IndexError
  | -- | the join stopped at the record of this rank
    Stopped !Int !Stop
  deriving (Eq, Show)

-- | A transaction of a range as a spend record needs it: the rank of
-- its first output among the outputs of the range, and the count of its
-- outputs.
data Made = Made !Word64 !Word64

-- | The spender of each output of a range, from the starts of the ids
-- and the places of its transactions, in the order of the chain, and
-- from its spend records: the number of the spender, or
-- 'Haskoin.Store.Settled.Files.Spenders.noSpender'. The second argument is
-- the count of the transactions of the whole chain.
--
-- A transaction with no output is not looked for: nothing spends from
-- it.
rangeSpenders :: RangeBlocks -> Word32 -> VS.Vector IdPrefix -> VS.Vector TxPlace -> VS.Vector SpendRecord -> Either RangeError (VS.Vector Word32)
rangeSpenders blocks chainTxs ids places spends = do
  unless (wellFormed blocks && VS.length ids == rangeTxs blocks && VS.length places == rangeTxs blocks) (Left (NotIndexed BadLayout))
  made <- either (Left . NotIndexed) Right (concat <$> mapM blockTxs [0 .. blockCount blocks - 1])
  let byBlock = Map.fromListWith (flip (<>)) [(key, [tx]) | (key, tx) <- made]
  spenders <- foldM (place byBlock) IntMap.empty (zip [0 ..] (VS.toList spends))
  pure (VS.generate (rangeOutputs blocks) (\output -> IntMap.findWithDefault noSpender output spenders))
  where
    start numbers block = numbers VS.! block
    -- The transactions of a block that have an output, each under its
    -- block and the start of its id, or the first one whose place is
    -- wrong
    blockTxs :: Int -> Either IndexError [((Int, IdPrefix), Made)]
    blockTxs block = concat <$> zipWithM one txs (drop 1 positions <> [outputs])
      where
        txs = [fromIntegral (start blocks.txStarts block) .. fromIntegral (start blocks.txStarts (block + 1)) - 1]
        positions = [fromIntegral (places VS.! tx).firstOutput | tx <- txs]
        base = start blocks.outputStarts block
        outputs = start blocks.outputStarts (block + 1) - base
        one tx next = do
          let position = fromIntegral (places VS.! tx).firstOutput
          when (next < position || next > outputs) (Left (BadPlace tx))
          when (next - position > mostOutputs || base + position >= 2 ^ (40 :: Int)) (Left (TooLarge tx))
          pure [((block, ids VS.! tx), Made (base + position) (next - position)) | next > position]
    -- The spenders with the one of a record more, or why the record
    -- stops the join
    place :: Map (Int, IdPrefix) [Made] -> IntMap Word32 -> (Int, SpendRecord) -> Either RangeError (IntMap Word32)
    place byBlock spenders (rank, spend) = do
      let block = fromIntegral spend.height - fromIntegral blocks.firstHeight :: Int
          stop :: Stop -> Either RangeError a
          stop = Left . Stopped rank
      when (block < 0 || block >= blockCount blocks) (stop (Refused HeightOutside))
      when (spend.spender >= chainTxs) (stop (Refused UnknownSpender))
      case Map.findWithDefault [] (block, spend.txid) byBlock of
        [] -> stop (Refused NoTransaction)
        [Made first count] -> do
          when (fromIntegral spend.output >= count) (stop (Refused NoOutput))
          let output = fromIntegral first + fromIntegral spend.output
          case IntMap.lookup output spenders of
            Just earlier -> stop (Refused (SpentTwice earlier))
            Nothing -> pure (IntMap.insert output spend.spender spenders)
        _ -> stop Twins
