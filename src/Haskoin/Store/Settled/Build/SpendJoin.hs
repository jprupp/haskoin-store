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
-- of its outputs, and its input.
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
-- This module has the types of the join, and is the place to read what
-- each refusal means. @Haskoin.Store.Settled.Build.SpendJoinRules@ of the
-- tests is the same join as a slow, pure function, which the tests
-- compare the kernel with.
--
-- == The rules
--
-- The work is done for one range of heights at a time: a t'RangeBlocks'
-- says where the transactions and the outputs of each of its blocks
-- start. A record names the transaction of the block of its height
-- that has its start of id, and the output of that transaction at its
-- index. Its spender, with the index of its input, goes to the place of
-- that output.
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

    -- * What the join answers
    IndexError (..),
    Stop (..),
    SpendRefusal (..),
  )
where

import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHeight)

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
    -- counts for one, 8,388,607, or its first output is 2^40
    -- outputs or more after the first one of the range. No block of a
    -- chain of today comes near.
    TooLarge !Int
  deriving (Eq, Show)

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
