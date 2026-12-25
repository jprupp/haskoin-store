-- |
-- Module      : Haskoin.Store.Node.Spends
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The coins that a block spends, as the store's database knows them as of
-- the block's parent: what tells the block's undo record in the node's
-- files from that of a sibling ('Spends').
--
-- = The problem
--
-- The checksum of an undo record is the hash of the parent's hash and of
-- the undo data (@WriteBlockUndo@ of both nodes): it names the parent,
-- not the block. After a reorganisation between two blocks of one parent,
-- both records fit either block, and the stale one's comes first in the
-- file. The coins that the record holds are what tell them apart: those
-- of the block's own record are the outputs that its inputs spend. The
-- watch asks for them only when it holds more than one record that can be
-- the block's, or cannot be sure that it holds the block's own
-- ("Haskoin.Store.Node.Watch").
--
-- = The view
--
-- The outputs must be those of the parent's chain: an output made on a
-- branch that the node left must not pass for a block of the new branch,
-- and one that the stale sibling spent must still be found for the new
-- block. An output counts if its transaction is in a block of the store's
-- chain at the parent's height or below, and either no block spends it, or
-- the block one above the parent does. The store asks in two cases:
--
-- * __Taking a block in.__ Its parent is the store's best block: the
--   follower took back the blocks of the branch left first
--   ("Haskoin.Store.Follow"), and with them what they made and spent. So
--   every output that the block spends is there, unspent.
-- * __Checking a block of the store's chain__, at a start of the store, or to
--   find a block that moved: the store took the block in, and the outputs
--   that it spends are spent, by the only block of the store's chain at its
--   height, which is itself.
--
-- The place of the transaction of an output, and of the one that spends it,
-- are in the store's folder. The amount and the script are not: they are
-- read in the transaction itself, in the node's files, at the place that
-- the store recorded. That block is at the parent's height or below, so a
-- check that goes up the chain has checked its place already.
--
-- An output that is not found is unknown: the record is not told, and the
-- look says so ('Haskoin.Store.Node.Watch.SpendsUnknown'), as for an undo
-- record that is not written yet.
--
-- = The cost
--
-- One lookup and one short read of a block file for each transaction that
-- the block spends from, however many of its outputs it spends, on all
-- cores. Only those outputs are taken from its bytes, which are hashed but
-- not decoded. The import of the block looks the same outputs up again,
-- which costs little beside the reads.
module Haskoin.Store.Node.Spends
  ( storeSpends,
  )
where

import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Haskoin (OutPoint (..))
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Store.Cores (manyReads, onAllCores)
import Haskoin.Store.Data (BlockData (..), BlockRef (..))
import Haskoin.Store.Database.Bodies (chainOutputsHere)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader, withFixed)
import Haskoin.Store.Node.Watch (Coin (..), Spends, Spent (..))

-- | The coins that a block spends, from the store's database: see the
-- head of the module.
storeSpends :: (KnownNetwork n) => DatabaseReader n -> Spends
storeSpends live parent ops = withFixed live $ \db ->
  Q.getBlock db parent >>= \case
    Just bd
      | bd.main -> do
          found <- concat <$> onAllCores 4 64 (fmap concat . manyReads (coinsOf db bd.height)) wanted
          let coins = Map.fromList found
          pure (Just (Spent bd.height [Map.lookup op coins | op <- ops]))
    _ -> pure Nothing
  where
    -- the outputs asked of each transaction, their indices ascending
    wanted = Map.toList (Map.fromListWith Set.union [(op.hash, Set.singleton op.index) | op <- ops])
    coinsOf db height (txid, asked) = do
      let indices = Set.toAscList asked
      chainOutputsHere db txid indices >>= \case
        Just (BlockRef {height = h, position}, outputs)
          | h <= height ->
              pure
                [ (OutPoint txid index, Coin {output, made = Just (h, position == 0)})
                | (index, (output, spender)) <- zip indices outputs,
                  maybe True (atHeight (height + 1)) spender
                ]
        _ -> pure []
    atHeight h = \case
      BlockRef {height} -> height == h
      _ -> False
