{-# LANGUAGE DeriveAnyClass #-}
{-# OPTIONS_GHC -Wno-ambiguous-fields #-}

-- |
-- Module      : Haskoin.Store.Prepared
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A block worked out once for its import, from the block alone, and why an
-- import can fail.
module Haskoin.Store.Prepared
  ( ImportException (..),
    PreparedBlock (..),
    PreparedTx (..),
    prepareBlock,
    prevOuts,
  )
where

import Control.DeepSeq (NFData, force)
import Control.Exception (Exception, evaluate)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.Text qualified as T
import Data.Word (Word32)
import GHC.Generics (Generic)
import Haskoin
  ( Address,
    Block (..),
    KnownNetwork,
    Net,
    Network,
    OutPoint (..),
    TokenData (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    VarInt (..),
    doubleSHA256,
    eitherToMaybe,
    nullOutPoint,
    scriptToAddressBS,
    txHashToHex,
  )
import Haskoin.Store.Common (sortTxsWith)
import Haskoin.Store.Cores (onAllCores)
import Haskoin.Store.Data (scriptTokens)

-- | Reasons why an import can fail.
data ImportException
  = -- | the block does not build on the best block
    PrevBlockNotBest
  | -- | the transaction spends an output that is unknown or already spent
    Orphan
  | -- | a transaction of the block spends this output, which is not in the
    -- chain, or is spent already: by the chain, or earlier in the block
    OrphanInput !OutPoint
  | -- | the database has no best block, or it cannot be read
    BestBlockNotFound
  | -- | only the best block can be reverted
    BlockNotBest
  | -- | a transaction that should be in the database is not
    TxNotFound
  | -- | a transaction cannot be taken out while another one spends it
    TxSpent
  | -- | the node's files do not hold the block to revert, or its undo
    -- record: what it spent cannot be put back
    BlockNotInFiles
  | -- | the undo record of the block, which holds the coins that it spends,
    -- cannot be used, and what is wrong with it
    UndoNotRead !String
  deriving (Eq, Ord, Exception)

instance Show ImportException where
  show PrevBlockNotBest = "Previous block not best"
  show Orphan = "Orphan"
  show (OrphanInput o) =
    "Orphan: the block spends the output "
      <> T.unpack (txHashToHex o.hash)
      <> ":"
      <> show o.index
      <> ", which is not in the chain or is spent already"
  show BestBlockNotFound = "Best block not found"
  show BlockNotBest = "Block not best"
  show TxNotFound = "Transaction not found"
  show TxSpent = "Transaction is spent"
  show BlockNotInFiles = "Block not in the node's files"
  show (UndoNotRead why) = "The undo record of the block cannot be used: " <> why

-- | A transaction of a block with what its import needs of it, worked out
-- once, from the transaction alone.
data PreparedTx (n :: Net) = PreparedTx
  { tx :: !(Tx n),
    -- | its hash
    txid :: !TxHash,
    -- | the outputs that it spends, in the order of its inputs: none for a
    -- coinbase
    spends :: ![OutPoint],
    -- | the address of each of its outputs, for those that have one
    paid :: ![Maybe (Address n)],
    -- | the tokens of each of its outputs, for those that hold any
    -- (CashTokens, on Bitcoin Cash only)
    tokens :: ![Maybe TokenData],
    -- | bytes that it takes in a block, with its witness
    size :: !Int,
    -- | the same without its witness
    base :: !Int
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (NFData)

-- | A block with what its import needs of it, worked out once.
data PreparedBlock (n :: Net) = PreparedBlock
  { -- | its transactions, in its order
    txs :: ![PreparedTx n],
    -- | the same, each after those that it spends, with its position in
    -- the block ('Haskoin.Store.Common.sortTxs')
    ordered :: ![(Word32, PreparedTx n)],
    -- | bytes of the block
    size :: !Int,
    -- | weight of the block, as BIP 141 defines it
    weight :: !Int
  }
  deriving (Eq, Show)

-- | Work out what the import of a block needs of it, on all cores.
--
-- Each transaction is serialised once without its witness: the hash is
-- taken of those bytes, and their length is its part of the size of the
-- block. One with a witness is serialised once more for its length. The
-- size and the weight of the block are sums of those, with the header and
-- the count of transactions, instead of two more serialisations of the
-- whole block.
prepareBlock :: (KnownNetwork n) => Network n -> Block n -> IO (PreparedBlock n)
prepareBlock net b = do
  txs <- concat <$> onAllCores 2 16 (evaluate . force . map (prepareTx net)) b.txs
  let count = length txs
      overhead = B.length (encode b.header) + B.length (encode (VarInt (fromIntegral count)))
      base = overhead + sum (map (.base) txs)
      full = overhead + sum (map (.size) txs)
      ordered = sortTxsWith (.txid) (.tx) txs
  -- the sort is part of this stage
  _ <- evaluate (length ordered)
  return PreparedBlock {txs, ordered, size = full, weight = 3 * base + full}

-- | Work out what the import of a block needs of one of its transactions.
prepareTx :: forall n. (KnownNetwork n) => Network n -> Tx n -> PreparedTx n
prepareTx net tx =
  PreparedTx
    { tx,
      txid = TxHash (doubleSHA256 stripped),
      spends = prevOuts tx,
      paid = map (eitherToMaybe . scriptToAddressBS . (.script)) tx.outputs,
      tokens = map (scriptTokens net . (.script)) tx.outputs,
      size = if null tx.witness then B.length stripped else B.length (encode tx),
      base = B.length stripped
    }
  where
    -- what 'txHash' hashes
    stripped = encode (tx {witness = []} :: Tx n)

-- | Outputs spent by a transaction, without the null outpoint of a coinbase.
prevOuts :: Tx n -> [OutPoint]
prevOuts tx = filter (/= nullOutPoint) (map (.outpoint) tx.inputs)
