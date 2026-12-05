{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Read.Confirmed
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Ported from haskoin-indexer (MIT, the same authors), module
-- @Haskoin.Indexer.Settled.Confirmed@, to the types and the files of the
-- store: see @docs\/settled-api.md@.
--
-- The confirmed chain as the readers of blocks and of transactions see
-- it: the settled files alone, or the settled files with the tip layer
-- above them.
--
-- == The problem
--
-- A transaction of the tip layer is read as a settled one is: its block
-- in the node's files, the place of the transaction in the block, its
-- spent outputs in the undo data, and the spenders of its outputs. Only
-- the source of a few small facts differs: the entry of its block, the
-- place of the transaction, the spender of an output, and the
-- transactions whose id starts with 8 given bytes. The settled files
-- hold them for the settled blocks, and the tip layer in memory for the
-- blocks above.
--
-- == The design
--
-- The readers of "Haskoin.Store.Settled.Read.Txs",
-- "Haskoin.Store.Settled.Read.Blocks" and
-- "Haskoin.Store.Settled.Read.Addresses" take these facts from a
-- t'Confirmed', and nothing else of the index but the reads of the
-- node's files and of the address files. 'settledOnly' gives the facts
-- of the settled files; @Haskoin.Indexer.Layers@ of haskoin-indexer gives them with the
-- tip layer joined. One reader then serves both layers, and an answer
-- that names a settled output spent at the tip, or a tip transaction
-- that spends a settled output, needs no code of its own.
--
-- The alternative, a reader for each layer, would write each answer
-- twice, and the join of the two layers once more.
module Haskoin.Store.Settled.Read.Confirmed
  ( Confirmed (..),
    settledOnly,
    settledTxids,
    settledTxidsIn,
  )
where

import Haskoin.Store.Attempt qualified as Attempt
import Data.ByteString (ByteString)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry, blockAt, heightOfHash, heightOfTx)
import Haskoin.Store.Settled.Files.Manifest (Manifest (..))
import Haskoin.Store.Settled.Files.Spenders (readSpenders)
import Haskoin.Store.Settled.Files.Txids (candidates, candidatesIn)
import Haskoin.Store.Settled.Files.Txs (readTxPlaces)
import Haskoin.Store.Settled.Scan.BuildRecord (IdPrefix, TxPlace)
import Haskoin.Store.Settled.Read.Index

-- | The facts of the confirmed chain that a reader asks: see the head of
-- the module. Each function answers for the blocks of the chain that it
-- covers, and as the settled files answer for the others: 'Nothing',
-- none, no spender.
data Confirmed = Confirmed
  { -- | the open index, for the reads of the node's files and of the
    -- address files
    index :: !Index,
    -- | the height of the best block of the chain
    best :: !BlockHeight,
    -- | the count of transactions of the chain
    txCount :: !Word32,
    -- | the entry of the block at a height of the chain
    entryAt :: BlockHeight -> Maybe BlockEntry,
    -- | the height of a block of the chain
    heightOfHash :: BlockHash -> Maybe BlockHeight,
    -- | the height of the block of a transaction, by its number
    heightOfTx :: Word32 -> Maybe BlockHeight,
    -- | The places of transactions, from the one of this number, so many
    -- of them at most, in one block: the two fields of @txs.dat@.
    txPlaces :: Word32 -> Int -> Lookup [TxPlace],
    -- | The spenders of outputs, from the one of this output number, so
    -- many of them: a transaction number, or 'Nothing' for an output that
    -- no transaction of the chain spends.
    spenders :: Word64 -> Int -> Lookup [Maybe Word32],
    -- | The numbers of the transactions whose id starts with these 8
    -- bytes, newest first. The caller compares the whole id.
    txids :: IdPrefix -> Lookup [Word32]
  }

-- | The confirmed chain of the settled files alone.
settledOnly :: Index -> Confirmed
settledOnly index =
  Confirmed
    { index,
      best = index.manifest.height,
      txCount = index.manifest.txCount,
      entryAt = blockAt index.blocks,
      heightOfHash = heightOfHash index.blocks,
      heightOfTx = heightOfTx index.blocks,
      txPlaces = \first count -> orDefect TxsFile =<< Attempt.io
            (readTxPlaces index.txs index.manifest.txCount first count),
      spenders = \first count -> orDefect SpendersFile =<< Attempt.io
            (readSpenders index.spenders index.manifest.txCount first count),
      txids = settledTxids index
    }

-- | The settled transactions whose 8 bytes of an id are from one string
-- to another, both included, with those bytes: those of the recent file,
-- then those of the base file, each in the order of 'candidatesIn'.
settledTxidsIn :: Index -> ByteString -> ByteString -> Lookup [(IdPrefix, Word32)]
settledTxidsIn index low high = do
  recent <- maybe (pure []) inFile index.txids.recent
  (recent <>) <$> inFile index.txids.base
  where
    inFile sorted = orDefect TxidsFile =<< Attempt.io (candidatesIn sorted.keys sorted.file low high)

-- | The settled transactions whose id starts with these 8 bytes, newest
-- first: those of the recent file, then those of the base file.
settledTxids :: Index -> IdPrefix -> Lookup [Word32]
settledTxids index prefix = do
  recent <- maybe (pure []) inFile index.txids.recent
  (recent <>) <$> inFile index.txids.base
  where
    inFile sorted = orDefect TxidsFile =<< Attempt.io (candidates sorted.keys sorted.file prefix)
