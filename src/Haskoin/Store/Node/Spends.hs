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
-- of the block's own record are the outputs that its inputs spend.
--
-- = The view
--
-- The outputs must be those of the parent's chain: an output made on a
-- branch that the node left must not pass for a block of the new branch,
-- and one that the stale sibling spent must still be found for the new
-- block. The store asks in two cases, and each has its read:
--
-- * __Taking a block in.__ Its parent is the store's best block: the
--   follower took back the blocks of the branch left first
--   ("Haskoin.Store.Follow"), which gave back the coins that they spent
--   and took away those that they made. So the unspent coins, made at the
--   parent's height or below, are those of the parent's chain, and every
--   output that the block spends is among them: one multi-get, which
--   gives the output, its height and whether a coinbase made it.
-- * __Checking a block of the tip layer__, at a start of the store, or to
--   find a block that moved: the store took the block in, and the outputs
--   that it spends are spent. The store kept, with each transaction of the
--   block, the outputs that its inputs spent (@prevs@), read from the
--   unspent coins when it took the block in: the view of the first case.
--   The input that spends an output is in the spenders of the chain; it
--   counts if its transaction is not deleted and is in a block one above
--   the parent, which is the block itself, the only one of the store's
--   chain at that height. One multi-get of the spenders, one of the
--   transactions, which give the amount and the script alone.
--
-- An output found by neither is unknown: the record is not told, and the
-- look says so ('Haskoin.Store.Node.Watch.SpendsUnknown'), as for an undo
-- record that is not written yet. A settled block is never asked for: the
-- watch keeps no record below the settled block.
--
-- = The cost
--
-- Measured on the release build, on a block of 5,000 inputs that each
-- spend an output of another transaction (425 kB), on a loaded machine:
-- the look of the block, its coins given at no cost, took 95 to 128 ms;
-- with this read when the block is taken in, 24 to 29 ms more; in the
-- check of the tip layer, 70 to 170 ms more. The import of the block
-- itself took 140 to 255 ms. The import reads the same unspent coins
-- again, with its own read-ahead into the batch: the two are not shared,
-- since the watch's interface is also fed from block files by the tests,
-- and the second read is a tenth of the take-in of a block at most.
module Haskoin.Store.Node.Spends
  ( storeSpends,
  )
where

import Control.Applicative ((<|>))
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Word (Word32)
import Haskoin (OutPoint (..), TxOut (..))
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Data (BlockData (..), BlockRef (..), Prev (..), Spender (..), TxData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (emptyPool)
import Haskoin.Store.Database.Query.Settled (layeredRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), spenderCF, txCF, unspentCF)
import Haskoin.Store.Database.Types (SpenderVal (..), TxKey (..), UnspentKey (..), UnspentVal (..), spenderKey)
import Haskoin.Store.Node.Watch (Coin (..), Spends, Spent (..))

-- | The coins that a block spends, from the store's database: see the
-- head of the module.
storeSpends :: DatabaseReader -> Spends
storeSpends db parent ops = do
  q <- layeredRead db emptyPool
  q.getBlock parent >>= \case
    Just bd | bd.main -> Just . Spent bd.height <$> coinsAt bd.height
    _ -> pure Nothing
  where
    coinsAt height = do
      unspent <- Q.retrieveManyCF db (unspentCF db.db) (map UnspentKey ops)
      let found = Map.fromList [(op, c) | (op, Just v) <- zip ops unspent, Just c <- [ofUnspent height v]]
          missing = [op | op <- ops, not (Map.member op found)]
      spentHere <- if null missing then pure Map.empty else spentAt (height + 1) missing
      pure [Map.lookup op found <|> Map.lookup op spentHere | op <- ops]
    -- an unspent coin of the parent's chain
    ofUnspent :: Word32 -> UnspentVal -> Maybe Coin
    ofUnspent height v = case v.block of
      BlockRef {height = h, position}
        | h <= height -> Just Coin {output = TxOut v.value v.script, made = Just (h, position == 0)}
      _ -> Nothing
    -- the outputs that inputs of a block at this height of the chain spent,
    -- as the store kept them with its transactions
    spentAt :: Word32 -> [OutPoint] -> IO (Map.Map OutPoint Coin)
    spentAt height missing = do
      groups <- Q.retrieveManyCF db (spenderCF db.db) (map spenderKey missing)
      let spenders =
            [ (op, s)
            | (op, Just (SpenderVal m)) <- zip missing groups,
              Just s <- [IntMap.lookup (fromIntegral op.index) m]
            ]
          txids = Set.toList (Set.fromList [s.txid | (_, s) <- spenders])
      records <- Q.retrieveManyCF db (txCF db.db) (map TxKey txids)
      let txs = Map.fromList [(h, td) | (h, Just td) <- zip txids records, ofBlockAt height td]
      pure . Map.fromList $
        [ (op, Coin {output = TxOut prev.value prev.script, made = Nothing})
        | (op, s) <- spenders,
          Just td <- [Map.lookup s.txid txs],
          Just prev <- [IntMap.lookup (fromIntegral s.index) td.prevs]
        ]
    ofBlockAt :: Word32 -> TxData -> Bool
    ofBlockAt height td = case td.block of
      BlockRef {height = h} -> h == height && not td.deleted
      _ -> False
