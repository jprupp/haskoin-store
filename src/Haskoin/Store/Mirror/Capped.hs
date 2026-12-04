-- |
-- Module      : Haskoin.Store.Mirror.Capped
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A map that remembers the order in which its keys came, and that never
-- holds more keys than its capacity. It is the only kind of container in
-- "Haskoin.Store.Mirror" that grows with what a node does, so the bound
-- on the memory of the mirror rests on this module alone.
--
-- = Why a type of its own
--
-- The machine that the mirror replaces kept maps that grew with the
-- traffic of the nodes: a hundred thousand bodies here, two hundred
-- thousand ids there, each with a limit that some path forgot to check.
-- Here the limit is in the type. A t'Capped' is abstract, and 'insert' is
-- the one function that adds a key: it refuses, with 'Nothing', when the
-- map is full. So @'size' c <= 'capacity' c@ holds of every value that
-- can be built, by construction, whatever the caller does. The caller has
-- to say what it does with a refusal, since 'Nothing' cannot be ignored.
--
-- The order is that of the first insertion of each key. The mirror needs
-- it: a node names a transaction after those that it spends from, and
-- lists its mempool parents first, so ids taken in the order in which
-- they came are fetched, and offered to the pool, parents first.
--
-- A key costs two entries of a balanced tree, one by key and one by
-- order. A structure with one tree and a counter in each node would cost
-- less and need code of its own; the mirror holds a few thousand keys at
-- a time in normal work, and its capacity is the worst case.
module Haskoin.Store.Mirror.Capped
  ( Capped,
    empty,
    capacity,
    size,
    isFull,
    member,
    lookup,
    insert,
    delete,
    takeFirst,
    fromList,
    toList,
    keys,
  )
where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Word (Word64)
import Prelude hiding (lookup)

-- | Keys with a value each, in the order in which they came, at most
-- 'capacity' of them.
data Capped k v = Capped
  { -- | the most keys that it holds
    cap :: !Int,
    -- | the place of the next new key: more than every place given
    next :: !Word64,
    -- | each key with its place and value
    byKey :: !(Map k (Word64, v)),
    -- | each place with its key: the order of the keys
    byPlace :: !(Map Word64 k)
  }
  deriving (Eq, Ord, Show)

-- | An empty map that holds at most so many keys; none if the number is
-- not positive.
empty :: Int -> Capped k v
empty n = Capped {cap = max 0 n, next = 0, byKey = Map.empty, byPlace = Map.empty}

-- | The most keys that it holds.
capacity :: Capped k v -> Int
capacity c = c.cap

-- | How many keys it holds.
size :: Capped k v -> Int
size c = Map.size c.byKey

-- | Whether it holds as many keys as it can.
isFull :: Capped k v -> Bool
isFull c = size c >= c.cap

-- | Whether it holds a key.
member :: (Ord k) => k -> Capped k v -> Bool
member k c = Map.member k c.byKey

-- | The value of a key, if it holds it.
lookup :: (Ord k) => k -> Capped k v -> Maybe v
lookup k c = snd <$> Map.lookup k c.byKey

-- | Add a key with its value, at the end of the order, or give a key that
-- it holds a new value, in the place that it had. 'Nothing' when the key
-- is new and the map is full.
insert :: (Ord k) => k -> v -> Capped k v -> Maybe (Capped k v)
insert k v c = case Map.lookup k c.byKey of
  Just (place, _) -> Just c {byKey = Map.insert k (place, v) c.byKey}
  Nothing
    | isFull c -> Nothing
    | otherwise ->
        Just
          c
            { next = c.next + 1,
              byKey = Map.insert k (c.next, v) c.byKey,
              byPlace = Map.insert c.next k c.byPlace
            }

-- | Take a key out, if it is there.
delete :: (Ord k) => k -> Capped k v -> Capped k v
delete k c = case Map.lookup k c.byKey of
  Nothing -> c
  Just (place, _) -> c {byKey = Map.delete k c.byKey, byPlace = Map.delete place c.byPlace}

-- | The first so many keys in their order, with their values, and the map
-- without them.
takeFirst :: (Ord k) => Int -> Capped k v -> ([(k, v)], Capped k v)
takeFirst n c =
  let (front, back) = Map.splitAt (max 0 n) c.byPlace
      taken = [(k, v) | k <- Map.elems front, Just (_, v) <- [Map.lookup k c.byKey]]
   in (taken, c {byKey = foldr (Map.delete . fst) c.byKey taken, byPlace = back})

-- | A map of a capacity with the keys of a list, in its order: the first
-- value of a key that comes twice, and the first keys that fit, the rest
-- left out. A caller that must not lose keys gives no more than the
-- capacity.
fromList :: (Ord k) => Int -> [(k, v)] -> Capped k v
fromList n = foldl add (empty n)
  where
    add c (k, v)
      | member k c = c
      | otherwise = case insert k v c of
          Just c' -> c'
          Nothing -> c

-- | Every key with its value, in their order.
toList :: (Ord k) => Capped k v -> [(k, v)]
toList c = [(k, v) | k <- Map.elems c.byPlace, Just (_, v) <- [Map.lookup k c.byKey]]

-- | Every key, in their order.
keys :: Capped k v -> [k]
keys c = Map.elems c.byPlace
