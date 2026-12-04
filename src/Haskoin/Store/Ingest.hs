-- |
-- Module      : Haskoin.Store.Ingest
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- How transactions get from the nodes that a store is a peer of to the
-- mempool that its fleet shares: one pure machine, 'step', that decides
-- everything between an announcement and the pool's verdict.
-- @docs\/mempool-ingestion.md@ has what it must guarantee (T1 to T7) and
-- what it may assume of a node (A1 to A8); this module is written to be
-- checked against that, and @Haskoin.Store.IngestSpec@ does the checking.
--
-- = Why one machine
--
-- The path was five stages joined by IO code, each free to lose a
-- transaction on terms of its own: a full queue, a request forgotten after
-- twenty seconds, a store out of sync for a moment. Each loss was excused
-- by "a peer announces again", and a node announces a transaction to a
-- peer once. Every stage passed its tests, and stores fell thousands of
-- transactions behind their nodes. What was wrong was in how the stages
-- compose, where nothing was stated and so nothing could be checked.
--
-- = The shape of it
--
-- * __Every id has one place__ ('Place'): wanted, asked of a peer, or
--   held with its body. The places are the values of one map, so an id is
--   never in two, and it leaves the map through one function, which says
--   why in an output ('Gone'). Nothing leaves in silence. The map is in
--   "Haskoin.Store.Ingest.Ledger", which this module cannot reach into:
--   so it holds of every state by construction.
--
-- * __An id gets a place once the pool says that it has not decided on
--   it__ ('Check', 'Checked'). What a peer names is first asked of the
--   pool, and what is settled never takes room. A machine that gave the
--   named ids a place while it asked went round for ever on a mempool
--   larger than its room: each reading named the settled ones first, and
--   they took the room of those that it lacked.
--
-- * __A peer that connects owes what its node took before__, which the
--   node will not announce. A source is asked for its mempool when it
--   connects, once; when a peer that is none connects, the RPC of a node
--   is read again, since it may be that node's. After that a node
--   announces every transaction that it takes, so a peer of the network
--   is read again only for a block taken back ('Reverted') or for what
--   the store gave up, and by no clock (@sweep@).
--
-- * __A source has answered when it says so, or when it had the time.__
--   A peer cannot say that it has named its whole mempool: the protocol
--   has no word for it, so it is given a time ('sweepWait'). The RPC of a
--   node can ('SourceUp', 'Answered'), and is not waited for. What the
--   store says of its mempool ('standing') depends on it, and nothing
--   that the machine does.
--
-- * __Giving up is allowed, and remembered.__ When there is no room, when
--   a peer goes, when a request gets no answer, the id is given up with a
--   reason and the machine is /dirty/. A dirty machine reads the whole
--   mempool of its sources again ('Sweep'), which names every transaction
--   that was given up and that a node still has: that is what makes every
--   loss temporary. A peer of the network is read for it ten minutes
--   after its last reading at the soonest ('recoverGap'): what is lost
--   meanwhile is late, never gone. Before giving up, the machine asks
--   the other peers that named an id for it, and asks every peer for
--   what a held transaction spends from (@seek@): those need no reading.
--
-- * __A window for each peer__, the most requests out to it: it grows
--   with every answer and halves when a request gets none, between the
--   bounds of the configuration.
--
-- * __A transaction that spends from one the machine is still fetching
--   waits for it__, and is offered when that one settles. A chain of
--   transactions that arrives in any order is offered root first, one
--   offer each.
--
-- * __What the pool lacks of what a held transaction spends from is asked
--   for__ (@seek@), of every peer, at once. It is not waited for: nothing
--   says that it will come by itself.
--
-- * __A stranger is not taken at its word.__ A peer is a node of the
--   operator ('Own'), or a stranger. What a node of the operator names or
--   sends is __vouched for__, and the pool takes it as the node did. What
--   only strangers named is looked at by the runner before it is offered:
--   forged, it is given up ('Forged'); if the store cannot tell, it is
--   held until a node of the operator names it, or given up
--   ('Unverified', 'Doubted').
--
-- = What the runner does
--
-- 'step' takes an 'Input' and gives 'Output's. The runner turns messages
-- of peers, answers of Redis and the clock into inputs, and carries out
-- the outputs: it sends, asks Redis, offers to the pool, and counts. It
-- decides nothing. A 'Check' and an 'Offer' are answered later by
-- 'Checked' and 'Offered', so that what may happen in between is a matter
-- of the order of inputs, which the specs go through exhaustively.
--
-- The peers, the ids and the bodies can be of any type that can be
-- compared, so that the specs run the machine on small numbers.
module Haskoin.Store.Ingest
  ( -- * The machine
    Ingest,
    Config (..),
    defaultConfig,
    start,
    step,
    Input (..),
    Output (..),
    Verdict (..),
    End (..),
    Reason (..),
    Tick,

    -- * Reading it
    Place (..),
    Hold (..),
    placeOf,
    ids,
    idCount,
    pending,
    holding,
    isDirty,
    Standing (..),
    standing,
    everSynced,
    vouchedFor,
    hasSource,
    sourceCount,
    windowOf,

    -- * For the specs
    wellFormed,
    rebase,
  )
where

-- Every function of this module handles every case: GHC checks it with
-- @-Wincomplete-patterns@ of @-Wall@, and the package has no warning. None
-- calls itself: the machine goes through finite maps and lists with folds,
-- so each step ends. The model checker goes through every state of its
-- worlds (@Haskoin.Store.Ingest.Model@): a step that failed would fail
-- it, and one that did not end would keep it from finishing.

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Haskoin.Store.Ingest.Ledger
  ( End (..),
    Hold (..),
    Ledger,
    Output (..),
    Place (..),
    Reason (..),
    Tick,
    heldOf,
    newLedger,
    placesOf,
    rehold,
    retarget,
    retime,
  )
import Haskoin.Store.Ingest.Ledger qualified as L

-- | The bounds and the waits of a machine.
data Config = Config
  { -- | the most ids that the machine keeps a place for
    room :: !Int,
    -- | the most transactions that it holds the body of
    heldRoom :: !Int,
    -- | the fewest and the most requests out to one peer
    minWindow :: !Int,
    maxWindow :: !Int,
    -- | how long a request waits for its answer
    patience :: !Tick,
    -- | how long a source that does not say when it has named its whole
    -- mempool is given to name it, from when it was asked, before the
    -- machine says that the pool has caught up ('standing'): a peer,
    -- whose protocol has no word for that
    sweepWait :: !Tick,
    -- | how long a transaction is held for transactions that it spends
    -- from and that do not come
    orphanLife :: !Tick,
    -- | the least time before a transaction that waits for others is
    -- offered again whether they came or not; it doubles from there
    retry :: !Tick,
    -- | the least time between two readings of a source
    sweepGap :: !Tick,
    -- | the least time between two readings of a peer of the network,
    -- one that does not say when it has answered, for what was given up
    -- (@wants@ of @sweep@): it announces all that it takes, and a reading
    -- brings back only what the store let go
    recoverGap :: !Tick,
    -- | a reading of a source that says when it has answered, the RPC of
    -- a node, this often even when nothing was given up, or 0 for none.
    -- A peer of the network is read by no clock: it announces what it
    -- takes.
    sweepEvery :: !Tick,
    -- | and this often while peers name transactions that the pool
    -- lacks: not more than 'sweepEvery', and never sooner than 'sweepGap'
    sweepFast :: !Tick
  }
  deriving (Eq, Ord, Show)

-- | The bounds of a store: room for the ids of two full mempools of
-- Bitcoin Core, a hundred thousand bodies, windows from 16 to 4,096, a
-- request and a peer asked for its mempool each given twenty seconds,
-- an orphan twenty minutes, offered again
-- after two seconds and then twice as long each time. A source is read
-- at most every ten seconds; a peer of the network at most every ten
-- minutes for what was given up; the RPC of a node every thirty seconds
-- while transactions come, and at least every minute.
defaultConfig :: Config
defaultConfig =
  Config
    { room = 1000000,
      heldRoom = 100000,
      minWindow = 16,
      maxWindow = 4096,
      patience = 20000,
      sweepWait = 20000,
      orphanLife = 1200000,
      retry = 2000,
      sweepGap = 10000,
      recoverGap = 600000,
      sweepEvery = 60000,
      sweepFast = 30000
    }

-- | What the machine knows of a peer.
data Link h = Link
  { -- | whether it gives its whole mempool when asked
    source :: !Bool,
    -- | the most requests out to it
    window :: !Int,
    -- | the requests out to it
    out :: !Int,
    -- | the ids that it named and that are wanted, with the time since
    -- which each is wanted of it: the oldest is asked for first
    queue :: !(Set (Tick, h)),
    -- | the requests out to it, with the time of each: the oldest times
    -- out first
    asks :: !(Set (Tick, h)),
    -- | when its mempool was last asked for
    swept :: !(Maybe Tick),
    -- | whether something was given up since, that it may still have
    owed :: !Bool,
    -- | whether the pool lost what it had since, so that the reading
    -- that is owed waits for no more than 'sweepGap', whatever the peer
    urgent :: !Bool,
    -- | how long after its mempool was asked for it is asked for again,
    -- when nothing else has it asked for
    every :: !Tick,
    -- | whether a peer named a transaction that the pool lacked, since
    -- its mempool was asked for
    lively :: !Bool,
    -- | whether it is a node of the operator, which is taken at its word
    own :: !Bool,
    -- | when its mempool was first asked for since the store last may
    -- have missed something of it ('missed'): a reading from which
    -- nothing is known to be missing, and which is whole once the peer
    -- had the time to answer ('standing')
    since :: !(Maybe Tick),
    -- | whether it says when it has named its whole mempool ('Answered'):
    -- the RPC of a node can, a peer of the protocol cannot
    tells :: !Bool,
    -- | of a source that says so, how many readings asked of it it has
    -- not yet said that it answered: it answers them in the order asked
    unanswered :: !Int,
    -- | of those, how many were asked before the store last may have
    -- missed something of it ('missed'): what they name says nothing of
    -- what was missed
    stale :: !Int,
    -- | whether it said that it answered a reading asked since 'since':
    -- it has answered, and no time need pass (@settleUp@)
    answered :: !Bool
  }
  deriving (Eq, Ord, Show)

-- | The machine.
data Ingest p h b = Ingest
  { config :: !Config,
    now :: !Tick,
    -- | whether the store has the blocks of its nodes
    synced :: !Bool,
    -- | whether it ever had them, since it started: until then nothing
    -- that a peer names or sends is taken in ('react')
    begun :: !Bool,
    -- | where each id is, and how many transactions are held: what
    -- only "Haskoin.Store.Ingest.Ledger" can change
    ledger :: !(Ledger p h b),
    links :: !(Map p (Link h)),
    -- | for a transaction, those held that wait for it
    waiters :: !(Map h (Set h)),
    -- | those held that wait, by the time to offer them again
    tries :: !(Set (Tick, h)),
    -- | those held that are ready to offer
    ready :: !(Set h),
    -- | those held whose offer could not be judged
    later :: !(Set h),
    -- | the ids with a place that a node of the operator named or sent,
    -- or that such a transaction spends from
    vouched :: !(Set h),
    -- | those held that wait for a node of the operator to name them, by
    -- the time to give them up
    doubts :: !(Set (Tick, h)),
    -- | whether something was given up that a node may still have
    dirty :: !Bool,
    -- | whether the machine has, since it started or since the pool lost
    -- what it had, read its sources and seen the pool decide on all
    -- that they named ('standing'). It is false while there is no source.
    caughtUp :: !Bool,
    -- | whether the fleet tip is the store's best block, as the runner
    -- was last told ('AtTip'): the machine does not catch up before it
    -- is (@settleUp@)
    atTip :: !Bool,
    -- | how many questions to the pool about what a peer named have no
    -- answer yet: ids that have no place, and may get one
    checking :: !Int
  }
  deriving (Eq, Ord, Show)

-- | What happens to the machine.
data Input p h b
  = -- | the time
    Tick !Tick
  | -- | a peer connected; whether it is a source
    PeerUp !p !Bool
  | -- | a source connected that says when it has named its whole mempool
    -- ('Answered'): the RPC of a node
    SourceUp !p
  | -- | a source that says so has named all that the oldest reading that
    -- it had not answered asked for
    Answered !p
  | -- | a peer that is there is a node of the operator
    Own !p
  | -- | a peer is gone
    PeerDown !p
  | -- | whether the store has the blocks of its nodes
    Synced !Bool
  | -- | the chain moved by more than a block or two, and the store does
    -- not have the blocks of its nodes: until it has them, what the pool
    -- has is not the mempool of the nodes
    Moved
  | -- | the store took back a block or more of its chain. A node puts the
    -- transactions of a block that it takes back in its mempool again,
    -- and announces none of them: each source is read once more
    Reverted
  | -- | the runner dropped messages of peers, for want of room: what they
    -- named or sent may be lost, as if the machine had given it up
    Dropped
  | -- | a peer named transactions (@inv@)
    Named !p ![h]
  | -- | a transaction came: from a peer, or from a client of the store
    Body !(Maybe p) !h !b
  | -- | a peer does not have what it was asked for (@notfound@)
    Missing !p ![h]
  | -- | the answer to a 'Check' of what a peer named: those that are
    -- settled, and those that are not
    Checked !p ![h] ![h]
  | -- | a 'Check' that got no answer
    Unchecked !p ![h]
  | -- | the pool's verdict on an 'Offer'
    Offered !h !(Verdict h)
  | -- | the pool lost what it had
    Emptied
  | -- | whether the fleet tip is the store's best block. The pool is the
    -- mempool at the fleet tip, and a store whose tip is far behind
    -- empties it when it moves the tip ('Haskoin.Store.Fleet.Member.farthest'):
    -- until the tip is there, the machine does not catch up. The runner
    -- tells it after an emptying that the move made ('Emptied'), never
    -- before.
    AtTip !Bool
  deriving (Eq, Ord, Show)

-- | What the pool says of an offer.
data Verdict h
  = -- | it has the transaction now, or a block does
    Settled
  | -- | it lacks these transactions that this one spends from
    Orphan ![h]
  | -- | it could not say: ask again
    Again
  | -- | not offered: no node takes it. A signature of it does not verify,
    -- or it spends more than it has. Only of what is not vouched for.
    Forged
  | -- | not offered: the store cannot verify it, and no node of the
    -- operator named it
    Unverified
  deriving (Eq, Ord, Show)

-- | A machine with nothing in it and no peer, at a time. It is at the
-- fleet tip ('AtTip'): a machine that is never told of a fleet, as in the
-- specs, has no tip to wait for. The runner of a store with a fleet tells
-- it that it is not, before anything else.
start :: Config -> Tick -> Ingest p h b
start config now =
  Ingest
    { config,
      now,
      synced = False,
      begun = False,
      ledger = newLedger (max 0 config.room) (max 0 config.heldRoom),
      links = Map.empty,
      waiters = Map.empty,
      tries = Set.empty,
      ready = Set.empty,
      later = Set.empty,
      vouched = Set.empty,
      doubts = Set.empty,
      dirty = False,
      caughtUp = False,
      atTip = True,
      checking = 0
    }

-- | The places of the ids.
places :: Ingest p h b -> Map h (Place p h b)
places s = placesOf s.ledger

-- | Change the ledger of a machine with one of the functions that keep
-- every id in its place.
edit :: (Ledger p h b -> Ledger p h b) -> Ingest p h b -> Ingest p h b
edit f s = s {ledger = f s.ledger}

-- | Where an id is, if the machine has it.
placeOf :: (Ord h) => h -> Ingest p h b -> Maybe (Place p h b)
placeOf h s = Map.lookup h (places s)

-- | The ids that the machine has a place for.
ids :: Ingest p h b -> Set h
ids s = Map.keysSet (places s)

-- | How many ids the machine has a place for. It is said after every
-- event, and @Set.size (ids s)@ makes a set of them all to count it: 0.8
-- milliseconds for 65,000 ids on a desktop, after each transaction that
-- comes. That was what a store of Bitcoin spent its time on while it took
-- a whole mempool: it took in 380 transactions a second with a core
-- busy, and 2,300 a second without it.
idCount :: Ingest p h b -> Int
idCount s = Map.size (places s)

-- | How many requests are out: what the health check of a store counts.
pending :: Ingest p h b -> Int
pending s = sum (map (.out) (Map.elems s.links))

-- | How many bodies are held.
holding :: Ingest p h b -> Int
holding s = heldOf s.ledger

-- | Whether something was given up that a node may still have, and a
-- source has not been read since, or there is none to read.
isDirty :: Ingest p h b -> Bool
isDirty s = s.dirty || any (\l -> l.source && l.owed) (Map.elems s.links)

-- | How the pool stands with what the store can know of the mempool, in
-- one of two values: @mempool.synced@ of @\/health@ is true for the
-- second. It is never "unknown": a store always says whether its pool is
-- as full as its sources, or its peers, let it be.
--
-- A /source/ is a peer that gives its whole mempool when asked: a node of
-- the operator that lets the store ask, a peer that answers @mempool@,
-- or the RPC of a node. With one, the pool is measured against what the
-- sources have (@settleUp@). With none, there is nothing to measure it
-- against, and the pool holds what peers announced since they connected:
-- the store is as synchronised as it can be once it has a peer and the
-- blocks of its nodes.
--
-- Neither word says that the pool is the mempool of the whole network.
-- A peer announces only what it takes from now on, and the RPC of a node
-- gives that node's mempool, which no node can know to be whole either.
data Standing
  = -- | With a source: the machine has not yet read every source and seen
    -- the pool decide on all that they named, since the last source came
    -- after none, since the pool lost what it had, or since the chain
    -- moved far; or the fleet tip has not reached the store's best block
    -- since. With no source: the store has no peer, does not have the
    -- blocks of its nodes, or its fleet tip is not at its best block.
    PoolSyncing
  | -- | it is not syncing: as full as its sources, or its peers, let it be
    PoolSynced
  deriving (Eq, Ord, Show)

-- | How the pool stands, a t'Standing'. It is what a store says in its
-- health, and nothing in the machine depends on it.
--
-- With no source, it is synced as soon as the store has a peer, has the
-- blocks of its nodes, and its fleet tip is at its best block. The last is
-- the rule of a source too (@settleUp@): a store whose tip is far behind
-- empties the pool when it moves the tip there.
standing :: Ingest p h b -> Standing
standing s
  | hasSource s = if s.caughtUp then PoolSynced else PoolSyncing
  | not (Map.null s.links) && s.synced && s.atTip = PoolSynced
  | otherwise = PoolSyncing

-- | Whether the pool has been synced at least once since the store
-- started, given whether it had been before this state of the machine.
-- The runner keeps it from one step to the next: the machine does not, so
-- that two states that differ only in their past are one state for the
-- model checker (@Haskoin.Store.Ingest.Model@).
everSynced :: Bool -> Ingest p h b -> Bool
everSynced before s = before || standing s == PoolSynced

-- | The peers that give their whole mempools when asked: those whose
-- mempool the pool is measured against.
sources :: Ingest p h b -> [Link h]
sources s = filter (.source) (Map.elems s.links)

-- | Note that the machine caught up, when it did: it is in sync, a source
-- is there, each source was asked for its mempool and
-- answered, none owes a reading, nothing was given up that
-- a node may still have, no question to the pool is on its way, and
-- nothing that a node of the operator vouched for has a place.
--
-- Nothing in the protocol says that the answer of a source is all there.
-- A node names its mempool in as many messages as it takes, and in none
-- when it has nothing; and what it names while it is asked may be a
-- transaction that it just took, and no part of the answer. So a peer
-- has answered when as long passed as it is given ('sweepWait'): a node
-- that named nothing by then is taken to have nothing. The ids that it
-- named are then on their way, and the machine has caught up when none
-- is left. A store whose nodes are peers therefore says that it is
-- syncing for that long at least, twenty seconds by default, after it
-- starts.
--
-- A source that says when it has named all of its mempool ('SourceUp',
-- 'Answered') has answered when it says so, and no time need pass. The
-- RPC of a node does: what @getrawmempool@ returns is the whole mempool
-- at once. A store whose node of the operator is its RPC is in sync as
-- soon as it has taken in what the node named, a second after it starts
-- on a regtest, where it waited the twenty seconds of a peer before. An
-- answer counts only for a reading asked since the store last may have
-- missed something of the node, as the time does ('missed').
--
-- The time is counted from the first reading since the store last may
-- have missed something of the node ('since', 'missed'), and not from
-- the last reading: a node that is read more often than it is given to
-- answer would otherwise never have answered. A reading that is owed for
-- a node of the operator to vouch for what a stranger named ('oweOwn')
-- does not start the count again: nothing of the node was missed, and a
-- store that strangers kept naming such transactions to would never
-- have caught up.
--
-- Every source counts, a stranger that answers @mempool@ too: a store
-- whose peers are all strangers has nothing else to measure its pool
-- against. But only what a node of the operator vouched for has to be
-- settled. A transaction
-- that only strangers named, and that the store cannot verify, keeps
-- its place for twenty minutes, and is no part of what the pool should
-- have: a store among strangers said that it was filling for as long
-- as one was held, which was always.
--
-- A machine that loses its last source has not caught up when one is
-- back: what that source took meanwhile is not known. Until then it says
-- what a store with no source says ('standing').
--
-- Nor has it caught up while the fleet tip is not at the store's best
-- block ('AtTip'). The pool is the mempool at the fleet tip. After a move
-- of more than 'Haskoin.Store.Fleet.Member.farthest' blocks, the store
-- had its blocks and read its node, and said that it was in sync, for
-- the second before its member moved the tip and emptied the pool: then
-- it said that it was syncing again, for ten seconds. A tip that falls
-- behind for a block, once the machine caught up, changes nothing: a
-- move of a block or two empties nothing, and a longer one is 'Moved'.
-- The other way round, a machine that caught up after the tip reached
-- the block and then sees the pool emptied is told 'Emptied' first, by
-- the runner, before it is told that the tip is there.
settleUp :: Ingest p h b -> Ingest p h b
settleUp s
  | null nodes = if s.caughtUp then s {caughtUp = False} else s
  | s.caughtUp = s
  | s.synced && s.atTip && all heard nodes && not s.dirty && s.checking == 0 && Set.null s.vouched =
      s {caughtUp = True}
  | otherwise = s
  where
    nodes = sources s
    heard l
      | l.answered = True
      | otherwise = case l.since of
          Just at -> s.now - at >= s.config.sweepWait
          Nothing -> False

-- | The store may have missed something that a source has: it owes a
-- reading, and what it read before is no longer all that the source has.
-- The readings that it has not answered yet were asked before: their
-- answers are no longer whole either.
missed :: Link h -> Link h
missed l = l {owed = True, since = Nothing, stale = l.unanswered, answered = False}

-- | A source that says when it has named its whole mempool said so, for
-- the oldest reading that it had not answered. It answers in the order
-- asked, so that reading is known. One asked before the store last may
-- have missed something answers nothing ('missed'). Of a peer that does
-- not say so, or that owes no answer, it is no word at all.
answer :: Link h -> Link h
answer l
  | not l.tells || l.unanswered <= 0 = l
  | l.stale > 0 = l {unanswered = l.unanswered - 1, stale = l.stale - 1}
  | otherwise = l {unanswered = l.unanswered - 1, answered = True}

-- | Whether a peer gives its whole mempool when asked. Without one, what
-- the store misses stays missed.
hasSource :: Ingest p h b -> Bool
hasSource s = any (.source) (Map.elems s.links)

-- | How many peers give their whole mempool when asked.
sourceCount :: Ingest p h b -> Int
sourceCount s = length (filter (.source) (Map.elems s.links))

-- | The window of a peer.
windowOf :: (Ord p) => p -> Ingest p h b -> Maybe Int
windowOf p s = (.window) <$> Map.lookup p s.links

-- | A step of the machine, given the transactions that a body spends
-- from: what it becomes, and what the runner is to do, in order.
step ::
  (Ord p, Ord h) =>
  (b -> [h]) ->
  Input p h b ->
  Ingest p h b ->
  (Ingest p h b, [Output p h b])
step parents input s0 =
  let (s1, o1) = react parents input s0
      (s2, o2) = pump s1
   in (settleUp s2, o1 <> o2)

-- | A machine and what it has said so far, newest first.
type Acc p h b = (Ingest p h b, [Output p h b])

-- | What an input does, before the machine looks for what it can do next.
react :: (Ord p, Ord h) => (b -> [h]) -> Input p h b -> Ingest p h b -> (Ingest p h b, [Output p h b])
react parents input s = case input of
  Tick t -> done (onTick (max s.now t) (s {now = max s.now t}, []))
  PeerUp p src -> (connect p src False s, [])
  SourceUp p -> (connect p True True s, [])
  Answered p -> (s {links = Map.adjust answer p s.links}, [])
  Own p -> (s {links = Map.adjust (\l -> l {own = True}) p s.links}, [])
  PeerDown p -> done (peerDown p (s, []))
  Synced b -> (s {synced = b, begun = s.begun || b}, [])
  -- A long move of the chain: the blocks that the store does not have yet
  -- confirm transactions that the pool still has, or put back in the
  -- mempool of a node those of the blocks that it left, which a node does
  -- not announce. The store says that it is syncing from that moment,
  -- and not only once it is a few blocks behind, and its health had the
  -- time to say so. Every source is read again as soon as the store has
  -- the blocks, without the gap after its last reading: the move is
  -- reason enough. The store has caught up again when they answered and
  -- the pool decided on what they named (@settleUp@): on a regtest with
  -- the RPC of its node, a moment after it has the blocks.
  Moved -> (s {synced = False, caughtUp = False, links = Map.map reread s.links}, [])
  -- A block taken back: the node puts its transactions in its mempool
  -- again, and announces none of them to a peer, which only a reading
  -- names (A1). Every source is read once more, as after a long move, as
  -- soon as the store has the blocks. What the store says of its pool is
  -- left as it is: a move of a block or two is no long move.
  Reverted -> (s {links = Map.map reread s.links}, [])
  Dropped -> (s {dirty = True}, [])
  -- Until the store first has the blocks of its nodes, nothing that a
  -- peer names or sends is taken in. The store could not place it: the
  -- pool decides on a transaction from the outputs that it spends, and
  -- those are in blocks that the store has not yet. And by the time that
  -- it has them, most of what was named is in a block. A store that took
  -- 160,000 blocks in half an hour fetched what its node named
  -- meanwhile, held thousands of transactions that it could not place,
  -- and gave them up for seven minutes after it had its blocks.
  --
  -- Nothing is lost by it: a source has not been asked for its mempool
  -- yet, and is asked when the store has its blocks ('sweep'), which
  -- names all that its node has then.
  --
  -- A store that had its blocks and is a block behind for a moment goes
  -- on as before: it keeps what is named, and asks for nothing until it
  -- has the block ('pump').
  Named _ _ | not s.begun -> (s, [])
  Body (Just _) _ _ | not s.begun -> (s, [])
  Named p hs
    | Map.member p s.links ->
        -- what has a place is named by one more peer; the rest is asked
        -- of the pool before it gets one
        let one (st, new) h
              | Map.member h (places st) = (again h (vouchBy p h (also p h st)), new)
              | otherwise = (st, h : new)
            -- a stranger names again what is held for a node of the
            -- operator to name: a node still has it, and theirs may
            again h st = if doubted st h then oweOwn st else st
            (s', fresh) = foldl' one (s, []) hs
         in if null fresh then (s', []) else (s' {checking = s'.checking + 1}, [Check p (reverse fresh)])
    -- a peer that the machine does not know: it cannot be asked
    | otherwise -> (s, [])
  Body from h b -> done (body parents from h b (s, []))
  Missing p hs -> done (foldl' (unanswered NodeHasNot False p) (s, []) hs)
  Checked p settled unsettled ->
    done (foldl' (unsettled' p) (foldl' settle (answeredCheck s, []) settled) unsettled)
  Unchecked p hs -> done (foldl' (unchecked p) (answeredCheck s, []) hs)
  Offered h v -> done (offered h v (s, []))
  -- The pool lost what it had: only a reading of each source gives it
  -- back, a peer of the network too, after the gap and not after
  -- 'recoverGap' ('urgent').
  Emptied -> (s {dirty = True, caughtUp = False, links = Map.map lost s.links}, [])
    where
      lost l = if l.source then (missed l) {urgent = True} else l
  AtTip b -> (s {atTip = b}, [])
  where
    -- a source is read again as soon as the store has the blocks, without
    -- the gap after its last reading: as if it had just connected
    reread l = if l.source then (missed l) {swept = Nothing} else l
    done (s', outs) = (s', reverse outs)
    -- one question to the pool fewer is on its way
    answeredCheck st = st {checking = max 0 (st.checking - 1)}

-- | One more peer named an id that has a place.
also :: (Ord p, Ord h) => p -> h -> Ingest p h b -> Ingest p h b
also p h s = case Map.lookup h (places s) of
  Just (Wanted ms) | Map.notMember p ms -> queued p h (put (Wanted (Map.insert p s.now ms)))
  Just (Asked q t ps) | p /= q -> put (Asked q t (Set.insert p ps))
  _ -> s
  where
    put place = edit (retarget h place) s

-- | A peer connects: whether it is a source, and whether it says when it
-- has named its whole mempool. A peer that is there already is left as
-- it is.
connect :: (Ord p) => p -> Bool -> Bool -> Ingest p h b -> Ingest p h b
connect p src tells s
  | Map.member p s.links = s
  | otherwise =
      let link =
            Link
              { source = src,
                window = s.config.minWindow,
                out = 0,
                queue = Set.empty,
                asks = Set.empty,
                swept = Nothing,
                owed = False,
                urgent = False,
                every = max s.config.sweepGap s.config.sweepFast,
                lively = False,
                own = False,
                since = Nothing,
                tells,
                unanswered = 0,
                stale = 0,
                answered = False
              }
          -- A node names to a peer nothing that it took before the peer
          -- connected (A1). A peer that is a source is asked for its
          -- mempool, which has it. One that is none is not, so what its
          -- node took until now is owed by the sources that announce
          -- nothing: one of them may be that node's RPC, read before.
          --
          -- Without this, a store that had the RPC of a node and was
          -- its peer read the RPC, connected a moment later, and never
          -- had what the node took in between: one test in many ended
          -- with four transactions lost, one for each of four that were
          -- sent at once, and all that spent from them waiting.
          --
          -- A source that is a peer of the network owes nothing for it.
          -- Its node announced to it all that it took since it connected,
          -- and its first reading named what it took before. Read again
          -- for every peer that came, a store with discovery read every
          -- source each time that a peer came, all day.
          others
            | src = s.links
            | otherwise = Map.map (\l -> if l.source && l.tells then missed l else l) s.links
       in s {links = Map.insert p link others}

-- | Put an id, wanted of a peer since now, among those to ask it for.
queued :: (Ord p, Ord h) => p -> h -> Ingest p h b -> Ingest p h b
queued p h s = s {links = Map.adjust (\l -> l {queue = Set.insert (s.now, h) l.queue}) p s.links}

-- | An id that has a place and is not held is wanted of these peers, since
-- now.
want :: (Ord p, Ord h) => h -> Set p -> Ingest p h b -> Ingest p h b
want h ps s = foldl' (\st p -> queued p h st) placed ps
  where
    placed = edit (retarget h (Wanted (Map.fromSet (const s.now) ps))) s

-- | An id is no longer wanted of the peers that it was wanted of: it is
-- out of their queues. Its place is for the caller to change.
unwant :: (Ord p, Ord h) => h -> Map p Tick -> Ingest p h b -> Ingest p h b
unwant h ms s = s {links = Map.foldlWithKey' out s.links ms}
  where
    out ls p t = Map.adjust (\l -> l {queue = Set.delete (t, h) l.queue}) p ls

-- | An id is given up, for a reason, wherever it is. It is something that
-- a node may still have, unless the node said that it has not.
forget :: (Ord p, Ord h) => Reason -> h -> Acc p h b -> Acc p h b
forget why h acc =
  let (s, said) = leave h (GaveUp why) acc
   in (s {dirty = s.dirty || mayHave why}, said)
  where
    -- A node may have what was given up for any reason but these. It
    -- said itself that it has it not; no node takes what is forged; and
    -- what was not vouched for is named again by a node of the operator
    -- that has it, at its next reading, with no need to ask for one.
    mayHave = \case
      NodeHasNot -> False
      IsForged -> False
      NotVouched -> False
      _ -> True

-- | The one way out of the machine: the id loses its place, the indexes
-- that mention it are put right, and an output says how it left. An id
-- that has no place leaves too, with the same word: it was learned and
-- let go in the same step.
leave :: (Ord p, Ord h) => h -> End -> Acc p h b -> Acc p h b
leave h end (s, said) =
  let s' = unplace h s
      (ledger, said') = L.leave h end s'.ledger said
   in (s' {ledger, vouched = Set.delete h s'.vouched}, said')

-- | Take an id out of every index that its place puts it in. Its place
-- is for the caller to change or to delete.
unplace :: (Ord p, Ord h) => h -> Ingest p h b -> Ingest p h b
unplace h s = case Map.lookup h (places s) of
  Just (Wanted ms) -> unwant h ms s
  Just (Asked p t _) -> answered p t h s
  Just (Held _ _ hold) -> unhold h hold s
  _ -> s

-- | A request to a peer is no longer out.
answered :: (Ord p, Ord h) => p -> Tick -> h -> Ingest p h b -> Ingest p h b
answered p t h s = s {links = Map.adjust (\l -> l {out = l.out - 1, asks = Set.delete (t, h) l.asks}) p s.links}

-- | Take a held transaction out of the indexes of what it waits for.
unhold :: (Ord h) => h -> Hold h -> Ingest p h b -> Ingest p h b
unhold h hold s = case hold of
  Ready -> s {ready = Set.delete h s.ready}
  Offering -> s
  Waiting ps t ->
    s
      { tries = Set.delete (t, h) s.tries,
        waiters = foldl' (\w p -> Map.update (nonEmpty . Set.delete h) p w) s.waiters ps
      }
  Later -> s {later = Set.delete h s.later}
  Doubted t -> s {doubts = Set.delete (t, h) s.doubts}
  where
    nonEmpty x = if Set.null x then Nothing else Just x

-- | Whether a node of the operator named or sent a transaction, or one
-- that spends from it: the runner offers such a transaction as the node
-- took it, and looks first at any other.
vouchedFor :: (Ord h) => h -> Ingest p h b -> Bool
vouchedFor h s = Set.member h s.vouched

-- | A peer named or sent a transaction that has a place: if the peer is
-- a node of the operator, the transaction is vouched for.
vouchBy :: (Ord p, Ord h) => p -> h -> Ingest p h b -> Ingest p h b
vouchBy p h s = case Map.lookup p s.links of
  Just l | isOwn l -> vouch h s
  _ -> s

-- | Whether a peer is a node of the operator.
isOwn :: Link h -> Bool
isOwn l = l.own

-- | A transaction that has a place is vouched for, and with it every
-- transaction that it waits for, and that those wait for: a node that
-- took a transaction took what it spends from, or a block has it. One
-- that was held to be vouched for is ready to offer.
vouch :: (Ord h) => h -> Ingest p h b -> Ingest p h b
vouch h s = foldl' one s (awaited h s)
  where
    one st x = case Map.lookup x (places st) of
      Just (Held _ _ hold@(Doubted _)) -> makeReady x (unhold x hold st) {vouched = Set.insert x st.vouched}
      Just _ -> st {vouched = Set.insert x st.vouched}
      Nothing -> st

-- | A transaction, those that it waits for, and those that they wait
-- for, to the end.
awaited :: (Ord h) => h -> Ingest p h b -> [h]
awaited h s = closure (\x -> case Map.lookup x (places s) of Just (Held _ _ (Waiting ps _)) -> ps; _ -> Set.empty) h

-- | A transaction, those that wait for it, and those that wait for
-- them, to the end.
family :: (Ord h) => h -> Ingest p h b -> [h]
family h s = closure (\x -> Map.findWithDefault Set.empty x s.waiters) h

-- | All that is reached from one by a relation. It ends: each round
-- takes what the last one found and was not found before, of a set that
-- only grows, among the ids of the machine.
closure :: (Ord h) => (h -> Set h) -> h -> [h]
closure next h = Set.toList (fst (until (Set.null . snd) grow (Set.singleton h, Set.singleton h)))
  where
    grow (seen, frontier) =
      let found = Set.unions (map next (Set.toList frontier)) `Set.difference` seen
       in (Set.union seen found, found)

-- | An id got a place: it is vouched for if a transaction that waits for
-- it is.
inherit :: (Ord h) => h -> Ingest p h b -> Ingest p h b
inherit h s
  | any (\c -> Set.member c s.vouched) (Set.toList (Map.findWithDefault Set.empty h s.waiters)) = vouch h s
  | otherwise = s

-- | Give up a transaction and all that waits for it, for one reason:
-- what spends from a transaction that no node takes, or that nobody
-- vouches for, is no better than it.
disown :: (Ord p, Ord h) => Reason -> h -> Acc p h b -> Acc p h b
disown why h acc@(s, _) = foldl' (\a c -> forget why c a) acc (family h s)

-- | The pool has decided on an id: it leaves, whether it had a place or
-- was only being checked, and what waited for it is ready.
settle :: (Ord p, Ord h) => Acc p h b -> h -> Acc p h b
settle acc h = wake h (leave h Done acc)

-- | The transactions that waited for one are let go of it, and those that
-- wait for nothing else are ready.
wake :: (Ord h) => h -> Acc p h b -> Acc p h b
wake h (s, said) = (foldl' free s {waiters = Map.delete h s.waiters} children, said)
  where
    children = maybe [] Set.toList (Map.lookup h s.waiters)
    free st c = case Map.lookup c (places st) of
      Just (Held _ _ (Waiting ps t)) ->
        let rest = Set.delete h ps
         in if Set.null rest
              then (edit (rehold c Ready) st) {tries = Set.delete (t, c) st.tries, ready = Set.insert c st.ready}
              else edit (rehold c (Waiting rest t)) st
      _ -> st

-- | The pool has not decided on an id that a peer named: it is wanted of
-- that peer, if the peer is still there and there is room.
unsettled' :: (Ord p, Ord h) => p -> Acc p h b -> h -> Acc p h b
unsettled' p acc@(s, said) h
  -- the peer left while the pool was asked: it cannot be asked for it
  | Map.notMember p s.links = if Map.member h (places s) then acc else forget PeerGone h acc
  | Map.member h (places s) = (vouchBy p h (also p h s), said)
  | otherwise = case L.put h (Wanted (Map.singleton p s.now)) s.ledger of
      Just ledger -> (vouchBy p h (inherit h (told (queued p h s {ledger}))), said)
      Nothing -> forget NoRoom h acc

-- | The pool could not say whether it decided on an id that a peer
-- named: the id is wanted of that peer all the same, if the peer is
-- still there and there is room, and given up otherwise. The offer of
-- the transaction asks the pool again, and a transaction that it has is
-- settled then, at the cost of a request.
--
-- Given up at once, as it was, the id made the store dirty, and only a
-- reading of the sources brought it back: ten minutes later, for a peer
-- of the network ('recoverGap'), after a moment in which Redis did not
-- answer. The peer that named it is known, and it is asked instead.
--
-- An id that got a place meanwhile, for another peer that named it, is
-- named by this one too ('also'), as when the pool answers ('unsettled''):
-- it is wanted of both. Left out, the peer was forgotten. When the other
-- said that it no longer had the id, the id was given up as one that no
-- node has, which makes the store read no source again, and the peer
-- that still had it was never asked: the pool lacked it until a block.
unchecked :: (Ord p, Ord h) => p -> Acc p h b -> h -> Acc p h b
unchecked p acc@(s, said) h
  | Map.member h (places s) = if Map.member p s.links then (vouchBy p h (also p h s), said) else acc
  | Map.member p s.links,
    Just ledger <- L.put h (Wanted (Map.singleton p s.now)) s.ledger =
      (vouchBy p h (inherit h (queued p h s {ledger})), said)
  | otherwise = forget Unjudged h acc

-- | A peer named a transaction that the pool lacks: transactions are
-- coming, and the sources are read again after the shortest wait.
--
-- A node names transactions to a peer no faster than it chooses to.
-- Bitcoin Core names about five hundred at once and then seventy every
-- five seconds, to a peer that it whitelists too, and a node that takes
-- more than fourteen a second for a few minutes has thousands that it
-- has not named to anyone yet. Its mempool, when asked for, has them
-- all. So a store that reads it only every ten minutes is minutes behind
-- its node whenever transactions come fast, and one that reads it while
-- they come is half a minute behind at most.
--
-- Whether they come fast, the machine cannot tell: it sees what the node
-- names, at the node's pace. So it reads while they come at all, and
-- waits twice as long each time that a reading comes after none came
-- ('sweep').
told :: Ingest p h b -> Ingest p h b
told s
  | s.config.sweepEvery > 0 = s {links = Map.map soon s.links}
  | otherwise = s
  where
    soon l
      | l.source && l.tells = l {lively = True, every = max s.config.sweepGap s.config.sweepFast}
      | otherwise = l

-- | A request of a peer got no answer, or the answer that the peer does
-- not have it: the id is wanted of the others that named it, or given up.
-- Says whether to give the peer a smaller window.
unanswered :: (Ord p, Ord h) => Reason -> Bool -> p -> Acc p h b -> h -> Acc p h b
unanswered why shrink p acc@(s, said) h = case Map.lookup h (places s) of
  Just (Asked q t ps)
    | q == p ->
        let s1 = narrowed (answered p t h s)
         in if Set.null ps
              then forget why h (edit (retarget h (Wanted Map.empty)) s1, said)
              else (want h ps s1, said)
  _ -> acc
  where
    narrowed st
      | shrink = st {links = Map.adjust (\l -> l {window = max st.config.minWindow (l.window `div` 2)}) p st.links}
      | otherwise = grown p st

-- | A peer answered: its window grows by one, up to the most.
grown :: (Ord p) => p -> Ingest p h b -> Ingest p h b
grown p s = s {links = Map.adjust (\l -> l {window = min s.config.maxWindow (l.window + 1)}) p s.links}

-- | A transaction came. It is held: to offer, or to wait for those that it
-- spends from and that the machine is still getting.
body :: (Ord p, Ord h) => (b -> [h]) -> Maybe p -> h -> b -> Acc p h b -> Acc p h b
body parents from h b (s, said) = case Map.lookup h (places s) of
  -- held already: a node of the operator that sends it vouches for it
  Just (Held {}) -> (sent s, said)
  Just (Asked q _ _) -> hold (credit q (unplace h s))
  Just _ -> hold (unplace h s)
  Nothing -> hold s
  where
    -- vouched for before it came: so is what it now waits for
    again st = if Set.member h st.vouched then vouch h st else st
    -- the transaction has a place: its sender vouches for it, if it is a
    -- node of the operator
    sent st = case from of
      Just p -> vouchBy p h st
      Nothing -> st
    -- the peer that was asked answered, if it is the one that sent this
    credit q st = if from == Just q then grown q st else st
    -- the body is held if the ledger has room: for one more id if this
    -- one is new, and for one more body
    hold st = case holdAs st of
      Just (how, indexed)
        | Just ledger <- L.put h (Held b st.now how) st.ledger -> (sent (inherit h (again indexed {ledger})), said)
      _ -> gone st
    -- what the body waits for, with the indexes that say so
    holdAs st
      | Set.null waits = Just (Ready, st {ready = Set.insert h st.ready})
      | mayWait st = let (t, st') = waiting h st.now waits st in Just (Waiting waits t, st')
      | otherwise = Nothing
      where
        waits = Set.fromList [p | p <- parents b, p /= h, Map.member p (places st)]
    -- no room for the body: the id goes, from wherever it was
    gone st = forget NoRoom h (edit (retarget h (Wanted Map.empty)) st, said)

-- | Whether one more transaction may be held to wait for others: never
-- the last of the room for bodies, which is kept for those that can be
-- offered as they come. With every body waiting for another that had no
-- room, nothing would ever be offered.
mayWait :: Ingest p h b -> Bool
mayWait s = Set.size s.tries + Set.size s.doubts < s.config.heldRoom - 1

-- | A held transaction is ready to offer.
makeReady :: (Ord h) => h -> Ingest p h b -> Ingest p h b
makeReady h s = (edit (rehold h Ready) s) {ready = Set.insert h s.ready}

-- | Note that a held transaction waits for others, and when to offer it
-- again in any case: after a time that grows with how long it has been
-- held. Gives that time; its place is for the caller to set.
waiting :: (Ord h) => h -> Tick -> Set h -> Ingest p h b -> (Tick, Ingest p h b)
waiting h since ps s =
  let t = s.now + max s.config.retry (s.now - since)
   in ( t,
        s
          { tries = Set.insert (t, h) s.tries,
            waiters = foldl' (\w p -> Map.insertWith Set.union p (Set.singleton h) w) s.waiters ps
          }
      )

-- | The pool's verdict on an offer.
offered :: (Ord p, Ord h) => h -> Verdict h -> Acc p h b -> Acc p h b
offered h v acc@(s, said) = case Map.lookup h (places s) of
  Just (Held _ since Offering) -> case v of
    Settled -> settle acc h
    Orphan ps
      | s.now - since > s.config.orphanLife -> forget WaitedTooLong h acc
      | otherwise -> case Set.delete h (Set.fromList ps) of
          waits
            | Set.null waits -> again
            | mayWait s ->
                let (t, s') = waiting h since waits (foldl' (sought h) s waits)
                 in (edit (rehold h (Waiting waits t)) s', said)
            | otherwise -> forget NoRoom h acc
    Again -> again
    Forged -> disown IsForged h acc
    Unverified
      -- a node of the operator named it since it was offered: offered
      -- again, as vouched for
      | Set.member h s.vouched -> again
      | mayDoubt s ->
          let t = since + s.config.orphanLife
           in (oweOwn (edit (rehold h (Doubted t)) s) {doubts = Set.insert (t, h) s.doubts}, said)
      | otherwise -> disown NotVouched h acc
  _ -> acc
  where
    again = ((edit (rehold h Later) s) {later = Set.insert h s.later}, said)

-- | Whether one more transaction may be held for a node of the operator
-- to name it: as 'mayWait', never the last of the room for bodies, with
-- those that wait for others counted too.
mayDoubt :: Ingest p h b -> Bool
mayDoubt = mayWait

-- | The pool lacks a transaction that a held one spends from. If the
-- machine has no place for it, it is wanted of every peer, since now, as
-- if each had named it: a node that has a transaction has what it spends
-- from, or a block has confirmed that.
--
-- The machine waited for it to come by itself once, trying the held
-- transaction again after two seconds, then four, then eight, and giving
-- it up after twenty minutes, to read the sources again. A transaction
-- that the store had lost without knowing it, which happened, then kept
-- all that spent from it out of the pool for as long: 84 transactions
-- behind four, in one test. Asking costs a request, and a node that has
-- it not says so.
--
-- The pool has just said that it lacks the transaction, so it is not
-- asked again whether it has it, as it is for what a peer names
-- ('Check').
--
-- With no peer to ask, or no room, nothing is done here, and the held
-- transaction waits as it did.
seek :: (Ord p, Ord h) => Ingest p h b -> h -> Ingest p h b
seek s p
  | Map.member p (places s) || Set.null peers = s
  | otherwise = case L.put p (Wanted (Map.fromSet (const s.now) peers)) s.ledger of
      Just ledger -> inherit p (foldl' (\st q -> queued q p st) s {ledger} peers)
      Nothing -> s
  where
    peers = Map.keysSet s.links

-- | 'seek' what a held transaction spends from, and vouch for it if the
-- held one is vouched for: a node that took a transaction took what it
-- spends from, or a block has it.
sought :: (Ord p, Ord h) => h -> Ingest p h b -> h -> Ingest p h b
sought child s p =
  let s' = seek s p
   in if Set.member child s'.vouched then vouch p s' else s'

-- | A peer is gone: what was asked of it is wanted of the others, and
-- what only it named is given up.
peerDown :: (Ord p, Ord h) => p -> Acc p h b -> Acc p h b
peerDown p (s, said)
  | Map.notMember p s.links = (s, said)
  | otherwise = foldl' one (s {links = Map.delete p s.links}, said) (Map.toList (places s))
  where
    one acc@(st, o) (h, place) = case place of
      Wanted ms
        | Map.member p ms ->
            let rest = Map.delete p ms
             in if Map.null rest then gone acc h else (edit (retarget h (Wanted rest)) st, o)
      Asked q t ps
        | q == p ->
            if Set.null ps
              then gone (edit (retarget h (Wanted Map.empty)) st, o) h
              else (want h ps st, o)
        | Set.member p ps -> (edit (retarget h (Asked q t (Set.delete p ps))) st, o)
      _ -> acc
    gone acc h = forget PeerGone h acc

-- | What the time brings: requests that waited too long, and held
-- transactions to offer again or to give up.
onTick :: (Ord p, Ord h) => Tick -> Acc p h b -> Acc p h b
onTick t acc0 = undoubted (retried (laterOnes (foldl' overdue acc0 (Map.keys (fst acc0).links))))
  where
    -- held transactions that no node of the operator named in time:
    -- those whose time it is now, each once
    undoubted acc@(s0, _) = foldl' doubt1 acc (takeWhile ((<= t) . fst) (Set.toAscList s0.doubts))
    doubt1 acc@(s, said) (at, h) = case Map.lookup h (places s) of
      Just (Held _ _ (Doubted _)) -> disown NotVouched h acc
      _ -> (s {doubts = Set.delete (at, h) s.doubts}, said)
    -- the requests of a peer that are out for longer than the patience:
    -- those that are so now, each once, so that this ends whatever the
    -- indexes say
    overdue acc@(s, _) p = case Map.lookup p s.links of
      Just l ->
        let late = [h | (at, h) <- Set.toAscList l.asks, t - at > s.config.patience]
         in foldl' (unanswered Unanswered True p) acc late
      Nothing -> acc
    -- offers that could not be judged are ready again
    laterOnes (s, said) =
      let again st h = case Map.lookup h (places st) of
            Just (Held _ _ Later) -> makeReady h st
            _ -> st
       in (foldl' again s {later = Set.empty} s.later, said)
    -- held transactions whose time to be offered again has come: those
    -- whose time it is now, each once
    retried acc@(s0, _) = foldl' retry1 acc (takeWhile ((<= t) . fst) (Set.toAscList s0.tries))
    retry1 acc@(s, said) (at, h) = case Map.lookup h (places s) of
      Just (Held _ since hold@(Waiting ps _))
        | t - since > s.config.orphanLife ->
            -- what it waited for is itself held for a node of the
            -- operator to name it: no reading of a source brings that
            if any (doubted s) (Set.toList ps) then disown NotVouched h acc else forget WaitedTooLong h acc
        | onTheirWay ps s -> (putOff h at since ps s, said)
        | otherwise -> (makeReady h (unhold h hold s), said)
      _ -> (s {tries = Set.delete (at, h) s.tries}, said)

-- | Whether every transaction that a held one waits for has a place: each
-- is wanted, asked for or held, and the held one is made ready when the
-- last of them settles ('wake').
--
-- Such a transaction is not offered when its time comes. The pool lacks
-- what it spends from, and would only say so. A machine that offered it
-- all the same, after two seconds, then four, then eight, spent most of
-- its offers on that when a whole mempool came at once, one offer at a
-- time: given 65,000 transactions in chains of 24, it made 103,862 offers
-- that the pool refused beside the 65,000 that it took, and a store
-- filling an empty pool from Bitcoin Core made 44,000 beside 24,000.
--
-- One that it waits for and that has no place was given up, and nothing
-- will wake the held one: that is what its time is for.
onTheirWay :: (Ord h) => Set h -> Ingest p h b -> Bool
onTheirWay ps s = all (\p -> Map.member p (places s)) (Set.toList ps)

-- | A held transaction whose time came keeps waiting for the same
-- transactions, until a later time: as much later as 'waiting' says of
-- one held since then.
putOff :: (Ord h) => h -> Tick -> Tick -> Set h -> Ingest p h b -> Ingest p h b
putOff h at since ps s =
  let (t, s') = waiting h since ps s {tries = Set.delete (at, h) s.tries}
   in edit (rehold h (Waiting ps t)) s'

-- | The sources that are nodes of the operator owe a reading. A node
-- that has a transaction names it when its mempool is read, and one whose
-- RPC is all that the store has of it names nothing by itself: a
-- transaction that waits for such a node to name it would wait for the
-- clock.
--
-- A node of the operator that is a peer of the network is not read for
-- it: it announces what it takes, and its first reading named what it
-- had before, so it named the transaction already if it has it, and
-- that vouched for it.
oweOwn :: Ingest p h b -> Ingest p h b
oweOwn s = s {links = Map.map (\l -> if l.own && l.source && l.tells then l {owed = True} else l) s.links}

-- | Whether a transaction is held for a node of the operator to name it.
doubted :: (Ord h) => Ingest p h b -> h -> Bool
doubted s h = case Map.lookup h (places s) of
  Just (Held _ _ (Doubted _)) -> True
  _ -> False

-- | What the machine can do as it is: read its sources if something is
-- owed or it is time, request what is wanted within the windows, and
-- offer what is ready. Only a store that has the blocks of its nodes does
-- any of it.
pump :: (Ord p, Ord h) => Ingest p h b -> (Ingest p h b, [Output p h b])
pump s0
  | not s0.synced = (s0, [])
  | otherwise =
      let (s1, sweeps) = sweep s0
          (s2, gets) = foldl' request (s1, []) (Map.keys s1.links)
          (s3, offers) = offer s2
       in (s3, sweeps <> reverse gets <> offers)
  where
    request (s, said) p =
      let (s', got) = requests p s
       in (s', [Get p (reverse got) | not (null got)] <> said)

-- | Request of a peer the ids that are wanted of it, oldest first, as
-- many as its window has room for: those at the front of its queue now,
-- each once. Gives them newest first.
requests :: (Ord p, Ord h) => p -> Ingest p h b -> (Ingest p h b, [h])
requests p s = case Map.lookup p s.links of
  Just l -> foldl' ask (s, []) (take (l.window - l.out) (map snd (Set.toAscList l.queue)))
  Nothing -> (s, [])
  where
    ask (st, got) h = case Map.lookup h (places st) of
      Just (Wanted ms) ->
        let s1 = unwant h ms st
            out l = l {out = l.out + 1, asks = Set.insert (st.now, h) l.asks}
            asked = Asked p st.now (Set.delete p (Map.keysSet ms))
         in ((edit (retarget h asked) s1) {links = Map.adjust out p s1.links}, h : got)
      _ -> (st, got)

-- | Ask the sources for their mempools. Each one is asked:
--
-- 1. when it connects, once: its node announces nothing that it took
--    before (A1), and all that it takes after;
-- 2. when the chain moved far or took a block back ('Moved',
--    'Reverted'), once, as soon as the store has the blocks: a node puts
--    back in its mempool the transactions of a block that it took back,
--    and announces none of them;
-- 3. when something was given up since it was last asked, which any of
--    their nodes may have: not sooner than the gap after its last
--    reading ('sweepGap') for the RPC of a node, and than 'recoverGap',
--    ten minutes, for a peer of the network; after the gap for every
--    source when the pool lost what it had ('urgent');
-- 4. by the clock, the RPC of a node only ('told').
--
-- What was given up is owed by every source, and a source owes it until
-- it is asked: reading one does not clear another.
--
-- A peer of the network is read by no clock. A node announces to a peer
-- that asked for transactions every one that it takes from then on, past
-- the fee filter of the peer: Bitcoin Core 32.1 and Bitcoin Cash Node
-- 29.2.0 alike (@doc\/protocol@ of haskoin-core, the trickle and
-- "Announcing transactions"). A reading then names nothing that it did
-- not announce, but what a block taken back put in its mempool again (2)
-- and what the store let go itself (3). Read every minute, eight peers
-- of a network where nothing happened were asked 472 times an hour.
--
-- The RPC of a node, a feed, announces nothing by itself; the store that
-- follows the node hears it over ZeroMQ ("Haskoin.Store.Node.Link"). It is
-- read by the clock too, which costs a call on the machine of the store,
-- until the mirror of the node's mempool replaces this path. When
-- depends on whether transactions come ('told'): after the shortest wait
-- if a peer named one that the pool lacked since the last reading, and
-- after twice the last wait if none did, up to the longest. It is not
-- asked while a reading asked of it has no answer: one that never
-- answers is asked once.
sweep :: (Ord p) => Ingest p h b -> (Ingest p h b, [Output p h b])
sweep s0
  | null due = (s, [])
  | otherwise =
      ( s {links = foldl' (\ls p -> Map.adjust asked p ls) s.links due},
        map Sweep due
      )
  where
    asked l =
      l
        { swept = Just s.now,
          owed = False,
          lively = False,
          every = after l,
          since = first l,
          urgent = False,
          unanswered = if l.tells then l.unanswered + 1 else l.unanswered
        }
    -- the first reading since something may have been missed
    first l = case l.since of
      Nothing -> Just s.now
      at -> at
    -- the wait until the next reading that nothing else asks for
    after l
      | l.lively = max s.config.sweepGap s.config.sweepFast
      | otherwise =
          let was = max (max s.config.sweepGap s.config.sweepFast) l.every
           in min (max was s.config.sweepEvery) (was + was)
    -- with a source to read, what was given up becomes what each owes
    s
      | s0.dirty && any (.source) (Map.elems s0.links) =
          s0 {dirty = False, links = Map.map (\l -> if l.source then missed l else l) s0.links}
      | otherwise = s0
    due = [p | (p, l) <- Map.toList s.links, l.source, wants l]
    wants l
      -- the RPC of a node answers in the order asked: it is not asked
      -- again before it answered
      | l.tells && l.unanswered > 0 = False
      | otherwise = case l.swept of
          -- a node does not announce what it took before the peer
          -- connected, nor what a block taken back put back
          Nothing -> True
          Just at ->
            (l.owed && s.now - at >= floorOf l)
              || (l.tells && s.config.sweepEvery > 0 && s.now - at >= l.every)
    -- the least time between two readings for what was given up
    floorOf l
      | l.tells || l.urgent = s.config.sweepGap
      | otherwise = max s.config.sweepGap s.config.recoverGap

-- | Offer what is ready.
offer :: (Ord h) => Ingest p h b -> (Ingest p h b, [Output p h b])
offer s = (foldl' mark s {ready = Set.empty} offers, [Offer h b | (h, b) <- offers])
  where
    offers = [(h, b) | h <- Set.toList s.ready, Just (Held b _ Ready) <- [Map.lookup h (places s)]]
    mark st (h, _) = edit (rehold h Offering) st

-- | What is wrong with a machine, if anything: the invariant that every
-- step keeps (@Haskoin.Store.IngestSpec@). Each line is something that
-- another part of the machine relies on.
wellFormed :: (Ord p, Ord h) => Ingest p h b -> [String]
wellFormed s =
  concat
    [ ["more ids than there is room for" | length placed > s.config.room],
      ["more bodies than there is room for" | heldOf s.ledger > s.config.heldRoom],
      ["the count of bodies is wrong" | heldOf s.ledger /= length [() | Held {} <- map snd placed]],
      ["the count of requests out to a peer is wrong" | l <- Map.elems s.links, l.out /= Set.size l.asks],
      [ "a window out of its bounds"
      | l <- Map.elems s.links,
        l.window < s.config.minWindow || l.window > s.config.maxWindow
      ],
      ["more requests out than the most a window allows" | l <- Map.elems s.links, l.out > s.config.maxWindow],
      [ "a wait between two readings of a source longer than the longest"
      | s.config.sweepEvery > 0,
        l <- Map.elems s.links,
        l.every > max (max s.config.sweepGap s.config.sweepFast) s.config.sweepEvery
      ],
      [ "a peer that does not say when it answered owes answers"
      | l <- Map.elems s.links,
        not l.tells,
        l.unanswered /= 0
      ],
      [ "more readings asked before a miss than readings unanswered"
      | l <- Map.elems s.links,
        l.stale < 0 || l.stale > l.unanswered
      ],
      [ "a reading was answered and none was asked since a miss"
      | l <- Map.elems s.links,
        l.answered,
        l.since == Nothing
      ],
      ["a peer that is gone is still named" | ps <- namers, not (ps `Set.isSubsetOf` Map.keysSet s.links)],
      ["an id that nobody named is waiting to be asked for" | Wanted ms <- map snd placed, Map.null ms],
      [ "every body held waits for another, or to be vouched for"
      | s.config.heldRoom > 0,
        Set.size s.tries + Set.size s.doubts >= s.config.heldRoom
      ],
      [ "the ids to ask a peer for are not those wanted of it"
      | (p, l) <- Map.toList s.links,
        l.queue /= Set.fromList [(t, h) | (h, Wanted ms) <- placed, Just t <- [Map.lookup p ms]]
      ],
      [ "the requests out to a peer are not those asked of it"
      | (p, l) <- Map.toList s.links,
        l.asks /= Set.fromList [(t, h) | (h, Asked q t _) <- placed, q == p]
      ],
      [ "the transactions to offer are not those ready"
      | s.ready /= Set.fromList [h | (h, Held _ _ Ready) <- placed]
      ],
      [ "the transactions to offer later are not those"
      | s.later /= Set.fromList [h | (h, Held _ _ Later) <- placed]
      ],
      [ "the times to offer again are not those of what waits"
      | s.tries /= Set.fromList [(t, h) | (h, Held _ _ (Waiting _ t)) <- placed]
      ],
      [ "the times to give up what is doubted are not those of what is doubted"
      | s.doubts /= Set.fromList [(t, h) | (h, Held _ _ (Doubted t)) <- placed]
      ],
      ["an id without a place is vouched for" | not (s.vouched `Set.isSubsetOf` placedIds)],
      ["a transaction that is vouched for is doubted" | (h, Held _ _ (Doubted _)) <- placed, Set.member h s.vouched],
      [ "a transaction that is vouched for waits for one that has a place and is not"
      | (h, Held _ _ (Waiting ps _)) <- placed,
        Set.member h s.vouched,
        p <- Set.toList ps,
        Set.member p placedIds,
        Set.notMember p s.vouched
      ],
      ["a transaction waits for nothing" | Held _ _ (Waiting ps _) <- map snd placed, Set.null ps],
      [ "the index of what waits for a transaction is wrong"
      | s.waiters
          /= Map.fromListWith
            Set.union
            [(p, Set.singleton h) | (h, Held _ _ (Waiting ps _)) <- placed, p <- Set.toList ps]
      ]
    ]
  where
    -- the places, read once
    placed = Map.toList (places s)
    placedIds = Set.fromList (map fst placed)
    namers =
      concat
        [ case place of
            Wanted ms -> [Map.keysSet ms]
            Asked p _ ps -> [Set.insert p ps]
            Held {} -> []
        | place <- map snd placed
        ]

-- | The same machine with its clock at 0 and every time counted from
-- there, none further back than a bound. Two machines that differ only in
-- when they are, and in how long ago things happened that happened longer
-- ago than matters, become equal: what lets a spec go through every state
-- of a machine whose clock never stops.
rebase :: (Ord h) => Tick -> Ingest p h b -> Ingest p h b
rebase bound s =
  s
    { now = 0,
      ledger = retime rel s.ledger,
      links = Map.map link s.links,
      tries = Set.map (\(t, h) -> (rel t, h)) s.tries,
      doubts = Set.map (\(t, h) -> (rel t, h)) s.doubts
    }
  where
    rel t = max (negate bound) (t - s.now)
    link l = l {queue = times l.queue, asks = times l.asks, swept = rel <$> l.swept, since = first <$> l.since}
    -- 'since' is only asked whether it is as long ago as a source is
    -- given to answer, and not at all by a machine that caught up, which forgets it
    -- before it asks again ('missed'): longer ago is all the same
    first t
      | s.caughtUp = long
      | otherwise = max long (t - s.now)
    long = negate s.config.sweepWait
    times = Set.map (\(t, h) -> (rel t, h))
