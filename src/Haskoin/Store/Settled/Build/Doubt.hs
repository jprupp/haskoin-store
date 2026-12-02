{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.Doubt
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The undo record of a block whose record the files of the node do not
-- settle: a block of a 'Haskoin.Validation.NodeFiles.ChainMap.Doubt'.
--
-- == The problem
--
-- Two blocks of one block file with the same parent and the same count
-- of transactions have undo records that the checksum does not tell
-- apart. The map of the chain gives each of them one of the records, by
-- the order in which they came, and lists both records as a doubt. The
-- record that the map gave a block of the main chain can be the one of
-- its rival.
--
-- == The design
--
-- The scan settles it with the content of the block. The scanner kernel
-- accepts an undo record for a block only when it has one output for
-- each input, heights that are not above the block, and amounts that
-- pay for every transaction. So the block is scanned alone with each
-- record of the doubt, the one that the map gave first:
--
-- * one record is accepted, or several that give the same records: it
--   is the record of the block;
-- * none is accepted: the block keeps the record of the map, and its
--   scan refuses it, which stops the build with that refusal;
-- * several are accepted and give records that differ: the two rival
--   blocks have transactions of the same shape, and the scan cannot
--   tell which outputs this block spends. Two rivals that each spend
--   one output in one transaction are such blocks. The chain then
--   tells.
--
-- == The chain tells
--
-- Undo data says, for each input of its block, which block made the
-- output that the input spends, its amount and its script. The block
-- says which transaction made it, and which of its outputs it is. So
-- undo data makes 'claims' about the chain, and the undo data of the
-- block is the one whose every claim the chain holds ('holdsClaims'):
-- the block of the chain at that height has that transaction, with that
-- output. This reads a block for each height that the undo data names,
-- and decodes it whole, so it is for the doubts that the scan leaves,
-- which are few.
--
-- A record that passes was not written for a rival that spends other
-- outputs: an amount or a script would differ. When no record passes,
-- or several that differ, the build stops, since it must not guess.
--
-- This is pure: the caller gives the scan of the block with a record,
-- and the blocks of the chain.
module Haskoin.Store.Settled.Build.Doubt
  ( -- * By the scan
    Settled (..),
    settleUndo,

    -- * By the chain
    Claim (..),
    claims,
    holdsClaims,
  )
where

import Data.ByteString (ByteString)
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Word (Word64)
import Haskoin.Block.Common (Block (..), BlockHeight)
import Haskoin.Store.Settled.Kernel.ScanRecords (UndoPlace)
import Haskoin.Validation.Common (Utxo (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), TxOut (..), txHash)

-- | What the records of a doubt give for one block.
data Settled
  = -- | the record of the block
    Settled !UndoPlace
  | -- | No record of the doubt is accepted for the block.
    NoneAccepted
  | -- | These records are accepted, and do not give the same records.
    Unsettled ![UndoPlace]
  deriving (Eq, Show)

-- | The undo record of a block among the records that it can have, the
-- one that the map of the chain gave it first. The function is the scan
-- of the block with a record: its records, or nothing when the scanner
-- refuses.
settleUndo :: (Eq records) => (UndoPlace -> Maybe records) -> [UndoPlace] -> Settled
settleUndo scanWith places = case [(place, records) | place <- nub places, Just records <- [scanWith place]] of
  [] -> NoneAccepted
  accepted@((place, records) : others)
    | all ((== records) . snd) others -> Settled place
    | otherwise -> Unsettled (map fst accepted)

-- | What undo data says of the chain, for one input of its block.
data Claim = Claim
  { -- | the height of the block that made the output
    height :: !BlockHeight,
    -- | whether the coinbase of that block made it
    coinbase :: !Bool,
    -- | the transaction that made it, and the index of the output
    spent :: !OutPoint,
    -- | its amount, in satoshis
    amount :: !Word64,
    -- | its script
    script :: !ByteString
  }
  deriving (Eq, Show)

-- | What undo data says of the chain if it is the undo data of this
-- block: a claim for each input but the one of the coinbase, in the
-- order of the block. 'Nothing' when the undo data has not one output
-- for each of these inputs.
claims :: Block -> [[Utxo]] -> Maybe [Claim]
claims block undo
  | map (length . (.inputs)) spenders /= map length undo = Nothing
  | otherwise =
      Just
        [ Claim output.height output.coinbase input.outpoint output.output.value output.output.script
        | (tx, outputs) <- zip spenders undo,
          (input, output) <- zip tx.inputs outputs
        ]
  where
    spenders = drop 1 block.txs

-- | Whether a block has the output of each of these claims: a
-- transaction with that id, which is the coinbase or not as the claim
-- says, and whose output at that index has that amount and that script.
-- The block is the one of the chain at the height of the claims.
holdsClaims :: Block -> [Claim] -> Bool
holdsClaims block = all holds
  where
    made = Map.fromList [(txHash tx, (rank == 0, tx.outputs)) | (rank, tx) <- zip [0 :: Int ..] block.txs]
    holds claim = case Map.lookup claim.spent.hash made of
      Just (first, outputs)
        | first == claim.coinbase,
          output : _ <- drop (fromIntegral claim.spent.index) outputs ->
            output.value == claim.amount && output.script == claim.script
      _ -> False
