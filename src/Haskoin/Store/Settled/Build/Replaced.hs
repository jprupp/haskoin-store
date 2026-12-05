{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.Replaced
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The transactions whose outputs a later transaction with the same id
-- replaced: their outputs are not unspent, though no input spends them.
--
-- == The problem
--
-- The node keeps the unspent outputs by the id of their transaction
-- and their index. Two transactions with one id make the same outputs:
-- when the first ones are not spent, the second ones take their place,
-- and the first ones are gone. Nothing can spend them, and they are in
-- no balance. Mainnet has two such pairs, of coinbase transactions of
-- 2010: the one of block 91,842 has the id of the one of block 91,812,
-- and the one of block 91,880 the id of the one of block 91,722. The
-- rules forbid it since 2012 (BIP 30), unless the first transaction is
-- spent whole, and since BIP 34 two coinbase transactions cannot have
-- one id.
--
-- Step 3 of the first build says that an output is unspent when no
-- input spends it ("Haskoin.Store.Settled.Build.Spenders"). So it leaves the
-- outputs of the two earlier transactions unspent: output numbers
-- 172,980 and 173,166. An address file made from these bits alone
-- would count such an output in the balance of its address, beside
-- the output that replaced it.
--
-- The four outputs of mainnet pay to a public key, which has no
-- address key: no funding record of step 2 names them, and no address
-- record holds them. The rule is there for the chain, not for these
-- two: the address file must be right whatever the script of such an
-- output is.
--
-- == The design
--
-- No height and no id of mainnet is written here. The rule is the one
-- of the node, on what the chain holds: a transaction is replaced when
-- a later transaction has its whole id ('replacedAmong'). Under the
-- rules of today the outputs of such a transaction are spent already,
-- so the rule changes nothing for them.
--
-- The files of the build have the first 8 bytes of each id only. Step 5
-- sorts them, and notes the transactions that share them, group by
-- group ("Haskoin.Store.Settled.Build.TxidsFiles"): four transactions on
-- mainnet. Step 4 reads the whole ids of these transactions in the
-- node's files ('nodeTx'), and takes the outputs of the replaced ones
-- out of its copy of the bits of step 3. The files of step 3 stay as
-- they are: its bits say which outputs have no spender, which is what
-- the file of spenders says too.
--
-- 'replacedTxs' takes the reader of the whole ids as an argument: the
-- rule is tested with ids that are made up, since no node makes two
-- transactions with one id any more.
--
-- Rejected: the rule in step 3, where the bits are made. Step 3 would
-- wait for step 5, and the two steps run at once. Rejected too: the
-- whole ids from step 2, which sees every transaction. Two ids that
-- are the same are in two blocks, which two tasks scan: only a sort
-- brings them together.
module Haskoin.Store.Settled.Build.Replaced
  ( -- * The rule
    replacedAmong,
    replacedTxs,
    twinsAmong,
    twinTxs,

    -- * The transactions of the node's files
    ChainTx (..),
    nodeTx,
  )
where

import Control.Exception (IOException, try)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.List (sort)
import Data.Serialize (decode)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (Block (..))
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), Blocks, blockAt, heightOfTx)
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder, readBlock)
import Haskoin.Transaction.Common (Tx (..), TxHash, txHash)

-- | The numbers of the transactions that are replaced, rising, among
-- transactions that are given by their number and their whole id: each
-- one whose id a transaction with a larger number has too.
replacedAmong :: [(Word32, TxHash)] -> [Word32]
replacedAmong txs = sort [number | (number, txid) <- txs, any (\(later, other) -> later > number && other == txid) txs]

-- | The numbers of the transactions that are replaced, rising, from
-- the groups of transactions that share the start of their id, with an
-- action that gives the whole id of a transaction number. The first
-- id that cannot be read ends it with its error.
replacedTxs :: (Monad m) => (Word32 -> m (Either e TxHash)) -> [[Word32]] -> m (Either e [Word32])
replacedTxs wholeId groups = fmap (sort . concat) . sequence <$> mapM ofGroup groups
  where
    ofGroup numbers = fmap (replacedAmong . zip numbers) . sequence <$> mapM wholeId numbers

-- | The numbers of the transactions, rising, among transactions that are
-- given by their number and their whole id, that share their id with
-- another: the replaced ones and those that replaced them. The address
-- records that hold one of them take the exact path of the readers
-- ("Haskoin.Store.Settled.Files.Manifest", "The keys of the exact
-- path"): the history of addresses gives an id once.
twinsAmong :: [(Word32, TxHash)] -> [Word32]
twinsAmong txs = sort [number | (number, txid) <- txs, any (\(other, id') -> other /= number && id' == txid) txs]

-- | 'twinsAmong' for the groups of transactions that share the start of
-- their id, as 'replacedTxs' takes them.
twinTxs :: (Monad m) => (Word32 -> m (Either e TxHash)) -> [[Word32]] -> m (Either e [Word32])
twinTxs wholeId groups = fmap (sort . concat) . sequence <$> mapM ofGroup groups
  where
    ofGroup numbers = fmap (twinsAmong . zip numbers) . sequence <$> mapM wholeId numbers

-- | What the node's files say of a transaction of the chain.
data ChainTx = ChainTx
  { -- | its whole id
    txid :: !TxHash,
    -- | the number of its first output
    firstOutput :: !Word64,
    -- | the count of its outputs
    outputs :: !Int
  }
  deriving (Eq, Show)

-- | The transaction with a number, read in the node's files at the
-- place that the table of blocks gives its block, or why it cannot be
-- read: the number is not one of the table, the file cannot be read,
-- or the bytes there are not that block.
nodeTx :: BlocksFolder -> Blocks -> Word32 -> IO (Either String ChainTx)
nodeTx node blocks number = case heightOfTx blocks number >>= blockAt blocks of
  Nothing -> pure (Left "the table of blocks has no block for it")
  Just entry -> do
    bytes <- try (readBlock node entry.block) :: IO (Either IOException ByteString)
    pure $ do
      block <- first show bytes >>= decode :: Either String Block
      if block.header /= entry.header
        then Left "the node's file holds another block at the place of its block"
        else case splitAt (fromIntegral (number - entry.firstTx)) block.txs of
          (before, tx : _) ->
            Right
              ChainTx
                { txid = txHash tx,
                  firstOutput = entry.firstOutput + fromIntegral (sum (map (length . (.outputs)) before)),
                  outputs = length tx.outputs
                }
          _ -> Left "its block has fewer transactions than the table of blocks says"
