{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.UnspentMark
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Which funding records of a bucket name an unspent output: what the
-- mark kernel of step 4 of the first build must answer.
--
-- == The problem
--
-- A funding record of step 2 names its output by the number of its
-- transaction and by its position among the outputs of its block
-- ('Haskoin.Store.Settled.Scan.BuildRecord.FundingRecord'). Step 3 leaves one
-- bit for each output number ("Haskoin.Store.Settled.Build.SpendersFiles").
-- The output number is the number of the first output of the block of
-- the transaction, plus the position. Mainnet has 3.7 billion funding
-- records, and the mark kernel in C handles each once
-- ("Haskoin.Store.Settled.Kernel.Mark").
--
-- This module is the same work as a slow, pure function,
-- 'markFundings'. It says what is right: the tests compare the kernel
-- with it, and it is the place to read what each refusal means.
--
-- == The rules
--
-- A t'ChainBlocks' says where each block of the chain starts among the
-- transactions and among the outputs. The block of a record is the last
-- one whose first transaction is not above the transaction of the
-- record. A record whose output has its bit set gets the mark of an
-- unspent output, the top bit of the first byte of its amount, and
-- nothing else of it changes.
--
-- Every record is checked, because a record that does not fit the
-- chain says that the files of the build are not those of one chain.
-- The marking stops at the first record that is wrong, with a
-- t'MarkRefusal'. A record that is wrong in several ways gets the first
-- refusal in the order of the constructors.
module Haskoin.Store.Settled.Build.UnspentMark
  ( -- * The blocks of a chain
    ChainBlocks (..),
    wellFormed,
    chainOutputs,

    -- * What the marking answers
    MarkRefusal (..),
    Marks (..),

    -- * The marking
    outputOf,
    markFundings,

    -- * The records of the scan
    fundingSize,
    historySize,
  )
where

import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Store.Settled.Build.SpendersFiles (isUnspent)

-- | Bytes of a funding record of a bucket.
fundingSize :: Int
fundingSize = 48

-- | Bytes of a history record of a bucket.
historySize :: Int
historySize = 16

-- | Where the blocks of a chain start among its transactions and among
-- its outputs, in the order of the heights.
data ChainBlocks = ChainBlocks
  { -- | The number of the first transaction of each block. It starts
    -- at 0 and rises: a block has a transaction at least.
    firstTxs :: !(VS.Vector Word32),
    -- | the count of the transactions of the chain
    txCount :: !Int,
    -- | The number of the first output of each block, then the count of
    -- the outputs of the chain: one number more than the blocks. It
    -- starts at 0 and does not fall.
    firstOutputs :: !(VS.Vector Word64)
  }
  deriving (Eq, Show)

-- | Whether the numbers are those of a chain: a block at least, the
-- first transaction of each block above the one before and below the
-- count of the chain, and first outputs that do not fall, one more
-- than the blocks, both from 0. The marking takes no other numbers.
wellFormed :: ChainBlocks -> Bool
wellFormed blocks =
  count >= 1
    && VS.length blocks.firstOutputs == count + 1
    && VS.head blocks.firstTxs == 0
    && VS.head blocks.firstOutputs == 0
    && VS.and (VS.zipWith (<) blocks.firstTxs (VS.drop 1 blocks.firstTxs))
    && fromIntegral (VS.last blocks.firstTxs) < blocks.txCount
    && VS.and (VS.zipWith (<=) blocks.firstOutputs (VS.drop 1 blocks.firstOutputs))
  where
    count = VS.length blocks.firstTxs

-- | The count of the outputs of a chain: the bits of step 3 have one
-- bit for each.
chainOutputs :: ChainBlocks -> Word64
chainOutputs blocks = VS.last blocks.firstOutputs

-- | Why a funding record was not marked.
data MarkRefusal
  = -- | the number of its transaction is not below the count of the
    -- transactions of the chain
    NoTransaction
  | -- | its position is not below the count of the outputs of the
    -- block of its transaction
    NoOutput
  | -- | Its amount has its most significant bit set: it is marked
    -- already, or it is no amount.
    Marked
  deriving (Eq, Show, Enum, Bounded)

-- | What a marking answers.
data Marks = Marks
  { -- | the records, those with an unspent output marked, up to the
    -- record that was refused
    records :: !ByteString,
    -- | the count of the records that were marked
    marked :: !Int,
    -- | the rank of the first record that was refused, and why
    stop :: !(Maybe (Int, MarkRefusal))
  }
  deriving (Eq, Show)

-- | The number in this many bytes at an offset of a string, most
-- significant byte first.
numberAt :: Int -> ByteString -> Int -> Word64
numberAt size bytes at = BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) 0 (BS.take size (BS.drop at bytes))

-- | The output number of the output at a position among the outputs of
-- the block of a transaction number, for blocks that are well formed.
outputOf :: ChainBlocks -> Word32 -> Word32 -> Either MarkRefusal Word64
outputOf blocks tx position
  | fromIntegral tx >= blocks.txCount = Left NoTransaction
  | fromIntegral position >= outputs VS.! (block + 1) - outputs VS.! block = Left NoOutput
  | otherwise = Right (outputs VS.! block + fromIntegral position)
  where
    outputs = blocks.firstOutputs
    -- The last block whose first transaction is not above the number
    block = VS.length (VS.takeWhile (<= tx) blocks.firstTxs) - 1

-- | Marks the funding records of a string whose output has its bit set
-- in the bits of the unspent outputs of the chain, for blocks that are
-- well formed. Bytes after the last whole record are left as they are.
markFundings :: ChainBlocks -> ByteString -> ByteString -> Marks
markFundings blocks bits fundings = go 0 0 []
  where
    count = BS.length fundings `div` fundingSize
    rest = BS.drop (count * fundingSize) fundings
    go rank marked done
      | rank >= count = Marks (BS.concat (reverse (rest : done))) marked Nothing
      | otherwise = case answer of
          Left refusal -> Marks (BS.concat (reverse (BS.drop at fundings : done))) marked (Just (rank, refusal))
          Right True -> go (rank + 1) (marked + 1) (BS.take 20 record <> BS.cons (BS.index record 20 .|. 0x80) (BS.drop 21 record) : done)
          Right False -> go (rank + 1) marked (record : done)
      where
        at = rank * fundingSize
        record = BS.take fundingSize (BS.drop at fundings)
        answer = do
          output <- outputOf blocks (fromIntegral (numberAt 4 record 12)) (fromIntegral (numberAt 4 record 16))
          if BS.index record 20 >= 0x80 then Left Marked else Right (isUnspent bits output)
