-- |
-- Module      : Haskoin.Store.NodeFiles.Coin
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A coin as the undo files of a node write it, and what a block does to
-- the coins: the two types that the readers of the node's files
-- ("Haskoin.Store.NodeFiles") give, and that the writer of block files of
-- the tests takes.
--
-- They came from the validation of haskoin-core, which the store no longer
-- has: the node judges the blocks, and the store reads what it wrote. They
-- are the node's own records (@Coin@ of @coins.h@, the undo data of a
-- block), not rules of the chain, and nothing here checks one.
module Haskoin.Store.NodeFiles.Coin
  ( Utxo (..),
    CoinChanges (..),
    isCoin,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Network.Data (ChainFamily (..), Network (..))
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Transaction.Common (OutPoint, TxOut)

-- | An unspent output, with where it came from, as the undo data of a node
-- writes it: @Coin@ of @coins.h@ of the reference nodes. It is not named
-- so here because "Haskoin.Transaction.Builder" and
-- "Haskoin.Transaction.Judge" each have a @Coin@ already.
data Utxo = Utxo
  { -- | the output, as it is in the transaction that made it
    output :: !TxOut,
    -- | the height of the block that holds that transaction
    height :: !BlockHeight,
    -- | whether a coinbase transaction made it
    coinbase :: !Bool
  }
  deriving (Eq, Show)

-- | What a block does to the set of unspent outputs: enough to write its
-- undo record ('Haskoin.Store.NodeFiles.undoFromChanges') and to undo it.
--
-- Two coinbases of the main networks of both chains (blocks 91842 and
-- 91880) repeat earlier ones, and their coins replaced the earlier coins,
-- which the nodes lost for good.
data CoinChanges = CoinChanges
  { -- | the coins of earlier blocks that the block spends, in the order of
    -- the inputs that spend them. A coin that the block makes and spends
    -- itself is in neither list.
    spent :: ![(OutPoint, Utxo)],
    -- | the coins that the block makes and leaves unspent. An output that
    -- no input can ever spend is no coin, as in the nodes.
    created :: ![(OutPoint, Utxo)]
  }
  deriving (Eq, Show)

-- | Whether an output of this script is a coin of the set of a node: one
-- that can be spent (@CScript::IsUnspendable@ of both nodes: a script that
-- starts with @OP_RETURN@, or one of more than 10,000 bytes, is none). On
-- Bitcoin Cash the script is looked at after its token prefix, when it
-- has a valid one. The coinbase of the genesis block is no coin either,
-- which is for the caller to say: it knows the height.
isCoin :: Network -> ByteString -> Bool
isCoin net script = not (B.take 1 locking == B.singleton 0x6a || B.length locking > 10000)
  where
    locking = case net.chain of
      Bitcoin -> script
      BitcoinCash -> either (const script) snd (splitTokenData script)
