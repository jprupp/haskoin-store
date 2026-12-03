-- |
-- Module      : Haskoin.Store.Ingest.Ledger
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Where each transaction id is on its way to the pool, and the only
-- functions that can put one there or take it away. It is the part of
-- "Haskoin.Store.Ingest" that two of its guarantees rest on
-- (@docs\/mempool-ingestion.md@), kept apart and small so that they hold
-- by construction, whatever the machine does:
--
-- * __T1, nothing leaves in silence.__ A t'Ledger' is abstract: the machine
--   cannot build one or reach into one. An id loses its place through
--   'leave' alone, and 'leave' says so, with an output, in the same call.
--   Every other function here keeps every id. So whatever the machine
--   does, an id that it had and no longer has was said to be 'Gone'.
--
-- * __T2, the bounds.__ A ledger never has more ids than its room, nor
--   more transactions held than its room for those. 'put' is the one
--   function that adds, and it refuses when there is no room.
--
-- That a function keeps every id, adds only its own, or takes away only
-- its own and says so, and that the counts stay within the room, are
-- QuickCheck properties of @Haskoin.Store.Ingest.LedgerSpec@, over random
-- sequences of every function here; the model checker of the path into
-- the pool checks 'Haskoin.Store.Ingest.wellFormed' in every state of its
-- worlds too.
module Haskoin.Store.Ingest.Ledger
  ( -- * The types of the machine
    Tick,
    Place (..),
    Hold (..),
    Output (..),
    End (..),
    Reason (..),

    -- * The ledger
    Ledger,
    newLedger,
    placesOf,
    heldOf,
    hasPlace,

    -- * Changing it
    put,
    retarget,
    rehold,
    retime,
    leave,
  )
where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set (Set)

-- | A moment, in milliseconds of a clock that does not go back.
type Tick = Int

-- | Where an id is.
data Place p h b
  = -- | not settled, and to request from one of these peers, each with
    -- the time since which it is wanted of that peer
    Wanted !(Map p Tick)
  | -- | requested of a peer at a time; the others named it too
    Asked !p !Tick !(Set p)
  | -- | its body is here, since a time
    Held !b !Tick !(Hold h)
  deriving (Eq, Ord, Show)

-- | What a transaction that is held waits for.
data Hold h
  = -- | to be offered at the next occasion
    Ready
  | -- | the pool's verdict on an offer
    Offering
  | -- | these transactions that it spends from, and a time to offer it
    -- again whether they came or not
    Waiting !(Set h) !Tick
  | -- | the next tick, after an offer that could not be judged
    Later
  | -- | a node of the operator to name it, until this time: the store
    -- could not verify it, and only strangers named it
    Doubted !Tick
  deriving (Eq, Ord, Show)

-- | What the runner is to do.
data Output p h b
  = -- | request these transactions of a peer (@getdata@)
    Get !p ![h]
  | -- | ask a peer for its mempool (@mempool@)
    Sweep !p
  | -- | find out which of these, that a peer named, the pool has decided
    -- on
    Check !p ![h]
  | -- | offer a transaction to the pool
    Offer !h !b
  | -- | an id left the machine, and how
    Gone !h !End
  deriving (Eq, Ord, Show)

-- | How an id left.
data End
  = -- | the pool decided on it
    Done
  | -- | given up
    GaveUp !Reason
  deriving (Eq, Ord, Show)

-- | Why an id was given up.
data Reason
  = -- | every peer that named it says it does not have it
    NodeHasNot
  | -- | a request for it got no answer, and no other peer named it
    Unanswered
  | -- | there was no room for it
    NoRoom
  | -- | the peers that named it are gone
    PeerGone
  | -- | what it spends from did not come
    WaitedTooLong
  | -- | the pool could not say whether it had decided on it
    Unjudged
  | -- | it is no transaction that a node takes: a signature of it does
    -- not verify, or it spends more than it has
    IsForged
  | -- | the store could not verify it, and no node of the operator named
    -- it
    NotVouched
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The places of the ids, with how many of them are transactions held,
-- within the room for each. Its constructor is not exported: the
-- functions below are the only ones that build a ledger, and each keeps
-- the size of the map within @room@ and @held@ within @heldRoom@.
data Ledger p h b = Ledger
  { room :: !Int,
    heldRoom :: !Int,
    places :: !(Map h (Place p h b)),
    held :: !Int
  }
  deriving (Eq, Ord, Show)

-- | A ledger with nothing in it, with room for so many ids, and for so
-- many transactions held.
newLedger :: Int -> Int -> Ledger p h b
newLedger room heldRoom = Ledger room heldRoom Map.empty 0

-- | The places of the ids.
placesOf :: Ledger p h b -> Map h (Place p h b)
placesOf (Ledger _ _ places _) = places

-- | How many transactions are held.
heldOf :: Ledger p h b -> Int
heldOf (Ledger _ _ _ held) = held

-- | Whether an id has a place.
hasPlace :: (Ord h) => h -> Ledger p h b -> Bool
hasPlace h (Ledger _ _ places _) = isJust (Map.lookup h places)

isHeld :: Place p h b -> Bool
isHeld (Held {}) = True
isHeld _ = False

-- | Give an id a place, or another place: 'Nothing' when there is no room
-- for one more id, or for one more transaction held. No id loses its
-- place.
put :: (Ord h) => h -> Place p h b -> Ledger p h b -> Maybe (Ledger p h b)
put h new (Ledger room heldRoom places held) =
  case Map.lookup h places of
    Nothing
      | Map.size places >= room -> Nothing
      | isHeld new ->
          if held >= heldRoom
            then Nothing
            else Just (Ledger room heldRoom (Map.insert h new places) (held + 1))
      | otherwise -> Just (Ledger room heldRoom (Map.insert h new places) held)
    Just old
      | isHeld new && not (isHeld old) ->
          if held >= heldRoom
            then Nothing
            else Just (Ledger room heldRoom (Map.insert h new places) (held + 1))
      | isHeld old && not (isHeld new) ->
          Just (Ledger room heldRoom (Map.insert h new places) (if held > 0 then held - 1 else 0))
      | otherwise -> Just (Ledger room heldRoom (Map.insert h new places) held)

-- | Another place for an id that has one and is not a transaction held,
-- when the new place is not one of those either: wanted, or asked of a
-- peer. Anything else is left as it is. Every id keeps a place.
retarget :: (Ord h) => h -> Place p h b -> Ledger p h b -> Ledger p h b
retarget h new (Ledger room heldRoom places held)
  | isHeld new = Ledger room heldRoom places held
  | otherwise = Ledger room heldRoom (Map.adjust (\old -> if isHeld old then old else new) h places) held

-- | What a transaction that is held waits for. An id that is not held is
-- left as it is. Every id keeps a place.
rehold :: (Ord h) => h -> Hold h -> Ledger p h b -> Ledger p h b
rehold h hold (Ledger room heldRoom places held) =
  Ledger room heldRoom (Map.adjust held' h places) held
  where
    held' (Held b since _) = Held b since hold
    held' other = other

-- | Every time in the ledger, changed by a function. Every id keeps its
-- place.
retime :: (Tick -> Tick) -> Ledger p h b -> Ledger p h b
retime f (Ledger room heldRoom places held) = Ledger room heldRoom (Map.map place places) held
  where
    place (Wanted ms) = Wanted (Map.map f ms)
    place (Asked p t ps) = Asked p (f t) ps
    place (Held b since hold) = Held b (f since) (waits hold)
    waits (Waiting ps t) = Waiting ps (f t)
    waits (Doubted t) = Doubted (f t)
    waits other = other

-- | The one way out: an id loses its place, and an output says so and how,
-- at the head of those said so far. An id that had no place is said to be
-- gone too: it was learned and let go in one step.
leave :: (Ord h) => h -> End -> Ledger p h b -> [Output p h b] -> (Ledger p h b, [Output p h b])
leave h end (Ledger room heldRoom places held) said =
  (Ledger room heldRoom (Map.delete h places) held', Gone h end : said)
  where
    held' = case Map.lookup h places of
      Just old | isHeld old, held > 0 -> held - 1
      _ -> held
