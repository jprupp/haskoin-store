-- |
-- Module      : Haskoin.Store.Fleet.Atomic.Cells
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What a write does, said once: the part of "Haskoin.Store.Fleet.Atomic"
-- that both the model of Redis and the decisions use.
--
-- = The problem
--
-- A decision reads back what it has written. So what each write does was
-- written twice: in the model of Redis, which says what Redis holds after
-- a write, and in the function that changes an answer of Redis by the
-- writes that came after it. If the two differed, a decision would see
-- something else than Redis would have said, and decide wrongly without
-- anything failing. That they agreed was tested on drawn cases.
--
-- = What is done instead
--
-- Redis is a map from keys to what they hold, and a hash, a set and a
-- sorted set are maps too: from fields to values, from members to nothing,
-- from members to scores. Each is a __map of cells__, and a write is to
-- the cell of one key ('On'), to every cell ('All'), or to the cells of
-- the keys that something marks ('Under'), as a wipe is to the keys that
-- start with some bytes.
--
-- What a write does to one cell is a function, such as 'cellAfter'. Both
-- sides use the same one: the model changes the cell of the key that the
-- write names with it ('mapAfter'), and a decision takes the answer that
-- it has for a cell through it ('at'). So there is one statement of what
-- @HSET@ or @ZADD NX@ does.
--
-- = What is tested
--
-- What is left to get wrong is the map around the cells: that the write
-- reaches the cell of its key and no other.
-- @Haskoin.Store.Fleet.Atomic.CellsSpec@ states it as QuickCheck properties, over keys, marks and writes drawn
-- at random, every kind of write among them:
--
-- * for any writes one after the other, the cell of a key in the map
--   after them ('mapAfter') is what the cell was, taken through 'at' for
--   each write;
-- * whether a cell holds something after any writes is known from whether
--   it did before them, without what it held ('thereAt'), as @HEXISTS@ and
--   @SISMEMBER@ ask;
-- * the writes to the other cells of a key change nothing for a cell, so
--   a decision that has written to ten thousand cells of one key need not
--   go through all of them for a question about one: what it sees of its
--   own writes costs what the cell was written, not what the key was.
--
-- The arithmetic of @INCRBY@ is not looked into: it is a function given
-- from outside, the same for both sides. The bytes are a type of any kind
-- here, with nothing asked of it but that two can be compared.
module Haskoin.Store.Fleet.Atomic.Cells
  ( -- * Cells
    CellOp (..),
    Add,
    cellAfter,
    thereAfter,
    RankOp (..),
    rankAfter,

    -- * A map of cells
    MapOp (..),
    at,
    mapAfter,
    thereAt,
  )
where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)

-------------------------------------------------------------------------------
-- cells
-------------------------------------------------------------------------------

-- | A write to one cell that holds bytes: put bytes in it, take out what
-- it holds, or add to the number that it holds.
data CellOp b = Put b | Clear | Plus Integer
  deriving (Eq, Show)

-- | What adding a number to what a cell holds, or to nothing, gives: the
-- arithmetic of @INCRBY@, given from outside and not looked into here.
type Add b = Integer -> Maybe b -> b

-- | What a cell holds after a write, from what it held.
cellAfter :: Add b -> CellOp b -> Maybe b -> Maybe b
cellAfter _ (Put x) _ = Just x
cellAfter _ Clear _ = Nothing
cellAfter add (Plus n) v = Just (add n v)

-- | Whether there is something in a cell after a write, from whether there was.
thereAfter :: CellOp b -> Bool -> Bool
thereAfter (Put _) _ = True
thereAfter Clear _ = False
thereAfter (Plus _) _ = True

-- | A write to the score of one member of a sorted set: give it a score,
-- give it one only if it has none, as @ZADD NX@ does, or take the member
-- out.
data RankOp s = Rank s | RankNew s | Unrank
  deriving (Eq, Show)

-- | The score of a member after a write, from the score that it had.
rankAfter :: RankOp s -> Maybe s -> Maybe s
rankAfter (Rank s) _ = Just s
rankAfter (RankNew s) v = if isJust v then v else Just s
rankAfter Unrank _ = Nothing

-------------------------------------------------------------------------------
-- a map of cells
-------------------------------------------------------------------------------

-- | A write to a map of cells: to the cell of one key, to every cell, or to
-- the cells of the keys that something marks.
data MapOp p k c = On k c | All | Under p
  deriving (Eq, Show)

-- | The cell of a key after a write to the map, from what the cell was:
-- what a decision takes its answer through. Given are what marks a key
-- and what a write does to a cell.
at :: (Eq k) => (p -> k -> Bool) -> (c -> Maybe v -> Maybe v) -> k -> MapOp p k c -> Maybe v -> Maybe v
at _ cell x (On y c) v = if y == x then cell c v else v
at _ _ _ All _ = Nothing
at marks _ x (Under p) v = if marks p x then Nothing else v

-- | The map after a write: what the model of Redis is changed by, for the
-- keys of Redis and for the fields, members and scores inside a key.
mapAfter :: (Ord k) => (p -> k -> Bool) -> (c -> Maybe v -> Maybe v) -> MapOp p k c -> Map k v -> Map k v
mapAfter _ cell (On y c) m = Map.alter (cell c) y m
mapAfter _ _ All _ = Map.empty
mapAfter marks _ (Under q) m = Map.filterWithKey (\k _ -> not (marks q k)) m

-------------------------------------------------------------------------------
-- whether a cell holds something
-------------------------------------------------------------------------------

-- | Whether the cell of a key holds something after a write to the map,
-- from whether it did: 'at' for a question that asks no more.
thereAt :: (Eq k) => (p -> k -> Bool) -> k -> MapOp p k (CellOp b) -> Bool -> Bool
thereAt _ x (On y c) b = if y == x then thereAfter c b else b
thereAt _ _ All _ = False
thereAt marks x (Under p) b = if marks p x then False else b
