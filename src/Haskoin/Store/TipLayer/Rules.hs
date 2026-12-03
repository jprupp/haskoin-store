{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.TipLayer.Rules
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the database holds above the fold height, and how an answer is
-- made from it and from the settled files: the rules of
-- @docs\/tip-layer.md@, as pure functions.
--
-- = The problem
--
-- The history of the chain up to the __fold height__ is in flat files that
-- are never changed in place by a block: the settled files, which
-- "Haskoin.Store.Settled.Read" answers from. The database keeps what
-- changes: the unspent outputs of the whole chain, and the indexes of the
-- blocks above the fold height, the __tip layer__. An answer about an
-- address or an output is made of both, and three writers change the tip
-- layer: the import of a block, its revert, and the fold that moves the
-- oldest blocks of the tip layer into the files. Each of them, and every
-- reader, has to agree on what a key of the database means once part of the
-- truth is in a file.
--
-- = The design
--
-- This module says it once, without a database and without a file:
--
-- * t'Tip' is the tip layer as a value: one map or set for each kind of
--   key of the database. 'connectTx', 'disconnectTx' and 'foldTo' are the
--   three writers. "Haskoin.Store.Logic" and the fold write the keys that
--   these functions change, and no other.
-- * t'Settled' is what the files answer, as functions.
-- * 'balanceOf', 'unspentOf', 'historyOf' and 'spenderOf' are the
--   answers: what a reader of both must give.
--
-- The property that holds them together
-- (@Haskoin.Store.TipLayer.RulesSpec@ in the tests): for any chain, any fold height
-- and any run of imports, reverts and folds, each answer is the answer of
-- an index of the whole chain that knows of no fold.
--
-- The types of a transaction id, an output and an address are
-- parameters: the rules use their order and nothing else.
--
-- = The rules in short
--
-- 1. A block is /settled/ when its height is at or below the fold height,
--    and of the tip layer otherwise ('layerOf'). A transaction, an entry
--    of the history of an address and a spender belong to the layer of
--    the block that holds the transaction, respectively the /spending/
--    transaction.
-- 2. The unspent outputs (the field @coins@ of t'Tip') are those of the
--    whole chain at its tip, whatever the height of the block that made
--    them.
-- 3. A spend by a tip block is in the field @spenders@ of t'Tip', also
--    when the output is settled, and the settled entry of that output is left as it is. A
--    reader looks at the tip layer first ('spenderOf'), and drops from
--    the settled unspent outputs of an address those that the tip layer
--    spends ('unspentOf').
-- 4. A balance of the tip layer is a /difference/ since the fold height,
--    of each of its five numbers modulo 2^64 ('Delta'). A reader adds it
--    to the settled balance ('balanceOf'); a revert adds the negation of
--    what the import added; a fold adds the negation of what the folded
--    blocks added. A difference that comes to nothing is no key.
-- 5. The entries of the tip layer are all above those of the files, by
--    height then position in the block: a list newest first is the list
--    of the tip layer, then the list of the files ('historyOf').
module Haskoin.Store.TipLayer.Rules
  ( -- * Layers
    Layer (..),
    layerOf,

    -- * Balances as differences
    Delta,
    noDelta,
    isNoDelta,
    negateDelta,
    addDelta,
    mergedBalance,

    -- * Spenders
    settledSpender,
    mergedSpender,

    -- * Lists
    mergedUnspent,
    mergedHistory,

    -- * The tip layer as a value
    Coin (..),
    TxFacts (..),
    Tip (..),
    emptyTip,
    RuleError (..),
    connectTx,
    disconnectTx,
    foldTo,

    -- * The settled files, as a reader sees them
    Settled (..),

    -- * Answers
    balanceOf,
    unspentOf,
    historyOf,
    spenderOf,
  )
where

import Control.Applicative ((<|>))
import Control.Monad (foldM, unless)
import Data.Default (def)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word32, Word64)
import Haskoin (BlockHeight)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Types (BalVal (..), addBalVal)

-- | Where the records of a block are.
data Layer
  = -- | in the settled files: the block is at or below the fold height
    SettledLayer
  | -- | in the database: the block is above the fold height
    TipLayer
  deriving (Eq, Show)

-- | The layer of a block, given the fold height. The block /at/ the fold
-- height is settled.
layerOf :: BlockHeight -> BlockHeight -> Layer
layerOf foldHeight height
  | height <= foldHeight = SettledLayer
  | otherwise = TipLayer

-- | The difference that the tip blocks make to the balance of an address:
-- the five numbers of a t'BalVal', each modulo 2^64, so that a number
-- that went down is its two's complement. It is the value of a
-- 'Haskoin.Store.Database.Types.BalKey' since the tip layer.
type Delta = BalVal

-- | The difference of an address that no tip block touches. An address
-- with this difference has no key.
noDelta :: Delta
noDelta = def

-- | Whether a difference changes nothing: such a key is deleted by a
-- revert and by a fold, and a reader that finds one takes it as absent.
isNoDelta :: Delta -> Bool
isNoDelta d = d == noDelta

-- | The difference that undoes one, modulo 2^64.
negateDelta :: Delta -> Delta
negateDelta d =
  BalVal
    { confirmed = negate d.confirmed,
      unconfirmed = negate d.unconfirmed,
      utxo = negate d.utxo,
      txs = negate d.txs,
      received = negate d.received
    }

-- | Two differences, one after the other: what the merge operator of the
-- column family does ('addBalVal').
addDelta :: Delta -> Delta -> Delta
addDelta = addBalVal

-- | The balance of an address: its settled balance, or zeros for an
-- address that the files do not have, with the difference of the tip
-- layer, or 'noDelta' for an address that the database does not have.
-- Each number is a sum modulo 2^64. It is never below zero: a tip block
-- spends only what the chain has.
mergedBalance :: BalVal -> Delta -> BalVal
mergedBalance = addBalVal

-- | The spender that @spenders.dat@ gives for an output, for a reader of
-- one generation of the files: the number of a transaction, or nothing
-- when the number is at or above the count of settled transactions of
-- that generation. A fold writes this file in place before its
-- generation is named, with numbers at or above the count of the
-- generation before, and the mark of an unspent output is the largest
-- number: both read as nothing.
settledSpender :: Word32 -> Word32 -> Maybe Word32
settledSpender settledTxs entry
  | entry < settledTxs = Just entry
  | otherwise = Nothing

-- | The spender of an output from both layers: the one of the tip layer
-- if it has one. One layer at most has one for a reader whose database
-- and files are of the same generation; a reader whose files are ahead
-- of its view of the database never sees the newer spender of the file
-- ('settledSpender').
mergedSpender :: Maybe s -> Maybe s -> Maybe s
mergedSpender tip settled = tip <|> settled

-- | The unspent outputs of an address, newest first: those of the tip
-- layer, then the settled ones without those that a tip block spends.
-- The test is whether the tip layer has a spender of the output, which
-- is the same as the output not being among the unspent outputs of the
-- chain.
mergedUnspent :: (o -> Bool) -> [o] -> [o] -> [o]
mergedUnspent spentAtTip tip settled = tip <> filter (not . spentAtTip) settled

-- | The history of an address, newest first: the transactions of the tip
-- layer, then the settled ones. No transaction is in both, and every
-- one of the first list is in a block above every one of the second.
mergedHistory :: [t] -> [t] -> [t]
mergedHistory tip settled = tip <> settled

-- | An output as the rules need it.
data Coin a = Coin
  { -- | the place in the chain of the transaction that made it
    made :: !BlockRef,
    -- | its address, if its script has one
    address :: !(Maybe a),
    -- | its amount
    value :: !Word64
  }
  deriving (Eq, Show)

-- | A transaction of a block as the rules need it.
data TxFacts t o a = TxFacts
  { txid :: !t,
    -- | its place in the chain
    at :: !BlockRef,
    -- | the outputs that it spends
    spends :: ![o],
    -- | the outputs that it makes, each with its address and its amount
    makes :: ![(o, Maybe a, Word64)]
  }
  deriving (Eq, Show)

-- | The tip layer and the unspent outputs: what the database holds of
-- the chain, by kind of key.
data Tip t o a = Tip
  { -- | the fold height: the blocks up to it are in the settled files
    foldHeight :: !BlockHeight,
    -- | 'Haskoin.Store.Database.Types.UnspentKey': every unspent output
    -- of the chain
    coins :: !(Map o (Coin a)),
    -- | 'Haskoin.Store.Database.Types.SpenderKey': the spender of every
    -- output that a tip block spends
    spenders :: !(Map o t),
    -- | 'Haskoin.Store.Database.Types.SpentKey': every output that a tip
    -- block spends, as it was when it was unspent. A revert puts it back
    -- from here, and a fold reads where it was made.
    spent :: !(Map o (Coin a)),
    -- | 'Haskoin.Store.Database.Types.TxKey': the transactions of the tip
    -- blocks
    txs :: !(Map t BlockRef),
    -- | 'Haskoin.Store.Database.Types.AddrTxKey': the transactions of
    -- the tip blocks, by address
    history :: !(Set (a, BlockRef, t)),
    -- | 'Haskoin.Store.Database.Types.AddrOutKey': the unspent outputs
    -- that tip blocks made, by address
    unspent :: !(Set (a, BlockRef, o)),
    -- | 'Haskoin.Store.Database.Types.BalKey': what the tip blocks
    -- change of each balance
    deltas :: !(Map a Delta)
  }
  deriving (Eq, Show)

-- | The database of a store that takes over from files settled up to a
-- height: their unspent outputs, and no tip block.
emptyTip :: BlockHeight -> Map o (Coin a) -> Tip t o a
emptyTip foldHeight coins =
  Tip
    { foldHeight,
      coins,
      spenders = Map.empty,
      spent = Map.empty,
      txs = Map.empty,
      history = Set.empty,
      unspent = Set.empty,
      deltas = Map.empty
    }

-- | Why a rule does not apply.
data RuleError o
  = -- | the output is not unspent in the chain
    NoCoin !o
  | -- | the tip layer does not hold how the output was before it was
    -- spent: the spender is not a transaction of a tip block
    NotSpentAtTip !o
  | -- | the transaction is not of a tip block: its block is at or below
    -- the fold height, or above the new fold height of a fold
    WrongLayer !BlockRef
  | -- | a transaction of the tip layer spends the output: the one that
    -- made it cannot leave before
    StillSpent !o
  deriving (Eq, Show)

-- | Add a difference to the balance of an address, and keep no key for
-- one that comes to nothing.
change :: (Ord a) => a -> Delta -> Map a Delta -> Map a Delta
change a d = Map.alter (keep . addDelta d . fromMaybe noDelta) a
  where
    keep new = if isNoDelta new then Nothing else Just new

-- | What an output that is made adds to the balance of its address.
funding :: Word64 -> Delta
funding v = BalVal {confirmed = v, unconfirmed = 0, utxo = 1, txs = 0, received = v}

-- | What an output that is spent takes from the balance of its address:
-- its amount and one unspent output, not what the address received.
spending :: Word64 -> Delta
spending v = BalVal {confirmed = negate v, unconfirmed = 0, utxo = negate 1, txs = 0, received = 0}

-- | One transaction more for an address.
oneTx :: Delta
oneTx = BalVal {confirmed = 0, unconfirmed = 0, utxo = 0, txs = 1, received = 0}

-- | The addresses that a transaction touches, each once: those of the
-- outputs that it makes and of those that it spends.
touched :: (Ord a) => [Coin a] -> TxFacts t o a -> [a]
touched spentCoins tx =
  Set.toList (Set.fromList (mapMaybe (\c -> c.address) spentCoins <> mapMaybe (\(_, a, _) -> a) tx.makes))

-- | The import of a transaction of a tip block, after the transactions
-- that it spends.
--
-- * Each output that it spends leaves the unspent outputs of the chain,
--   gets its spender, and is kept as it was. Its entry among the unspent
--   outputs of its address is deleted only if a tip block made it: a
--   settled output has no such entry in the database, and its entry in
--   the files stays.
-- * Each output that it makes joins the unspent outputs of the chain and
--   of its address.
-- * Each address that it touches gets it in its history, and the
--   differences to its balance.
connectTx :: (Ord t, Ord o, Ord a) => TxFacts t o a -> Tip t o a -> Either (RuleError o) (Tip t o a)
connectTx tx tip = do
  unless (layerOf tip.foldHeight tx.at.height == TipLayer) (Left (WrongLayer tx.at))
  (spentCoins, afterSpends) <- foldM spendOne ([], tip) tx.spends
  let afterMakes = foldl makeOne afterSpends tx.makes
      as = touched spentCoins tx
  pure
    afterMakes
      { txs = Map.insert tx.txid tx.at afterMakes.txs,
        history = foldr (\a -> Set.insert (a, tx.at, tx.txid)) afterMakes.history as,
        deltas = foldr (`change` oneTx) afterMakes.deltas as
      }
  where
    spendOne (seen, t) o = case Map.lookup o t.coins of
      Nothing -> Left (NoCoin o)
      Just coin ->
        Right
          ( coin : seen,
            t
              { coins = Map.delete o t.coins,
                spenders = Map.insert o tx.txid t.spenders,
                spent = Map.insert o coin t.spent,
                unspent = case coin.address of
                  Just a | layerOf t.foldHeight coin.made.height == TipLayer -> Set.delete (a, coin.made, o) t.unspent
                  _ -> t.unspent,
                deltas = maybe t.deltas (\a -> change a (spending coin.value) t.deltas) coin.address
              }
          )
    makeOne t (o, address, value) =
      t
        { coins = Map.insert o Coin {made = tx.at, address, value} t.coins,
          unspent = maybe t.unspent (\a -> Set.insert (a, tx.at, o) t.unspent) address,
          deltas = maybe t.deltas (\a -> change a (funding value) t.deltas) address
        }

-- | The revert of a transaction of a tip block, after the transactions
-- that spend it: 'connectTx' backwards.
--
-- The outputs that it spent come back as the tip layer kept them
-- (the field @spent@ of t'Tip'), so nothing is read of the transactions that made them,
-- which may be settled. One that a tip block made gets its entry among
-- the unspent outputs of its address again; a settled one never lost its
-- entry in the files. Each balance gets the negation of what the import
-- added.
disconnectTx :: (Ord t, Ord o, Ord a) => TxFacts t o a -> Tip t o a -> Either (RuleError o) (Tip t o a)
disconnectTx tx tip = do
  unless (layerOf tip.foldHeight tx.at.height == TipLayer) (Left (WrongLayer tx.at))
  let afterMakes = foldl unmakeOne tip tx.makes
  mapM_ (\(o, _, _) -> maybe (Right ()) (const (Left (StillSpent o))) (Map.lookup o tip.spenders)) tx.makes
  (spentCoins, afterSpends) <- foldM unspendOne ([], afterMakes) tx.spends
  let as = touched spentCoins tx
  pure
    afterSpends
      { txs = Map.delete tx.txid afterSpends.txs,
        history = foldr (\a -> Set.delete (a, tx.at, tx.txid)) afterSpends.history as,
        deltas = foldr (`change` negateDelta oneTx) afterSpends.deltas as
      }
  where
    unmakeOne t (o, address, value) =
      t
        { coins = Map.delete o t.coins,
          unspent = maybe t.unspent (\a -> Set.delete (a, tx.at, o) t.unspent) address,
          deltas = maybe t.deltas (\a -> change a (negateDelta (funding value)) t.deltas) address
        }
    unspendOne (seen, t) o = case Map.lookup o t.spent of
      Nothing -> Left (NotSpentAtTip o)
      Just coin ->
        Right
          ( coin : seen,
            t
              { coins = Map.insert o coin t.coins,
                spenders = Map.delete o t.spenders,
                spent = Map.delete o t.spent,
                unspent = case coin.address of
                  Just a | layerOf t.foldHeight coin.made.height == TipLayer -> Set.insert (a, coin.made, o) t.unspent
                  _ -> t.unspent,
                deltas = maybe t.deltas (\a -> change a (negateDelta (spending coin.value)) t.deltas) coin.address
              }
          )

-- | The fold of the oldest tip blocks: the fold height moves up to a new
-- one, and the transactions of the blocks in between, which the files of
-- the next generation hold from now on, leave the tip layer.
--
-- For each of them:
--
-- * its record and its entries in the histories leave;
-- * the entries of the outputs that it made leave the unspent outputs of
--   their addresses, where they still were: the files have them now, and
--   the spender of one that a later tip block spends stays in the tip
--   layer, with how it was;
-- * the spender of each output that it spent leaves, and how that output
--   was: the files have the spender now;
-- * each balance gets the negation of what its import added, so that the
--   difference is counted from the new fold height.
--
-- The unspent outputs of the chain do not change.
foldTo :: (Ord t, Ord o, Ord a) => BlockHeight -> [TxFacts t o a] -> Tip t o a -> Either (RuleError o) (Tip t o a)
foldTo newFold folded tip = do
  after <- foldM foldOne tip folded
  pure after {foldHeight = newFold}
  where
    inFold h = layerOf tip.foldHeight h == TipLayer && layerOf newFold h == SettledLayer
    foldOne t tx = do
      unless (inFold tx.at.height) (Left (WrongLayer tx.at))
      spentCoins <- mapM (\o -> maybe (Left (NotSpentAtTip o)) Right (Map.lookup o t.spent)) tx.spends
      let as = touched spentCoins tx
          undoSpend ds coin = maybe ds (\a -> change a (negateDelta (spending coin.value)) ds) coin.address
          undoMake ds (_, address, value) = maybe ds (\a -> change a (negateDelta (funding value)) ds) address
          ds0 = foldr (`change` negateDelta oneTx) t.deltas as
      pure
        t
          { txs = Map.delete tx.txid t.txs,
            history = foldr (\a -> Set.delete (a, tx.at, tx.txid)) t.history as,
            unspent = foldr (\(o, address, _) -> maybe id (\a -> Set.delete (a, tx.at, o)) address) t.unspent tx.makes,
            spenders = foldr Map.delete t.spenders tx.spends,
            spent = foldr Map.delete t.spent tx.spends,
            deltas = foldl undoMake (foldl undoSpend ds0 spentCoins) tx.makes
          }

-- | What the settled files of one generation answer, up to their fold
-- height.
data Settled t o a = Settled
  { -- | the balance of an address when the fold height was the tip, or
    -- zeros
    balance :: !(a -> BalVal),
    -- | its unspent outputs then, newest first, each with its place and
    -- its amount
    unspent :: !(a -> [(BlockRef, o, Word64)]),
    -- | its history then, newest first
    history :: !(a -> [(BlockRef, t)]),
    -- | the spender of an output, if a settled block spends it
    spender :: !(o -> Maybe t)
  }

-- | The balance of an address at the tip.
balanceOf :: (Ord a) => Settled t o a -> Tip t o a -> a -> BalVal
balanceOf settled tip a = mergedBalance (settled.balance a) (Map.findWithDefault noDelta a tip.deltas)

-- | The unspent outputs of an address at the tip, newest first.
unspentOf :: (Ord o, Ord a) => Settled t o a -> Tip t o a -> a -> [(BlockRef, o, Word64)]
unspentOf settled tip a =
  mergedUnspent (\(_, o, _) -> Map.member o tip.spenders) fromTip (settled.unspent a)
  where
    fromTip =
      sortOn
        (\(place, o, _) -> (Down place, o))
        [ (place, o, maybe 0 (\c -> c.value) (Map.lookup o tip.coins))
        | (a', place, o) <- Set.toList tip.unspent,
          a' == a
        ]

-- | The history of an address at the tip, newest first.
historyOf :: (Ord t, Ord a) => Settled t o a -> Tip t o a -> a -> [(BlockRef, t)]
historyOf settled tip a =
  mergedHistory
    (sortOn (\(place, t) -> (Down place, t)) [(place, t) | (a', place, t) <- Set.toList tip.history, a' == a])
    (settled.history a)

-- | The spender of an output at the tip.
spenderOf :: (Ord o) => Settled t o a -> Tip t o a -> o -> Maybe t
spenderOf settled tip o = mergedSpender (Map.lookup o tip.spenders) (settled.spender o)
