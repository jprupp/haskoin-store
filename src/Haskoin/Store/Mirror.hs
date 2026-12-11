-- |
-- Module      : Haskoin.Store.Mirror
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- How the mempool of a store follows the mempool of its node: one pure
-- machine, 'step', that hears what the node publishes, asks the node what
-- it cannot hear, and says how the store's pool must change.
-- @docs\/mempool-mirror.md@ says what it guarantees on each chain, what it
-- assumes of each node, and how each claim is known;
-- @Haskoin.Store.MirrorSpec@ and @Haskoin.Store.Mirror.Model@ check it.
--
-- = The problem
--
-- The node judges every transaction; the store judges none. So the store's
-- pool should hold what the node's mempool holds, no more and no less.
-- The node says what changes over ZeroMQ, and answers questions over its
-- RPC. Neither is enough alone: ZeroMQ says nothing of what came before a
-- subscription and drops messages that a slow reader leaves, and the RPC
-- says nothing unless asked. Asking on a clock is ruled out: the store
-- reads the node only when something happened.
--
-- = What each node says
--
-- * __Bitcoin Core__ publishes the topic @sequence@: @A@ when a
--   transaction enters the mempool and @R@ when it leaves for any reason
--   but a block, each with the mempool's sequence number, and @C@ and @D@
--   for blocks, without one (@CTxMemPool::removeUnchecked@, v32.1). A
--   transaction that a block confirms leaves silently, though it takes a
--   sequence number. @getrawmempool false true@ gives the ids with the
--   sequence number of the next change, under one lock: a change numbered
--   below it is in the list, one numbered at it or above is not. The
--   boundary is easy to get wrong by one: a change takes its number with
--   @GetAndIncrementSequence@, which returns @m_sequence_number++@
--   (@txmempool.h@), and the reading returns @mempool_sequence@ from
--   @pool.GetSequence()@, which is @m_sequence_number@, in the same lock
--   as the ids (@MempoolToJSON@ in @rpc\/mempool.cpp@). So a change
--   numbered as the reading came after it, and is kept. The mirror is
--   exact: it keeps what it hears during a reading, and lays the changes
--   numbered at or above the reading's number on top of it.
--
-- * __Bitcoin Cash Node__ publishes @hashtx@ when a transaction enters the
--   mempool and again for every transaction of a block connected or
--   disconnected, with no way to tell which (@CZMQNotificationInterface@,
--   v29.2.0). Nothing says that a transaction left: an eviction or an
--   expiry is silent. So the mirror fetches what it hears, which shows
--   whether the node still has it, and reads the whole mempool again each
--   time that the store takes a block. Between two blocks the store's pool
--   may hold transactions that the node let go silently, and no other
--   difference: 'reading' and the document say exactly how far. In
--   practice that never happens: the node replaces nothing (no
--   replace-by-fee), and lets a transaction go between blocks only when it
--   expires after 336 hours or when the mempool passes ten times the block
--   size (@CTxMemPool::LimitSize@).
--
-- = The shape of it
--
-- * __Events in, requests and changes out.__ The inputs are what happened
--   ('Input'): a subscription made or lost, a message with whether others
--   were lost before it, a block of the store, a loss of the store's pool,
--   and the answers to the machine's own requests. The outputs
--   ('Output') are requests to the node ('Request': read the mempool,
--   fetch transactions) and changes to the store's pool
--   ('Add', 'Remove' with a 'Reason'). There is no clock among the inputs,
--   so the machine cannot ask on one: every request is the answer to an
--   input.
--
-- * __A reading when the mirror cannot know__ (the type t'Owed'). After a
--   subscription, a lost message, a block taken back by the store, or a
--   loss of the pool, the mirror reads the node's mempool, takes out of
--   the store what the node lacks, and wants what the store lacks. So it
--   does after the first message of a subscription, unless a reading that comes after it is owed already,
--   since no counter shows what was lost before that message
--   (@firstHeard@). The node is the only memory of the mempool: what it
--   lost in a crash, the store's pool loses too, at the next reading.
--
-- * __A sweep at each block of Bitcoin Cash Node__ (@sweep@ of t'Owed').
--   That node says nothing of what leaves its mempool, so each block that
--   the store takes owes a sweep: a reading whose answer only takes out
--   of the store what the node let go silently. A sweep makes nothing
--   dirty and holds back no fetch, so the pool is in step with the node
--   once the move of the tip is done, and the sweep comes after. A whole
--   reading at each block, as before, held back for its length (0.3 to
--   0.6 s at 90,000 transactions, and a second one when the first was
--   made while the node was a block ahead) everything that the node took
--   meanwhile, and held Redis for 0.3 to 0.5 s while it read the pool's
--   ids. A sweep that finds what the machine never heard of cannot say
--   what else is missing, and owes a whole reading.
--
-- * __One request of a kind at a time.__ One reading, one fetch. What
--   comes meanwhile waits in the machine, and goes in
--   the next request of its kind, so that a busy node gets larger requests
--   and never more of them: batching without a timer.
--
-- * __Ids only, each list ended by an event.__ The machine sees the
--   store's pool as a list of ids, and holds no copy of it: a reading
--   lists both sides. What it holds are ids, in plain sets and lists,
--   and each is emptied by an event of the mirror's own: the ids to fetch
--   by the fetch, the fetch out by its answer, the ids that the pool
--   refused by the next reading or the next transaction that the pool
--   takes, the ids that a block of the store's view holds by the next
--   move of the tip, what is heard during a reading by its answer, and
--   what the last reading named by being taken in or by the next reading.
--   None grows past the node's mempool and what it takes meanwhile, which
--   the node bounds (@maxmempool@); only a fetch has a bound of its own
--   ('defaultBatch'), so that one answer of the node stays small.
--
-- * __The store may be behind the node.__ The node's mempool and the
--   store's pool are only comparable at the same tip, and the store takes
--   a block a moment after the node. Two things follow, each handled
--   where it happens, with no wait for a block:
--
--     * a reading may not list what the node confirmed in a block that
--       the store has not taken. So a transaction that a reading lacks is
--       dropped only if the node's best block, read just before and just
--       after the list, was both times the tip of the store's pool
--       (@onTip@ of t'Listing'). Otherwise the reading takes nothing out,
--       and is made again at the next move of the tip: taken out, a
--       transaction that the next block confirms would be told to the
--       clients of the events as one that left the mempool, and answered
--       as unknown meanwhile. The cost is a reading more at that move;
--
--     * what leaves takes with it what spends from it, which the node may
--       still have. The withdrawal says what left with it, and the runner
--       tells the machine ('Dragged'): those are wanted again, and the
--       fetch says which the node still has;
--
--     * the pool does not take what spends from a transaction that
--       neither it nor the store's view has, for the store cannot say
--       what such a transaction does at addresses. The refused ids are
--       kept, and wanted again when the pool takes another
--       transaction or the store's tip moves, the two events that can
--       make room for them. While one stays refused the mirror is dirty,
--       and the next move owes a reading, once however many refusals,
--       unless a reading made on the tip comes first, which is that
--       reading: what the machine could not apply it reads again then.
--       Tried again alone, an offer that spends from what the pool lost,
--       as when its keys were deleted from Redis, would be refused at
--       every block for ever; the reading lists what the pool lacks, and
--       takes it. A refused id that the pool takes when it is tried
--       again owes nothing: a parent that came after its child in one
--       fetch, as after a lost message, is taken, the child is tried
--       again at once and taken too, and the mirror is in step without
--       waiting for a block.
--
-- * __The keeper writes one thing at a time.__ A move of the fleet's tip
--   and the mirror's puts and removals are writes of the keeper, made one
--   after the other ('Haskoin.Store.Fleet.Member.memberWriting'): a put
--   or a removal waits for a move under way, and nothing refuses it. A
--   reading whose other side, what the store keeps, cannot be read
--   because the tip moved meanwhile comes back as 'Unread', and is made
--   again at the next move: only a failure of the node starts the
--   subscription over. A move back takes out of the pool what spent
--   from the blocks that it left, and owes a reading of its own
--   ('StoreMoved'): the reading puts into the pool what the node took
--   back at the reorganisation.
--
-- * __In sync once the reading is taken in__ ('isSynced'). The mirror is
--   in sync once every id that the last reading named, what the node
--   listed and the store lacked, is taken in: fetched, and offered to the
--   pool or found gone from the node. Not at an instant when nothing is on
--   its way: a node that never stops taking transactions has a fetch out
--   at almost every instant, and a store that waited for such an instant
--   could wait for ever. What the node takes after the reading is fetched
--   as it comes, and leaves the mirror in sync; anything that makes it
--   dirty ('isDirty') ends it until the next reading is taken in. A fetch
--   waits while a reading is out or owed at once, and the ids that the
--   reading names are wanted in its order, ahead of what came during it:
--   the node lists each transaction after those that it spends from, so
--   the pool is offered parents first, and refuses none for a parent that
--   is on its way.
--
-- * __A failed request ends the subscription__ ('Resubscribe'). What the
--   node did while its RPC failed is unknown, and so is whether it will
--   answer again; the runner makes the subscription again when it does,
--   and the next 'Linked' reads the mempool again. That is an event, and no
--   request is tried again on a clock.
--
-- The ids and the bodies of transactions can be of any type, so that the
-- specs run the machine on small numbers.
module Haskoin.Store.Mirror
  ( -- * Configuration
    Chain (..),
    Config,
    config,
    defaultConfig,
    defaultBatch,
    chainOf,

    -- * The machine
    Mirror,
    start,
    step,

    -- * Inputs
    Input (..),
    Continuity (..),
    Heard (..),
    Move (..),
    Listing (..),
    Verdict (..),

    -- * Outputs
    Output (..),
    Request (..),
    Reason (..),
    Req (..),

    -- * Reading it
    Owed (..),
    owed,
    owesAtMove,
    isLinked,
    reading,
    sweeping,
    fetching,
    wanted,
    isDirty,
    isSynced,
    isQuiet,
    isIdle,
    held,

    -- * For the model checker
    outstanding,
    renumber,
  )
where

-- Every function here handles every case: GHC checks it with
-- -Wincomplete-patterns of -Wall, and the package has no warning. No
-- function calls itself: everything goes through finite lists, sets and
-- maps with folds, so each step ends.

import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (toList)
import Data.List (partition)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Sequence (Seq)
import Data.Sequence qualified as Seq
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word64)

-------------------------------------------------------------------------------
-- Configuration
-------------------------------------------------------------------------------

-- | The node that a store follows. What it publishes differs, and with it
-- what the mirror can know without asking.
data Chain
  = -- | Bitcoin Core: the topic @sequence@, with removals and the
    -- mempool's sequence numbers
    BitcoinCore
  | -- | Bitcoin Cash Node: @hashtx@ only, with no removal and no sequence
    -- number
    BitcoinCashNode
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The chain of the node and the size of a fetch. Abstract, so that the
-- size is always sound: made by 'config' or 'defaultConfig'.
data Config = Config
  { chain :: !Chain,
    -- | the most ids in one fetch
    batch :: !Int
  }
  deriving (Eq, Ord, Show)

-- | A configuration, if a fetch asks for one id at least.
config :: Chain -> Int -> Either String Config
config c b
  | b < 1 = Left ("a fetch of the mirror must ask for one id at least, not " <> show b)
  | otherwise = Right Config {chain = c, batch = b}

-- | The configuration of a store: fetches of a thousand ids
-- ('defaultBatch').
defaultConfig :: Chain -> Config
defaultConfig c = Config {chain = c, batch = defaultBatch}

-- | The most ids in one fetch of a store ('defaultConfig'). This is the
-- one bound of the machine, and it is not for its memory: a fetch is one
-- request to the node, and its answer, the transactions themselves, is
-- read whole before any of it is put. A thousand keeps that answer small,
-- and holds the node's threads of the RPC for tens of milliseconds at a
-- time (@docs\/mempool-mirror.md@, "The fetch").
defaultBatch :: Int
defaultBatch = 1000

-- | The node of a configuration.
chainOf :: Config -> Chain
chainOf c = c.chain

-------------------------------------------------------------------------------
-- Inputs and outputs
-------------------------------------------------------------------------------

-- | The number of a request, by which its answer names it. An answer to a
-- request that the machine no longer waits for is not used.
newtype Req = Req Word64
  deriving (Eq, Ord, Show)

-- | Whether messages of the node's topic were lost before a message, as
-- far as the counters of ZeroMQ show.
data Continuity
  = -- | the counter of the message is the one after the last of the
    -- subscription: nothing was lost between them
    Unbroken
  | -- | the counter is another: messages were lost before this one. Also
    -- said for a message that cannot be read, which counts as lost
    Broken
  | -- | the first message of the topic since the subscription was made.
    -- Its counter can be any number, and shows nothing of what was lost
    -- before it: what the node published while the subscription was
    -- being made, or what it dropped then. From this message on the
    -- counters show every loss, so a reading made after it sees whatever
    -- was lost before it: the machine makes sure that one is
    -- (@firstHeard@).
    First
  deriving (Eq, Ord, Show)

-- | What a message of the node says that matters to the mirror.
data Heard i
  = -- | Bitcoin Core, @A@: the transaction entered the mempool, at this
    -- sequence number
    Added !i !Word64
  | -- | Bitcoin Core, @R@: it left the mempool, for any reason but a block,
    -- at this sequence number
    Removed !i !Word64
  | -- | Bitcoin Cash Node, @hashtx@: the transaction entered the mempool,
    -- or is in a block connected or disconnected
    Announced !i
  | -- | anything else of the topic, such as a block (@C@ and @D@ of
    -- Bitcoin Core): counted, and nothing more
    Other
  deriving (Eq, Ord, Show)

-- | Which way the store's tip moved.
data Move
  = -- | it took a block
    Forward
  | -- | it took a block back
    Back
  deriving (Eq, Ord, Show)

-- | The answer to 'ReadPool': the node's mempool, then what the store
-- keeps, read in that order.
data Listing i = Listing
  { -- | the ids of the node's mempool, in the node's order, which puts a
    -- transaction after those that it spends from
    node :: ![i],
    -- | Bitcoin Core: the sequence number of the next change of the
    -- mempool, read under the same lock as the ids. 'Nothing' for Bitcoin
    -- Cash Node, which has none: every change heard during the reading is
    -- then taken to come after it.
    sequence :: !(Maybe Word64),
    -- | the ids of the store's pool, in any order. Nothing else of the
    -- pool: what leaves takes what spends from it along, and the
    -- withdrawal says what that was ('Dragged')
    kept :: ![i],
    -- | whether the node's chain was the store's while it listed its
    -- mempool: its best block, read just before the ids and just after
    -- them, was both times the tip of the store's pool that the machine
    -- was last told of ('StoreMoved'). Otherwise a transaction that the
    -- list lacks may be one that the node confirmed in a block that the
    -- store has not taken, and the reading takes nothing out (@listed@).
    onTip :: !Bool
  }
  deriving (Eq, Ord, Show)

-- | What the store's pool did with an 'Add'.
data Verdict
  = -- | it is in the pool, now or already
    Taken
  | -- | a block of the store's view at the fleet tip has it: nothing
    -- enters the pool, and nothing is owed. The store took the block after
    -- the node answered for the transaction, or still holds a block that
    -- the node took back; then its own take-back of that block, a move of
    -- the tip, owes the reading that offers the transaction again
    InBlock
  | -- | the pool did not take it: it spends what neither the pool nor
    -- the store's view at the tip has, or the store no longer keeps.
    -- Tried again at the next move of the tip, which also owes a reading
    -- ('atMove')
    NotTaken
  deriving (Eq, Ord, Show)

-- | What happened.
data Input i t
  = -- | the subscription to the node's messages is made: what was
    -- published before is not known, and the node may have restarted
    Linked
  | -- | the subscription ended
    Unlinked
  | -- | a message of the node's topic
    Heard !Continuity !(Heard i)
  | -- | the store's tip moved, said once the move is complete: the pool
    -- is then as the move left it.
    --
    -- A move back owes a reading, on both chains, and this is why. The
    -- move takes out of the pool what spent from the blocks that it left
    -- ('Haskoin.Store.Fleet.Member.changeOfWay'), or empties the pool
    -- when the way between the two tips is not known or is too long
    -- ('Haskoin.Store.Fleet.Pool.Decide.emptied'). The node takes the
    -- transactions of the blocks that it leaves back into its mempool,
    -- but not all of them: Bitcoin Core keeps out a spend of a coinbase
    -- that is no longer mature, and both keep out one whose input the new
    -- branch spends. The node says what it took back before the store's
    -- move, if at all, when those transactions are still confirmed for
    -- the store. Only a reading taken after the move sees what the node
    -- has, and puts into the pool what it lacks. On Bitcoin Cash Node a
    -- move back owes that reading in place of the sweep of a block taken.
    StoreMoved !Move
  | -- | the store's pool was emptied, as when it starts again: it is
    -- mirrored again from the node
    PoolLost
  | -- | the answer to 'ReadPool'
    Listed !Req !(Listing i)
  | -- | the answer to 'Fetch': each id asked for, with the transaction if
    -- the node's mempool still had it
    Fetched !Req ![(i, Maybe t)]
  | -- | a request got no answer: the node's RPC failed. The machine then
    -- takes the subscription for lost too ('Resubscribe').
    Failed !Req
  | -- | the node answered a 'ReadPool', and the store could not list
    -- what it keeps to set against it, because its tip moved while it
    -- read its pool. Nothing is wrong with the node or the
    -- subscription: the reading is made again at the next move of the
    -- store's tip ('atMove'), which the moving tip brings.
    Unread !Req
  | -- | what the store's pool did with an 'Add'
    Offered !i !Verdict
  | -- | what left the store's pool with the 'Remove's that the machine
    -- just said, beyond the ids that they named: what spends from those,
    -- at any depth, as the withdrawal answered. The node may still have
    -- some of it, so all of it is wanted again, and the fetch says which.
    -- A node lets a transaction go with all that spends from it, so the
    -- node lacks these too, unless the machine took out a transaction for
    -- what a stale view of the node said; the model of the mirror has no
    -- world in which the node still has one, and the fetch costs one
    -- request when it has not
    Dragged ![i]
  deriving (Eq, Ord, Show)

-- | A request to the node, which the runner answers with the input of the
-- same number.
data Request i
  = -- | read the ids of the node's mempool (@getrawmempool false true@ on
    -- Bitcoin Core, @getrawmempool@ on Bitcoin Cash Node), then what the
    -- store keeps; answered by 'Listed'
    ReadPool !Req
  | -- | fetch these transactions from the node's mempool; answered by
    -- 'Fetched'
    Fetch !Req ![i]
  deriving (Eq, Ord, Show)

-- | Why a transaction leaves the store's pool.
data Reason
  = -- | the node said that it left its mempool (Bitcoin Core, @R@)
    LeftNode
  | -- | a reading of the node's mempool did not list it
    NotInNode
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | What the machine says to do, in order.
data Output i t
  = -- | ask the node
    Ask !(Request i)
  | -- | offer the transaction to the store's pool, and say what became of
    -- it with 'Offered'
    Add !i !t
  | -- | take the transaction, and what spends from it, out of the store's
    -- pool, and say what left beyond the ids removed with 'Dragged', once
    -- for the removals that follow one another
    Remove !i !Reason
  | -- | end the subscription, and make it again once the node answers its
    -- RPC: a request failed, and what the node does meanwhile is unknown.
    -- The machine is as after 'Unlinked' already, and the next 'Linked'
    -- reads the mempool again.
    Resubscribe
  deriving (Eq, Ord, Show)

-------------------------------------------------------------------------------
-- The state
-------------------------------------------------------------------------------

-- | What the machine owes: the readings of the node's mempool that it will
-- make, and when. A reading takes out of the store what the node lacks,
-- and wants what the store lacks.
data Owed = Owed
  { -- | a reading at once, as soon as no other is out
    now :: !Bool,
    -- | a reading at the next move of the store's tip: a reading
    -- was made while the node's chain was not the store's (@onTip@ of
    -- t'Listing'), or the store could not read its own side of a reading
    -- while its tip moved ('Unread'). What the machine could not apply,
    -- it reads again at the next move, once however many. An id that the
    -- pool refused and that is still refused at the move owes that
    -- reading too ('owesAtMove')
    atMove :: !Bool,
    -- | a sweep as soon as no reading is out: a forward move of the
    -- store's tip on Bitcoin Cash Node, which says nothing of what leaves
    -- its mempool. A sweep is a reading that only takes out what the
    -- store keeps and the node lacks; it holds back no fetch and does not
    -- make the mirror dirty (@sweepListed@)
    sweep :: !Bool
  }
  deriving (Eq, Ord, Show)

-- | The last change heard of a transaction during a reading, with its
-- sequence number.
data Seen = SawAdded !Word64 | SawRemoved !Word64
  deriving (Eq, Ord, Show)

-- | The first message of the subscription, heard while a reading was out:
-- with its sequence number on Bitcoin Core, if it has one. The answer
-- says whether the reading was made after it (@listed@).
data FirstHeard
  = FirstNumbered !Word64
  | -- | a block of Bitcoin Core, or any message of Bitcoin Cash Node: it
    -- cannot be placed among the changes that a reading lists
    FirstUnnumbered
  deriving (Eq, Ord, Show)

-- | A reading out.
data Reading i = Reading
  { request :: !Req,
    -- | a whole reading, or a sweep (@sweep@ of t'Owed')
    full :: !Bool,
    -- | the first message of the subscription, if it came while this
    -- reading was out
    first :: !(Maybe FirstHeard),
    -- | the changes heard since it was asked, the newest first: the
    -- answer lays the last change of each transaction over the listing
    heard :: ![(i, Seen)]
  }
  deriving (Eq, Ord, Show)

-- | A fetch out, with the ids of it that are still wanted.
data Fetching i = Fetching
  { fetchReq :: !Req,
    ids :: !(Ids i)
  }
  deriving (Eq, Ord, Show)

-- | Ids in the order in which they came, each once: a list for the
-- order, and a set to find an id at once.
data Ids i = Ids !(Seq i) !(Set i)
  deriving (Eq, Ord, Show)

noIds :: Ids i
noIds = Ids Seq.empty Set.empty

-- | Add an id at the end, unless it is there already.
addId :: (Ord i) => i -> Ids i -> Ids i
addId i is@(Ids order set)
  | Set.member i set = is
  | otherwise = Ids (order Seq.|> i) (Set.insert i set)

-- | Ids in their order, each once.
idsOf :: (Ord i) => [i] -> Ids i
idsOf = foldl' (flip addId) noIds

dropId :: (Ord i) => i -> Ids i -> Ids i
dropId i is@(Ids order set)
  | Set.member i set = Ids (Seq.filter (/= i) order) (Set.delete i set)
  | otherwise = is

-- | Keep the ids that a test picks.
keepIds :: (i -> Bool) -> Ids i -> Ids i
keepIds keep (Ids order set) = Ids (Seq.filter keep order) (Set.filter keep set)

hasId :: (Ord i) => i -> Ids i -> Bool
hasId i (Ids _ set) = Set.member i set

idList :: Ids i -> [i]
idList (Ids order _) = toList order

idCount :: Ids i -> Int
idCount (Ids _ set) = Set.size set

-- | The first so many, and the rest.
takeIds :: (Ord i) => Int -> Ids i -> ([i], Ids i)
takeIds n (Ids order set) =
  let (front, back) = Seq.splitAt n order
   in (toList front, Ids back (foldl' (flip Set.delete) set front))

-- | The machine. Abstract: made by 'start' and changed by 'step'.
data Mirror i = Mirror
  { settings :: !Config,
    -- | whether the subscription is made
    linked :: !Bool,
    -- | the reading out
    out :: !(Maybe (Reading i)),
    -- | the ids to fetch, in the order in which they came
    want :: !(Ids i),
    -- | the ids that the pool refused since the last reading, in order:
    -- wanted again when the pool takes another transaction or the store's
    -- tip moves, either of which can make room for them
    refused :: !(Ids i),
    -- | the ids whose offer a block of the store's view held ('InBlock')
    -- since the store's tip last moved: a reading does not fetch them
    -- again until it moves, since the answer would be the same. Only a
    -- move changes the view
    inBlock :: !(Set i),
    asked :: !(Maybe (Fetching i)),
    -- | the ids that the last reading named and that are not taken in
    -- yet: wanted, asked for, or offered and not answered ('isSynced')
    named :: !(Set i),
    -- | whether the machine has been in sync since it last was dirty: set
    -- once nothing is left in 'named'
    latched :: !Bool,
    owed :: !Owed,
    -- | Bitcoin Core: the sequence number of the last reading. A change
    -- numbered below it is in that reading already.
    listedAt :: !(Maybe Word64),
    -- | the number of the next request
    next :: !Word64
  }
  deriving (Eq, Ord, Show)

-- | A machine that knows nothing: not subscribed, and owing a reading of
-- the node's mempool once it is. A store starts with it, after a restart
-- too: the machine holds nothing that must outlive the process.
start :: Config -> Mirror i
start c =
  Mirror
    { settings = c,
      linked = False,
      out = Nothing,
      want = noIds,
      refused = noIds,
      inBlock = Set.empty,
      asked = Nothing,
      named = Set.empty,
      latched = False,
      owed = afresh,
      listedAt = Nothing,
      next = 0
    }

-- | A reading at once, and nothing else: what a new subscription owes.
afresh :: Owed
afresh = Owed {now = True, atMove = False, sweep = False}

-- | Owe a reading at once.
need :: Owed -> Owed
need o = o {now = True}

-- | Owe a reading at the next move.
needAtMove :: Owed -> Owed
needAtMove o = o {atMove = True}

-- | At a move of the store's tip: a reading is owed now, and what was owed
-- for the move is paid by it.
moved :: Owed -> Owed
moved o = o {now = True, atMove = False}

-------------------------------------------------------------------------------
-- The step
-------------------------------------------------------------------------------

-- | Take an input, and say what to do. The outputs are carried out in
-- their order: changes to the pool before the requests that follow them,
-- so that a reading lists what the store keeps after them.
step :: (Ord i) => Input i t -> Mirror i -> (Mirror i, [Output i t])
step input m0 =
  let (m1, said) = react input m0
      (m2, asks) = settle m1
   in (latch m2, said <> asks)

-- | Set or clear the latch of 'isSynced' after a step: dirty clears it;
-- otherwise it is set once all that the last reading named is taken in,
-- and stays set. What comes after the reading is fetched as it comes, and
-- leaves it set.
latch :: Mirror i -> Mirror i
latch m =
  m {latched = not (isDirty m) && (m.latched || Set.null m.named)}

-- | Forget all that was out and all that was wanted: what the node said on
-- a subscription that ended no longer tells what it has.
forget :: Bool -> Mirror i -> Mirror i
forget up m =
  m
    { linked = up,
      out = Nothing,
      want = noIds,
      refused = noIds,
      inBlock = Set.empty,
      asked = Nothing,
      named = Set.empty,
      latched = False,
      owed = afresh,
      listedAt = Nothing
    }

react :: (Ord i) => Input i t -> Mirror i -> (Mirror i, [Output i t])
react input m = case input of
  Linked -> (forget True m, [])
  Unlinked -> (forget False m, [])
  -- A put that the pool did not take is tried again when it takes
  -- another, and at the next move, which is enough when the store was a
  -- block behind; one still refused at the move owes a reading, for a
  -- pool that lost what the put spends, which no move gives back.
  Offered i verdict -> offered i verdict m
  _
    | not m.linked -> (m, [])
    | otherwise -> case input of
        Heard c h -> hear c h m
        StoreMoved Back -> (retry (viewMoved m) {owed = moved m.owed}, [])
        StoreMoved Forward
          | owesAtMove m -> (retry (viewMoved m) {owed = moved m.owed}, [])
          -- Bitcoin Cash Node says nothing of what leaves its mempool: a
          -- block takes out of it what spent the same outputs as the
          -- block, which the move takes out of the pool too, and what
          -- the node let go silently meanwhile, which a sweep finds
          | m.settings.chain == BitcoinCashNode ->
              (retry (viewMoved m) {owed = m.owed {sweep = True}}, [])
          | otherwise -> (retry (viewMoved m), [])
        PoolLost -> (m {owed = need m.owed}, [])
        Listed r l -> case m.out of
          Just rd | rd.request == r, not rd.full -> sweepListed rd l m
          Just rd | rd.request == r -> listed rd l m
          _ -> (m, [])
        Fetched r got -> case m.asked of
          Just f | f.fetchReq == r -> fetched f got m
          _ -> (m, [])
        Failed r
          | r `elem` outstanding m -> (forget False m, [Resubscribe])
          | otherwise -> (m, [])
        Unread r -> case m.out of
          -- the move that the store made meanwhile owes a sweep of its own
          Just rd | rd.request == r, not rd.full -> (m {out = Nothing}, [])
          Just rd | rd.request == r -> (m {out = Nothing, owed = needAtMove m.owed}, [])
          _ -> (m, [])
        -- the fetch says which of them the node still has; one that a
        -- message of the node took out meanwhile is wanted no more
        Dragged is -> (foldl' (flip wantId) m is, [])

-- | The pool's answer to an offer. An id that the pool took, or that a
-- block of the store's view holds, is taken in: it is out of 'named'. A
-- refused id is not: it stays named, if the last reading named it, until
-- the pool takes it when it is tried again, or the next reading. A
-- refusal keeps the mirror dirty for as long as the id stays refused,
-- and owes a reading at the next move if it still is then
-- ('owesAtMove').
offered :: (Ord i) => i -> Verdict -> Mirror i -> (Mirror i, [Output i t])
offered i verdict m = case verdict of
  Taken -> (retry m {named = Set.delete i m.named}, [])
  -- nothing entered the pool, so nothing refused fits better now; the
  -- id is not fetched again until the store's tip moves
  InBlock -> (m {inBlock = Set.insert i m.inBlock, named = Set.delete i m.named}, [])
  NotTaken -> (m {refused = addId i m.refused}, [])

-- | A message of the node.
hear :: (Ord i) => Continuity -> Heard i -> Mirror i -> (Mirror i, [Output i t])
hear c h m0 =
  let m = case c of
        Unbroken -> m0
        Broken -> m0 {owed = need m0.owed}
        First -> firstHeard h m0
   in case h of
        Added i s -> case m.out of
          Just rd -> (record i (SawAdded s) rd m, [])
          Nothing
            | stale s m -> (m, [])
            | otherwise -> (wantId i m, [])
        Removed i s -> case m.out of
          Just rd -> (record i (SawRemoved s) rd m, [])
          Nothing
            | stale s m -> (m, [])
            | otherwise -> (retry (unwant i m), [Remove i LeftNode])
        Announced i -> (wantId i m, [])
        Other -> (m, [])

-- | The first message of the subscription: make sure that a reading made
-- after it comes, at the least cost.
--
-- * A reading owed and not asked yet (the @now@ of @Owed@) is
--   asked after this message, since the machine heard it first, and the
--   node publishes a message before it answers a request that comes
--   after it: it sees what was lost. Nothing more is needed.
--
-- * A reading out may have been made at the node before or after the
--   message. On Bitcoin Core the answer says which: its sequence number
--   @q@ is that of the next change, so a message numbered @s <= q@ came
--   before it, and every change before the message is in the listing
--   (@listed@). On Bitcoin Cash Node, or for a block of Bitcoin Core, the
--   answer cannot say, and the mirror reads once more after it.
--
-- * With no reading out or owed, the last reading of the subscription
--   came before the message. On Bitcoin Core, if the message is numbered
--   @s <= q@, the number of that reading, no change came between that
--   reading and the message, and nothing can have been lost. Otherwise,
--   and always on Bitcoin Cash Node, the mirror reads once more.
firstHeard :: Heard i -> Mirror i -> Mirror i
firstHeard h m = case m.out of
  Just rd -> m {out = Just rd {first = Just (maybe FirstUnnumbered FirstNumbered number)}}
  Nothing
    | m.owed.now -> m
    | Just s <- number, Just q <- m.listedAt, s <= q -> m
    | otherwise -> m {owed = need m.owed}
  where
    number = case h of
      Added _ s -> Just s
      Removed _ s -> Just s
      Announced _ -> Nothing
      Other -> Nothing

-- | Whether a change numbered so is in the last reading already.
stale :: Word64 -> Mirror i -> Bool
stale s m = case m.listedAt of
  Just at -> s < at
  Nothing -> False

-- | Keep a change heard during a reading.
record :: i -> Seen -> Reading i -> Mirror i -> Mirror i
record i seen rd m = m {out = Just rd {heard = (i, seen) : rd.heard}}

-- | Want an id fetched, unless it is wanted already. An id that a fetch
-- out asks for is wanted again: that fetch may have reached the node
-- before the transaction came back to its mempool, after a block took it
-- out silently and a block taken back returned it.
wantId :: (Ord i) => i -> Mirror i -> Mirror i
wantId i m = m {want = addId i m.want}

-- | Want an id no longer, and do not use what a fetch out brings of it.
unwant :: (Ord i) => i -> Mirror i -> Mirror i
unwant i m =
  m
    { want = dropId i m.want,
      refused = dropId i m.refused,
      asked = fmap (\f -> f {ids = dropId i f.ids}) m.asked,
      named = Set.delete i m.named
    }

-- | The machine after a move of the store's tip: what a block of the old
-- view held may be offered again.
viewMoved :: Mirror i -> Mirror i
viewMoved m = m {inBlock = Set.empty}

-- | Want again what the pool refused: it took another transaction, which
-- may be what one of them spends from, or the store's tip moved, which
-- may have confirmed it. A transaction that a block taken back returns to
-- the node's mempool enters it after those that spend from it, which the
-- pool refuses until it comes.
retry :: (Ord i) => Mirror i -> Mirror i
retry m
  | idCount m.refused == 0 = m
  | otherwise = m {want = foldl' (flip addId) m.want (idList m.refused), refused = noIds}

-- | The answer to a fetch: what the node still had is offered to the pool,
-- in the order of the request, which put each after what it spends from.
-- What the node no longer had is let be: a removal or a block says why.
fetched :: (Ord i) => Fetching i -> [(i, Maybe t)] -> Mirror i -> (Mirror i, [Output i t])
fetched f got m =
  let bodies = Map.fromList [(i, t) | (i, Just t) <- got]
      -- what the node no longer had is taken in: it is gone from the node
      gone = [i | i <- idList f.ids, Map.notMember i bodies]
   in ( m {asked = Nothing, named = foldl' (flip Set.delete) m.named gone},
        [Add i t | i <- idList f.ids, Just t <- [Map.lookup i bodies]]
      )

-- | The answer to a reading: the node's mempool as it is now, from the
-- listing and what was heard since, set against what the store keeps.
--
-- * What the node has and the pool lacks is wanted.
-- * What the store keeps and the node lacks leaves the store, with
--   'LeftNode' if the node said that it left it, and otherwise with
--   'NotInNode'. What spends from it leaves with it, and is wanted again
--   once the withdrawal says what it was ('Dragged').
-- * A reading made while the node's chain was not the store's (@onTip@
--   of t'Listing' false) takes nothing out for what the node lacks:
--   lacking may mean confirmed in a block that the
--   store has not taken, and taken out, the transaction would be told to
--   the clients of the events as one that left the mempool, and answered
--   as unknown until the block came. Only what the node said that it
--   removed (@R@ of Bitcoin Core, which is never for a block) leaves. The
--   reading is made again at the next move of the store's tip, for the
--   same reason. What the node has and the pool lacks is wanted all the
--   same: a transaction of the node's mempool is never confirmed.
-- * On Bitcoin Core, what was wanted or asked and is gone is dropped. On
--   Bitcoin Cash Node, where a reading cannot be placed among the
--   messages, what is wanted or asked may have been heard after the
--   reading was made, and its fetch, which is answered after the reading,
--   says more than the reading: it stays wanted, and is offered again if
--   the node has it.
-- * What the store lacks is wanted in the order of the listing, ahead of
--   what was wanted and that the listing does not name, and is what the
--   mirror must take in before it is in sync ('isSynced').
listed :: (Ord i) => Reading i -> Listing i -> Mirror i -> (Mirror i, [Output i t])
listed rd l m =
  let inNode = Set.fromList l.node
      after s = case l.sequence of
        Nothing -> True
        Just q -> s >= q
      -- the oldest first, so that the last change of each id wins
      seen = Map.fromList (reverse rd.heard)
      lastHeard i = Map.lookup i seen
      present i = case lastHeard i of
        Just (SawAdded s) | after s -> True
        Just (SawRemoved s) | after s -> False
        _ -> Set.member i inNode
      leftNode i = case lastHeard i of
        Just (SawRemoved _) -> True
        _ -> False
      exact = isJust l.sequence
      want1 = if exact then keepIds present m.want else m.want
      asked1 =
        if exact
          then fmap (\f -> f {ids = keepIds present f.ids}) m.asked
          else m.asked
      pooled = Set.fromList l.kept
      -- in the order in which they were first heard
      late =
        [ i
        | i <- nubOrd (map fst (reverse rd.heard)),
          Just (SawAdded s) <- [lastHeard i],
          after s,
          Set.notMember i inNode
        ]
      gone = [k | k <- Set.toList pooled, not (present k)]
      (saidGone, lacking0) = partition leftNode gone
      -- absent from a list taken while the node's chain was not the
      -- store's says nothing: it may be confirmed
      lacking = if l.onTip then lacking0 else []
      -- what the store lacks of the node's mempool, as this reading
      -- shows it
      lacks =
        [ i
        | i <- filter present l.node <> late,
          Set.notMember i pooled,
          Set.notMember i m.inBlock
        ]
      -- wanted in the order of the listing, which puts each after
      -- what it spends from, and before what was wanted and that the
      -- listing does not name: what came during the reading, which
      -- may spend from what it names
      lacksSet = Set.fromList lacks
      asking i = maybe False (hasId i . (.ids)) asked1
      want2 = idsOf (filter (not . asking) lacks <> filter (`Set.notMember` lacksSet) (idList want1))
      -- the first message of the subscription came while this reading
      -- was out: if the reading may have been made before it, read
      -- once more (@firstHeard@)
      before = case (rd.first, l.sequence) of
        (Nothing, _) -> False
        (Just (FirstNumbered s), Just q) -> s > q
        (Just _, _) -> True
      -- a reading on the tip is the reading that a move would owe:
      -- what the pool refused before it, it lists again, and wants
      -- or takes out. Kept owed, the debt
      -- waited for a move that may not come, as after a
      -- reorganisation of Bitcoin Cash Node, which finds no block,
      -- and the mirror stayed dirty until the next block
      owed0
        | l.onTip = m.owed {atMove = False}
        | null lacking0 = m.owed
        | otherwise = needAtMove m.owed
      base =
        m
          { out = Nothing,
            want = want2,
            refused = noIds,
            asked = asked1,
            -- every id that the store lacks is now wanted or asked for
            named = lacksSet,
            listedAt = l.sequence,
            owed = if before then need owed0 else owed0
          }
   in (base, [Remove k LeftNode | k <- saidGone] <> [Remove k NotInNode | k <- lacking])

-- | The answer to a sweep: take out of the store what it keeps and the
-- node lacks, if the node's chain was the store's when it listed (@onTip@
-- of t'Listing'), and nothing else. A sweep made while it was not is let
-- be: the next move owes another.
--
-- A sweep does not hold back fetches, so it must hold no fetch's answer
-- that it could take for a removal. It cannot: the runner carries out
-- requests one at a time, in order, and reads what the store keeps right
-- after the node's list, so every put is made either before both or after
-- both. What was put before the list and is missing from it left the
-- node.
--
-- It wants nothing: what the store lacks of the node's mempool, the
-- machine knows already, wanted, asked for, refused or in a block of the
-- store's view, or the node announced it and the mirror missed the
-- message. Then, or if the first message of the subscription came while
-- the sweep was out (@firstHeard@), the machine cannot tell what it lacks,
-- and owes a whole reading at once, which makes it dirty.
sweepListed :: (Ord i) => Reading i -> Listing i -> Mirror i -> (Mirror i, [Output i t])
sweepListed rd l m
  | not (null unknown) || isJust rd.first = (m {out = Nothing, owed = need m.owed}, [])
  | otherwise = (m {out = Nothing}, [Remove k NotInNode | l.onTip, k <- l.kept, Set.notMember k inNode])
  where
    inNode = Set.fromList l.node
    pooled = Set.fromList l.kept
    known i =
      hasId i m.want
        || hasId i m.refused
        || Set.member i m.inBlock
        || Set.member i m.named
        || maybe False (hasId i . (.ids)) m.asked
    unknown = [i | i <- l.node, Set.notMember i pooled, not (known i)]

-- | Ask what is wanted and owed, if the subscription is made: a fetch
-- first, then a reading.
--
-- The fetch goes first so that a reading never waits for a fetch to be
-- out: under steady traffic a fetch is almost always out, and new ids
-- come during each one, so a reading that waited for none to be out
-- could wait for ever. Since the node answers in order, the fetch is
-- answered before the reading, whose listing then counts what it brought
-- as the store's.
--
-- The other way round, a fetch waits while a reading is out or owed at
-- once. The listing puts what it names in its order, parents first, ahead
-- of what came during the reading, which may spend from it: a fetch that
-- went out meanwhile would offer such a child before the parents that the
-- listing names, and the pool, refusing it, would keep the mirror dirty
-- until the next block. The wait is one reading long.
settle :: (Ord i) => Mirror i -> (Mirror i, [Output i t])
settle m0
  | not m0.linked = (m0, [])
  | otherwise =
      let (m1, f) = fetchIfWanted m0
          (m2, r) = readIfOwed m1
       in (m2, f <> r)

-- | A reading, if one is owed now and none is out, or else a sweep, if
-- one is owed. A whole reading does all that a sweep would, and pays it.
readIfOwed :: Mirror i -> (Mirror i, [Output i t])
readIfOwed m
  | isJust m.out = (m, [])
  | m.owed.now =
      -- what is owed at the next move stays owed: a reading now may be
      -- made while the node's chain is still not the store's, and then
      -- does none of what the reading at the move is for
      ask True m.owed {now = False, sweep = False}
  | m.owed.sweep = ask False m.owed {sweep = False}
  | otherwise = (m, [])
  where
    ask whole o =
      let r = Req m.next
          rd = Reading {request = r, full = whole, first = Nothing, heard = []}
       in (m {out = Just rd, owed = o, next = m.next + 1}, [Ask (ReadPool r)])

fetchIfWanted :: (Ord i) => Mirror i -> (Mirror i, [Output i t])
fetchIfWanted m
  | isJust m.asked || wholeOut m || m.owed.now || idCount m.want == 0 = (m, [])
  | otherwise =
      let (taken, rest) = takeIds m.settings.batch m.want
          r = Req m.next
          f = Fetching {fetchReq = r, ids = idsOf taken}
       in (m {want = rest, asked = Just f, next = m.next + 1}, [Ask (Fetch r taken)])

-------------------------------------------------------------------------------
-- Reading it
-------------------------------------------------------------------------------

-- | What the machine owes.
owed :: Mirror i -> Owed
owed m = m.owed

-- | Whether the next move of the store's tip owes a reading: one is owed
-- for it ('atMove'), or the pool refused an id that is still refused.
owesAtMove :: Mirror i -> Bool
owesAtMove m = m.owed.atMove || idCount m.refused > 0

-- | Whether a whole reading is out: a sweep is not.
wholeOut :: Mirror i -> Bool
wholeOut m = maybe False (.full) m.out

-- | Whether the reading out is a sweep (@sweep@ of t'Owed').
sweeping :: Mirror i -> Bool
sweeping m = maybe False (not . (.full)) m.out

-- | Whether the subscription is made.
isLinked :: Mirror i -> Bool
isLinked m = m.linked

-- | The reading out.
reading :: Mirror i -> Maybe Req
reading m = (.request) <$> m.out

-- | The fetch out, with the ids of it that are still wanted.
fetching :: Mirror i -> Maybe (Req, [i])
fetching m = (\f -> (f.fetchReq, idList f.ids)) <$> m.asked

-- | The ids to fetch, in order.
wanted :: Mirror i -> [i]
wanted m = idList m.want

-- | Whether the machine knows that the store's pool may differ from the
-- node's mempool for more than the time of the requests out: it is not
-- subscribed, it reads, it owes a reading, or a change waits for the next
-- block to be checked.
isDirty :: Mirror i -> Bool
isDirty m =
  not m.linked
    || wholeOut m
    || m.owed.now
    || owesAtMove m

-- | Whether the store's pool holds the node's mempool as the last reading
-- showed it: the machine is not dirty, and has not been since everything
-- that the reading named was taken in (fetched, and offered or found gone
-- from the node). What the node took
-- after the reading is fetched as it comes, and does not make it wait:
-- a node that never stops taking transactions has an id on its way at
-- almost every instant. On Bitcoin Cash Node, short of what the node let
-- go silently since the last reading.
isSynced :: Mirror i -> Bool
isSynced m = m.latched

-- | Whether nothing is on its way at this instant: not dirty, and nothing
-- to fetch, refused or asked for. Not what 'isSynced' says: a
-- node that never stops taking transactions may never leave such an
-- instant to a store. The model checker shows the difference.
isQuiet :: Mirror i -> Bool
isQuiet m =
  not (isDirty m)
    && idCount m.want == 0
    && idCount m.refused == 0
    && isNothing m.asked

-- | Whether the machine waits on nothing of its own: it is linked, no
-- request is out, no reading is owed at once, and nothing is left to
-- fetch. It is a pure machine, so its only inputs are what the node says,
-- the answers to its requests and what the store does; with no request
-- out, nothing it holds can change the store's pool until the node or the
-- store's tip gives it something new. What it may still hold, the ids
-- that the pool refused and a reading owed at the next move, waits for
-- exactly such an input.
--
-- Not 'isQuiet', which wants those empty too, and not 'isSynced': a
-- machine can be idle with a refused id that only the next block can let
-- in. This is what a test reads to know that a store's pool will not
-- change any more while its node stays as it is
-- (@Haskoin.Store.Mirror.Run.runnerRest@), without waiting on a clock
-- to see that nothing comes.
isIdle :: Mirror i -> Bool
isIdle m =
  m.linked
    && isNothing m.out
    && isNothing m.asked
    && not m.owed.now
    && not m.owed.sweep
    && idCount m.want == 0

-- | How many ids the machine holds, in all its lists: the ids to fetch,
-- refused, in a block of the store's view, named by the last reading, in
-- the fetch out, and the changes heard during the reading out.
held :: Mirror i -> Int
held m =
  idCount m.want
    + idCount m.refused
    + Set.size m.inBlock
    + Set.size m.named
    + inFetch
    + inReading
  where
    inFetch = case m.asked of
      Just f -> idCount f.ids
      Nothing -> 0
    inReading = case m.out of
      Just rd -> length rd.heard
      Nothing -> 0

-- | The requests that the machine waits for.
outstanding :: Mirror i -> [Req]
outstanding m =
  [rd.request | Just rd <- [m.out]]
    <> [f.fetchReq | Just f <- [m.asked]]

-- | Give the requests new numbers, and the next request the number given:
-- for a model checker, so that two states that differ only in how many
-- requests were made are one. The numbers must keep their order, and the
-- next number must be above them all.
renumber :: (Req -> Req) -> Req -> Mirror i -> Mirror i
renumber f (Req n) m =
  m
    { out = fmap (\rd -> rd {request = f rd.request}) m.out,
      asked = fmap (\a -> a {fetchReq = f a.fetchReq}) m.asked,
      next = n
    }
