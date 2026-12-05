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
--   difference: 'reading' and the document say exactly how far.
--
-- = The shape of it
--
-- * __Events in, requests and changes out.__ The inputs are what happened
--   ('Input'): a subscription made or lost, a message with whether others
--   were lost before it, a block of the store, a loss of the store's pool,
--   and the answers to the machine's own requests. The outputs
--   ('Output') are requests to the node ('Request': read the mempool,
--   fetch transactions, send some back) and changes to the store's pool
--   ('Add', 'Remove' with a 'Reason'). There is no clock among the inputs,
--   so the machine cannot ask on one: every request is the answer to an
--   input.
--
-- * __A reading when the mirror cannot know__ ('Why'). After a
--   subscription the node may have restarted, so the mirror reads the
--   node's mempool and sends back what the store holds and the node lacks
--   ('Restoring'): both nodes write @mempool.dat@ only when they stop
--   cleanly, so a node that crashed has lost its mempool, and the store's
--   durable records still hold it. After a lost message, a block taken
--   back by the store, a loss of the pool, or a block on Bitcoin Cash Node,
--   the mirror reads the mempool and takes out of the store what the node
--   lacks ('Mirroring'). So it does after the first message of a
--   subscription, unless a reading that comes after it is owed already,
--   since no counter shows what was lost before that message
--   (@firstHeard@).
--
-- * __One request of a kind at a time.__ One reading, one fetch, one
--   sending back. What comes meanwhile waits in the machine, and goes in
--   the next request of its kind, so that a busy node gets larger requests
--   and never more of them: batching without a timer.
--
-- * __A bound on everything held__ ('limit'). What the machine holds grows
--   with what the node does in six places, each a t'Capped' of
--   "Haskoin.Store.Mirror.Capped", which cannot hold more than its
--   capacity: the ids to fetch, the ids of the fetch out, the ids that the
--   pool refused, the ids that a block of the store's view holds, what is
--   heard during a reading, and what the last reading named and is not
--   taken in yet. Over the bound the
--   machine forgets what did not fit and reads the mempool again once it
--   has asked for what it holds ('drained'): it never holds more, and
--   loses nothing for good. It holds no copy of the store's pool: a
--   reading lists both sides. A node's mempool larger than the room is
--   so taken in windows of a room each, one reading a window: a quiet
--   node of N transactions is mirrored after @max 1 (ceiling (N \/ room))@
--   readings, and one that takes new transactions more slowly than the
--   store fetches them after a few more.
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
--       still have. Those are wanted again at once, and offered after the
--       removal;
--
--     * the pool refuses what spends from a transaction that it lacks, or
--       from a block that the store has not taken. The refused ids are
--       kept, in a t'Capped' too, and wanted again when the pool takes another
--       transaction or the store's tip moves, the two events that can
--       make room for them. A refusal also owes a reading at the next
--       move ('atMove'), once however many refusals: what the machine
--       could not apply it reads again then. Tried again alone, an
--       offer that spends from what the pool lost, as when its keys
--       were deleted from Redis, would be refused at every block for
--       ever; the reading lists what the pool lacks, and takes it.
--
-- * __The pool is held while the tip moves.__ A move of the fleet's tip
--   refuses every other change of the pool until it is done. An offer
--   refused so comes back as 'NotTaken', and is offered again when the
--   tip moves; a removal refused so comes back as 'NotRemoved', and the
--   machine reads the node's mempool again at that move. A reading whose
--   other side, what the store keeps, cannot be read because the tip
--   moved meanwhile comes back as 'Unread', and is made again at that
--   move too: only a failure of the node starts the subscription over,
--   and with it a restore. A move back puts
--   the transactions of the blocks it leaves into the pool, and owes a
--   reading of its own ('StoreMoved'): so the pool can hold, for the time
--   of one reading after a reorganisation, transactions that the node
--   did not take back.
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
--   and the next 'Linked' restores. That is an event, and no request is
--   tried again on a clock.
--
-- The ids and the bodies of transactions can be of any type, so that the
-- specs run the machine on small numbers.
module Haskoin.Store.Mirror
  ( -- * Configuration
    Chain (..),
    Config,
    config,
    defaultConfig,
    defaultRoom,
    defaultBatch,
    chainOf,
    roomOf,
    batchOf,
    limit,
    namedRoom,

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
    Kept (..),
    Sent (..),
    Verdict (..),

    -- * Outputs
    Output (..),
    Request (..),
    Reason (..),
    Req (..),

    -- * Reading it
    Why (..),
    Owed (..),
    owed,
    isLinked,
    reading,
    fetching,
    sendingBack,
    wanted,
    isDirty,
    isSynced,
    isQuiet,
    isIdle,
    held,
    sendOrder,

    -- * For the model checker
    outstanding,
    renumber,
  )
where

-- Every function here handles every case: GHC checks it with
-- -Wincomplete-patterns of -Wall, and the package has no warning. Two
-- functions call themselves: 'sendOrder', once for each id that it puts in
-- order, and an id is put in order once; and 'spenders', once for each id
-- that it finds, and an id is found once. Everything else goes through
-- finite lists and maps with folds, so each step ends.

import Data.List (partition, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Store.Mirror.Capped (Capped)
import Haskoin.Store.Mirror.Capped qualified as Capped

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

-- | The chain of the node and the bounds of the machine. Abstract, so that
-- the bounds are always sound: made by 'config' or 'defaultConfig'.
data Config = Config
  { chain :: !Chain,
    -- | the most ids to fetch that the machine keeps, and the most changes
    -- that it keeps of what it hears during a reading
    room :: !Int,
    -- | the most ids in one fetch
    batch :: !Int
  }
  deriving (Eq, Ord, Show)

-- | A configuration, if its bounds are sound: room for one id at least,
-- and a fetch of one id at least and of no more than the room.
config :: Chain -> Int -> Int -> Either String Config
config c r b
  | r < 1 = Left ("the room of the mirror must be one id at least, not " <> show r)
  | b < 1 = Left ("a fetch of the mirror must ask for one id at least, not " <> show b)
  | b > r = Left ("a fetch of the mirror cannot ask for more than its room of " <> show r <> " ids")
  | otherwise = Right Config {chain = c, room = r, batch = b}

-- | The bounds of a store: room for a hundred thousand ids, and fetches of
-- a thousand. The mempool of Bitcoin Core has held more than three hundred
-- thousand transactions, so a store that starts empty against such a node
-- reads it four times, a window of a room each, and fetches a thousand at
-- a time; in normal
-- work the machine holds the few that came since the last answer. A
-- hundred thousand ids of 32 bytes in two trees each cost about 15 MB, and
-- the machine has five rooms and two fetches of them at worst ('limit'):
-- about 75 MB, never reached together, since the ids to fetch and what
-- the reading named are mostly the same ids.
defaultConfig :: Chain -> Config
defaultConfig c = Config {chain = c, room = defaultRoom, batch = defaultBatch}

-- | The room of a store ('defaultConfig').
defaultRoom :: Int
defaultRoom = 100000

-- | The most ids in one fetch of a store ('defaultConfig').
defaultBatch :: Int
defaultBatch = 1000

-- | The node of a configuration.
chainOf :: Config -> Chain
chainOf c = c.chain

-- | The room of a configuration.
roomOf :: Config -> Int
roomOf c = c.room

-- | The most ids in one fetch of a configuration.
batchOf :: Config -> Int
batchOf c = c.batch

-- | The most ids that a machine of this configuration ever holds, whatever
-- happens: the room of the ids to fetch, of those that the pool refused,
-- of those that a block of the store's view holds and of what it hears
-- during a reading, one fetch, and what the last reading named
-- ('namedRoom'). 'held' is never more, by construction.
limit :: Config -> Int
limit c = 4 * c.room + c.batch + namedRoom c

-- | The room of the ids that a reading named and that are not taken in
-- yet: all that a reading can name is wanted or asked for, a room and a
-- fetch.
namedRoom :: Config -> Int
namedRoom c = c.room + c.batch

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

-- | What the store holds of a transaction of its pool, as a reading lists
-- it: from the pool and from the durable records, which outlive a loss of
-- the pool.
data Kept i = Kept
  { txid :: !i,
    -- | when it entered the store's pool: the oldest is sent back first
    time :: !Word64,
    -- | the transactions that it spends from, of those that the store
    -- keeps: they are sent back before it
    parents :: ![i],
    -- | whether it is in the pool now, and not only in the records
    pooled :: !Bool
  }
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
    kept :: ![Kept i],
    -- | whether the node's chain was the store's while it listed its
    -- mempool: its best block, read just before the ids and just after
    -- them, was both times the tip of the store's pool that the machine
    -- was last told of ('StoreMoved'). Otherwise a transaction that the
    -- list lacks may be one that the node confirmed in a block that the
    -- store has not taken, and the reading takes nothing out (@listed@).
    onTip :: !Bool
  }
  deriving (Eq, Ord, Show)

-- | What became of a transaction sent back to the node.
data Sent
  = -- | the node has it now: it took it, or had it already
    Accepted
  | -- | the node refused it
    Refused
  | -- | nothing was sent: the store no longer has its body, neither in
    -- its records nor in the pool at the fleet tip. Only a move of the
    -- tip takes a transaction out of the pool behind the keeper, and the
    -- move owes a reading of its own ('atMove'), so nothing more is owed
    -- for it, and nothing leaves: the pool does not hold it
    Unsent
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
  | -- | the pool did not take it: it spends what another of the pool
    -- spends, or what neither the pool nor the store's tip has, or a move
    -- of the tip held the pool. Tried again at the next move of the tip,
    -- which also owes a reading ('atMove')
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
    -- move puts back into the pool, from the store's own data, every
    -- transaction of the blocks that it leaves, so that none is missing
    -- for a moment; the node takes them back into its mempool too, but
    -- not all of them: Bitcoin Core keeps out a spend of a coinbase that
    -- is no longer mature, and both keep out one whose input the new
    -- branch spends. The node says so before the store's move, if at
    -- all: when the node reorganises, those transactions are still
    -- confirmed for the store, and a removal of them does nothing. Only a
    -- reading taken after the move sees what the node did not take back,
    -- and takes it out of the pool. On Bitcoin Cash Node the reading that
    -- every block owes is that reading: there is one, not two.
    StoreMoved !Move
  | -- | the store's pool was lost, as when Redis is emptied: the durable
    -- records hold what it had
    PoolLost
  | -- | the answer to 'ReadPool'
    Listed !Req !(Listing i)
  | -- | the answer to 'Fetch': each id asked for, with the transaction if
    -- the node's mempool still had it
    Fetched !Req ![(i, Maybe t)]
  | -- | the answer to 'SendBack': each id with what the node did with it
    SentBack !Req ![(i, Sent)]
  | -- | a request got no answer: the node's RPC failed. The machine then
    -- takes the subscription for lost too ('Resubscribe').
    Failed !Req
  | -- | the node answered a 'ReadPool', and the store could not list
    -- what it keeps to set against it, because its tip moved while it
    -- read its pool. Nothing is wrong with the node or the
    -- subscription: the reading is made again at the next move of the
    -- store's tip ('atMove'), which the moving tip brings, with the same
    -- reason.
    --
    -- Taken as a failure of the node ('Failed'), it started the
    -- subscription over, and the reading after every subscription, which
    -- restores a mempool that the node may have lost, gave back to the
    -- node what it had let go itself: a payment whose coinbase was no
    -- longer mature after a reorganisation, which the node took again
    -- once the coinbase was mature, so that the store kept for good what
    -- its node had forgotten.
    Unread !Req
  | -- | what the store's pool did with an 'Add'
    Offered !i !Verdict
  | -- | the store's pool could not take a transaction out for a 'Remove'
    -- now: a move of the tip held it, and nothing was changed. The pool
    -- refuses every change while a move of the tip is carried out, and
    -- until the move's transactions have left. A move that holds the pool
    -- ends in a move of the tip, so the machine owes a reading at the
    -- next move ('atMove'), which lists the transaction again if the
    -- store still keeps it, and takes it out if the node lacks it then.
    -- Taken as done, a removal refused in the middle of a reorganisation
    -- left in the pool for good a transaction that the node had dropped.
    NotRemoved !i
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
  | -- | send these transactions of the store's records to the node with
    -- @sendrawtransaction@, one after the other in this order, which puts
    -- the oldest first and each after those that it spends from; answered
    -- by 'SentBack'
    SendBack !Req ![i]
  deriving (Eq, Ord, Show)

-- | Why a transaction leaves the store's pool.
data Reason
  = -- | the node said that it left its mempool (Bitcoin Core, @R@)
    LeftNode
  | -- | a reading of the node's mempool did not list it
    NotInNode
  | -- | the node refused it when the store sent it back
    RefusedByNode
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | What the machine says to do, in order.
data Output i t
  = -- | ask the node
    Ask !(Request i)
  | -- | offer the transaction to the store's pool, and say what became of
    -- it with 'Offered'
    Add !i !t
  | -- | take the transaction, and what spends from it, out of the store's
    -- pool and its records
    Remove !i !Reason
  | -- | end the subscription, and make it again once the node answers its
    -- RPC: a request failed, and what the node does meanwhile is unknown.
    -- The machine is as after 'Unlinked' already, and the next 'Linked'
    -- restores.
    Resubscribe
  deriving (Eq, Ord, Show)

-------------------------------------------------------------------------------
-- The state
-------------------------------------------------------------------------------

-- | Why the machine reads the node's mempool.
data Why
  = -- | to take out of the store what the node lacks
    Mirroring
  | -- | to send back to the node what the store holds and the node lacks:
    -- after every subscription, since the node may have lost its mempool
    Restoring
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | What the machine owes: the readings that it will make, and when.
data Owed = Owed
  { -- | a reading at once, as soon as no other is out and nothing is being
    -- sent back
    now :: !(Maybe Why),
    -- | a reading once the ids to fetch are all asked for: some did not
    -- fit
    drained :: !Bool,
    -- | a reading at the next move of the store's tip, and why: the pool
    -- did not take an offer ('NotTaken'), or could not take a
    -- transaction out while a move held it ('NotRemoved'), or a reading
    -- was made while the node's chain was not the store's (@onTip@ of
    -- t'Listing'), or the store could not read its own side of a reading
    -- while its tip moved ('Unread'). What the machine could not apply,
    -- it reads again at the next move, once however many
    atMove :: !(Maybe Why)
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
    why :: !Why,
    -- | the first message of the subscription, if it came while this
    -- reading was out
    first :: !(Maybe FirstHeard),
    -- | the last change of each transaction heard since it was asked
    heard :: !(Capped i Seen),
    -- | whether a change did not fit: the answer is then of no use, and
    -- the mempool is read again
    spoiled :: !Bool
  }
  deriving (Eq, Ord, Show)

-- | A fetch out, with the ids of it that are still wanted.
data Fetching i = Fetching
  { fetchReq :: !Req,
    ids :: !(Capped i ())
  }
  deriving (Eq, Ord, Show)

-- | The machine. Abstract: made by 'start' and changed by 'step'.
data Mirror i = Mirror
  { settings :: !Config,
    -- | whether the subscription is made
    linked :: !Bool,
    -- | the reading out
    out :: !(Maybe (Reading i)),
    -- | the ids to fetch, in the order in which they came
    want :: !(Capped i ()),
    -- | the ids that the pool refused since the last reading, in order:
    -- wanted again when the pool takes another transaction or the store's
    -- tip moves, either of which can make room for them
    refused :: !(Capped i ()),
    -- | the ids whose offer a block of the store's view held ('InBlock')
    -- since the store's tip last moved: a reading does not fetch them
    -- again until it moves, since the answer would be the same. Only a
    -- move changes the view; the cap only makes the machine fetch again
    inBlock :: !(Capped i ()),
    asked :: !(Maybe (Fetching i)),
    -- | the ids that the last reading named and that are not taken in
    -- yet: wanted, asked for, or offered and not answered ('isSynced')
    named :: !(Capped i ()),
    -- | whether the machine has been in sync since it last was dirty: set
    -- once nothing is left in 'named', and nothing is sent back
    latched :: !Bool,
    -- | the sending back out
    sending :: !(Maybe Req),
    owed :: !Owed,
    -- | Bitcoin Core: the sequence number of the last reading. A change
    -- numbered below it is in that reading already.
    listedAt :: !(Maybe Word64),
    -- | the number of the next request
    next :: !Word64
  }
  deriving (Eq, Ord, Show)

-- | A machine that knows nothing: not subscribed, and owing a reading that
-- restores the node's mempool once it is. A store starts with it, after a
-- restart too: its pool and its records are durable, and the machine holds
-- nothing that must outlive the process.
start :: Config -> Mirror i
start c =
  Mirror
    { settings = c,
      linked = False,
      out = Nothing,
      want = Capped.empty c.room,
      refused = Capped.empty c.room,
      inBlock = Capped.empty c.room,
      asked = Nothing,
      named = Capped.empty (namedRoom c),
      latched = False,
      sending = Nothing,
      owed = restore,
      listedAt = Nothing,
      next = 0
    }

restore :: Owed
restore = Owed {now = Just Restoring, drained = False, atMove = Nothing}

clear :: Owed
clear = Owed {now = Nothing, drained = False, atMove = Nothing}

-- | Owe a reading at once, for a reason, or the stronger of that and the
-- one owed already.
need :: Why -> Owed -> Owed
need w o = case o.now of
  Nothing -> o {now = Just w}
  Just v -> o {now = Just (max v w)}

-- | Owe a reading at the next move, for a reason, or the stronger of that
-- and the one owed then already.
needAtMove :: Why -> Owed -> Owed
needAtMove w o = o {atMove = Just (maybe w (max w) o.atMove)}

-- | At a move of the store's tip: what was owed for it is owed now, with
-- its reason, and at least to mirror.
moved :: Owed -> Owed
moved o = need (maybe Mirroring (max Mirroring) o.atMove) o {atMove = Nothing}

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
-- otherwise it is set once all that the last reading named is taken in
-- and nothing is sent back, and stays set. What comes after the reading
-- is fetched as it comes, and leaves it set.
latch :: Mirror i -> Mirror i
latch m =
  m {latched = not (isDirty m) && (m.latched || (Capped.size m.named == 0 && isNothing m.sending))}

-- | Forget all that was out and all that was wanted: what the node said on
-- a subscription that ended no longer tells what it has.
forget :: Bool -> Mirror i -> Mirror i
forget up m =
  m
    { linked = up,
      out = Nothing,
      want = Capped.empty m.settings.room,
      refused = Capped.empty m.settings.room,
      inBlock = Capped.empty m.settings.room,
      asked = Nothing,
      named = Capped.empty (namedRoom m.settings),
      latched = False,
      sending = Nothing,
      owed = restore,
      listedAt = Nothing
    }

react :: (Ord i) => Input i t -> Mirror i -> (Mirror i, [Output i t])
react input m = case input of
  Linked -> (forget True m, [])
  Unlinked -> (forget False m, [])
  -- What the machine could not apply owes a reading at the next move,
  -- once however many: a refused offer, as a refused removal. A refused
  -- offer is also tried again at that move, which is enough when the
  -- store was a block behind; the reading is for a pool that lost what
  -- the offer spends, which no move gives back.
  Offered i verdict -> offered i verdict m {named = Capped.delete i m.named}
  NotRemoved _ -> (m {owed = needAtMove Mirroring m.owed}, [])
  _
    | not m.linked -> (m, [])
    | otherwise -> case input of
        Heard c h -> hear c h m
        StoreMoved Back -> (retry (viewMoved m) {owed = moved m.owed}, [])
        StoreMoved Forward
          | m.settings.chain == BitcoinCashNode || isJust m.owed.atMove ->
              (retry (viewMoved m) {owed = moved m.owed}, [])
          | otherwise -> (retry (viewMoved m), [])
        PoolLost -> (m {owed = need Mirroring m.owed}, [])
        Listed r l -> case m.out of
          Just rd | rd.request == r -> listed rd l m
          _ -> (m, [])
        Fetched r got -> case m.asked of
          Just f | f.fetchReq == r -> fetched f got m
          _ -> (m, [])
        SentBack r got
          | m.sending == Just r ->
              -- What leaves takes what spends from it with it, of which
              -- the node may still have some, if it refused for a block
              -- that the store has not taken: a reading after the
              -- removals offers those again. What was not sent changes
              -- nothing ('Unsent').
              let refused = [i | (i, Refused) <- got]
                  o = if null refused then m.owed else need Mirroring m.owed
               in (m {sending = Nothing, owed = o}, [Remove i RefusedByNode | i <- refused])
          | otherwise -> (m, [])
        Failed r
          | r `elem` outstanding m -> (forget False m, [Resubscribe])
          | otherwise -> (m, [])
        Unread r -> case m.out of
          Just rd | rd.request == r -> (m {out = Nothing, owed = needAtMove rd.why m.owed}, [])
          _ -> (m, [])

-- | The pool's answer to an offer. The id is taken in, whatever the
-- answer: it is out of 'named'. A refusal keeps the mirror dirty until
-- the next move all the same ('atMove').
offered :: (Ord i) => i -> Verdict -> Mirror i -> (Mirror i, [Output i t])
offered i verdict m = case verdict of
  Taken -> (retry m, [])
  -- nothing entered the pool, so nothing refused fits better now; the
  -- id is not fetched again until the store's tip moves
  InBlock -> case Capped.insert i () m.inBlock of
    Just kept -> (m {inBlock = kept}, [])
    -- no room to hold it: it is fetched again at the next reading
    Nothing -> (m, [])
  NotTaken -> case Capped.insert i () m.refused of
    Just r -> (m {refused = r, owed = needAtMove Mirroring m.owed}, [])
    Nothing -> (m {owed = needAtMove Mirroring m.owed}, [])

-- | A message of the node.
hear :: (Ord i) => Continuity -> Heard i -> Mirror i -> (Mirror i, [Output i t])
hear c h m0 =
  let m = case c of
        Unbroken -> m0
        Broken -> m0 {owed = need Mirroring m0.owed}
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
-- * A reading owed and not asked yet (the @now@ or the @drained@ of @Owed@) is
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
--
-- Over the room, the windows go on: a reading owed with @drained@ is the
-- next window, which is the reading after the message, and a reading
-- that this message makes owed lists what the store lacks, as every
-- reading does. Nothing starts over.
firstHeard :: Heard i -> Mirror i -> Mirror i
firstHeard h m = case m.out of
  Just rd -> m {out = Just rd {first = Just (maybe FirstUnnumbered FirstNumbered number)}}
  Nothing
    | isJust m.owed.now || m.owed.drained -> m
    | Just s <- number, Just q <- m.listedAt, s <= q -> m
    | otherwise -> m {owed = need Mirroring m.owed}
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

-- | Keep a change heard during a reading, or spoil the reading if there is
-- no room for it.
record :: (Ord i) => i -> Seen -> Reading i -> Mirror i -> Mirror i
record i seen rd m
  | rd.spoiled = m
  | otherwise = case Capped.insert i seen rd.heard of
      Just h -> m {out = Just rd {heard = h}}
      Nothing -> m {out = Just rd {heard = Capped.empty m.settings.room, spoiled = True}}

-- | Want an id fetched, unless it is wanted already; with no room, owe a
-- reading once what is wanted is fetched. An id that a fetch out asks for
-- is wanted again: that fetch may have reached the node before the
-- transaction came back to its mempool, after a block took it out
-- silently and a block taken back returned it.
wantId :: (Ord i) => i -> Mirror i -> Mirror i
wantId i m = case Capped.insert i () m.want of
  Just w -> m {want = w}
  Nothing -> m {owed = m.owed {drained = True}}

-- | Want an id no longer, and do not use what a fetch out brings of it.
unwant :: (Ord i) => i -> Mirror i -> Mirror i
unwant i m =
  m
    { want = Capped.delete i m.want,
      refused = Capped.delete i m.refused,
      asked = fmap (\f -> f {ids = Capped.delete i f.ids}) m.asked,
      named = Capped.delete i m.named
    }

-- | Want again what the pool refused: it took another transaction, which
-- may be what one of them spends from, or the store's tip moved, which
-- may have confirmed it. A transaction that a block taken back returns to
-- the node's mempool enters it after those that spend from it, which the
-- pool refuses until it comes.
-- | The machine after a move of the store's tip: what a block of the old
-- view held may be offered again.
viewMoved :: Mirror i -> Mirror i
viewMoved m = m {inBlock = Capped.empty m.settings.room}

retry :: (Ord i) => Mirror i -> Mirror i
retry m
  | Capped.size m.refused == 0 = m
  | otherwise =
      let (w, full) = wantAll (Capped.keys m.refused) m.want
       in m
            { want = w,
              refused = Capped.empty m.settings.room,
              owed = if full then m.owed {drained = True} else m.owed
            }

-- | The answer to a fetch: what the node still had is offered to the pool,
-- in the order of the request, which put each after what it spends from.
-- What the node no longer had is let be: a removal or a block says why.
fetched :: (Ord i) => Fetching i -> [(i, Maybe t)] -> Mirror i -> (Mirror i, [Output i t])
fetched f got m =
  let bodies = Map.fromList [(i, t) | (i, Just t) <- got]
      -- what the node no longer had is taken in: it is gone from the node
      gone = [i | i <- Capped.keys f.ids, Map.notMember i bodies]
   in ( m {asked = Nothing, named = foldl' (flip Capped.delete) m.named gone},
        [Add i t | i <- Capped.keys f.ids, Just t <- [Map.lookup i bodies]]
      )

-- | The answer to a reading: the node's mempool as it is now, from the
-- listing and what was heard since, set against what the store keeps.
--
-- * What the node has and the pool lacks is wanted.
-- * What the store keeps and the node lacks leaves the store, with
--   'LeftNode' if the node said that it left it, or else, after a
--   subscription, is sent back to the node, and otherwise leaves with
--   'NotInNode'.
-- * What leaves drags along what spends from it, of what the store keeps:
--   what of that the node has is wanted again.
-- * A reading made while the node's chain was not the store's (@onTip@
--   of t'Listing' false) takes nothing out and sends nothing back for
--   what the node lacks: lacking may mean confirmed in a block that the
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
--   mirror must take in before it is in sync ('isSynced'): what fits of
--   it, since what does not fit owes the next window ('drained'), which
--   keeps the mirror dirty.
listed :: (Ord i) => Reading i -> Listing i -> Mirror i -> (Mirror i, [Output i t])
listed rd l m
  | rd.spoiled = (m {out = Nothing, owed = need rd.why m.owed}, [])
  | otherwise =
      let inNode = Set.fromList l.node
          after s = case l.sequence of
            Nothing -> True
            Just q -> s >= q
          lastHeard i = Capped.lookup i rd.heard
          present i = case lastHeard i of
            Just (SawAdded s) | after s -> True
            Just (SawRemoved s) | after s -> False
            _ -> Set.member i inNode
          leftNode i = case lastHeard i of
            Just (SawRemoved _) -> True
            _ -> False
          exact = isJust l.sequence
          want1 = if exact then dropKeys (not . present) m.want else m.want
          asked1 =
            if exact
              then fmap (\f -> f {ids = dropKeys (not . present) f.ids}) m.asked
              else m.asked
          kept = Map.elems (Map.fromList [(k.txid, k) | k <- l.kept])
          pooled = Set.fromList [k.txid | k <- kept, k.pooled]
          late = [i | (i, SawAdded s) <- Capped.toList rd.heard, after s, Set.notMember i inNode]
          gone = [k | k <- kept, not (present k.txid)]
          (saidGone, lacking0) = partition (leftNode . (.txid)) gone
          -- absent from a list taken while the node's chain was not the
          -- store's says nothing: it may be confirmed
          lacking = if l.onTip then lacking0 else []
          -- A restoring that a reading off the tip put off to the next
          -- move has not been made: a reading on the tip makes it,
          -- whatever it was asked for. Taken as a mirroring, it would
          -- take out as not in the node what it is to send back, as a
          -- store did whose member took its first turn while its node had
          -- one block more: the first reading was off the tip, and the
          -- next, on it, emptied the pool that the node had lost.
          promoted = l.onTip && m.owed.atMove == Just Restoring
          why = if promoted then Restoring else rd.why
          -- what leaves the store takes what spends from it along, of
          -- which the node may still have some: a transaction that it
          -- confirmed in a block that the store has not taken yet. Those
          -- are wanted again, and offered after the removals.
          leaving = case why of
            Mirroring -> map (.txid) (saidGone <> lacking)
            Restoring -> map (.txid) saidGone
          dragged = spenders kept leaving
          -- what the store lacks of the node's mempool, as this reading
          -- shows it
          lacks =
            [ i
            | i <- filter present l.node <> late,
              Set.notMember i pooled || Set.member i dragged,
              not (Capped.member i m.inBlock)
            ]
          -- wanted in the order of the listing, which puts each after
          -- what it spends from, and before what was wanted and that the
          -- listing does not name: what came during the reading, which
          -- may spend from what it names
          lacksSet = Set.fromList lacks
          (want2, full) =
            wantAll
              (filter (`Set.notMember` asking) lacks <> filter (`Set.notMember` lacksSet) (Capped.keys want1))
              (Capped.empty m.settings.room)
          asking = maybe Set.empty (Set.fromList . Capped.keys . (.ids)) asked1
          -- of it, what is wanted or asked for: what did not fit is read
          -- again, and keeps the mirror dirty until then ('drained')
          isOut i = Capped.member i want2 || any (Capped.member i . (.ids)) asked1
          named = Capped.fromList (namedRoom m.settings) [(i, ()) | i <- lacks, isOut i]
          -- the first message of the subscription came while this reading
          -- was out: if the reading may have been made before it, read
          -- once more (@firstHeard@), unless the next window will
          -- ('drained')
          before = case (rd.first, l.sequence) of
            (Nothing, _) -> False
            (Just (FirstNumbered s), Just q) -> s > q
            (Just _, _) -> True
          -- a restoring made here is no longer owed at the move, which
          -- still owes a mirroring
          owedHere = if promoted then m.owed {atMove = Just Mirroring} else m.owed
          owed0 = if l.onTip || null lacking0 then owedHere else needAtMove why owedHere
          owed1
            | full = owed0 {drained = True}
            | before = need Mirroring owed0
            | otherwise = owed0
          base =
            m
              { out = Nothing,
                want = want2,
                refused = Capped.empty m.settings.room,
                asked = asked1,
                named,
                listedAt = l.sequence,
                owed = owed1
              }
          removedSaid = [Remove k.txid LeftNode | k <- saidGone]
       in case why of
            Mirroring -> (base, removedSaid <> [Remove k.txid NotInNode | k <- lacking])
            Restoring
              | null lacking -> (base, removedSaid)
              | otherwise ->
                  let r = Req base.next
                   in ( base {sending = Just r, next = base.next + 1},
                        removedSaid <> [Ask (SendBack r (sendOrder lacking))]
                      )

-- | What spends from these transactions, at any depth, of what the store
-- keeps.
spenders :: (Ord i) => [Kept i] -> [i] -> Set.Set i
spenders kept roots = grow Set.empty roots
  where
    children = Map.fromListWith (<>) [(p, [k.txid]) | k <- kept, p <- k.parents, p /= k.txid]
    -- each id is added once, and only an id added is looked at, so the
    -- walk ends
    grow found [] = found
    grow found (x : xs) =
      let kids = case Map.lookup x children of
            Just cs -> filter (`Set.notMember` found) cs
            Nothing -> []
       in grow (foldr Set.insert found kids) (kids <> xs)

-- | Take out the keys that a test picks.
dropKeys :: (Ord k) => (k -> Bool) -> Capped k v -> Capped k v
dropKeys out c = foldl' (flip Capped.delete) c (filter out (Capped.keys c))

-- | Want ids in order, as many as there is room for, and say whether some
-- did not fit.
wantAll :: (Ord i) => [i] -> Capped i () -> (Capped i (), Bool)
wantAll ids w0 = foldl' add (w0, False) ids
  where
    add (w, full) i = case Capped.insert i () w of
      Just w' -> (w', full)
      Nothing -> (w, True)

-- | The order in which transactions are sent back: the oldest first, and
-- none before those of the list that it spends from. A list that goes in
-- a circle, which no pool can hold, puts the rest at the end, oldest
-- first.
sendOrder :: (Ord i) => [Kept i] -> [i]
sendOrder ks = go ready0 unmet0 []
  where
    -- each transaction with its time and those of the list that it
    -- spends from and that are not in order yet
    byId = Map.fromList [(k.txid, k) | k <- ks]
    unmet0 =
      Map.fromList
        [ (k.txid, (k.time, Set.fromList [p | p <- k.parents, p /= k.txid, Map.member p byId]))
        | k <- Map.elems byId
        ]
    children = Map.fromListWith (<>) [(p, [c]) | (c, (_, ps)) <- Map.toList unmet0, p <- Set.toList ps]
    ready0 = Set.fromList [(t, i) | (i, (t, ps)) <- Map.toList unmet0, Set.null ps]
    go ready unmet acc = case Set.minView ready of
      Nothing -> reverse acc <> map snd (sortOn fst [(t, i) | (i, (t, _)) <- Map.toList unmet])
      Just ((_, i), ready') ->
        let unmet' = Map.delete i unmet
            kids = case Map.lookup i children of
              Just cs -> cs
              Nothing -> []
            (ready'', unmet'') = foldl' (release i) (ready', unmet') kids
         in go ready'' unmet'' (i : acc)
    release i (ready, unmet) c = case Map.lookup c unmet of
      Nothing -> (ready, unmet)
      Just (t, ps) ->
        let ps' = Set.delete i ps
            ready' = if Set.null ps' && not (Set.null ps) then Set.insert (t, c) ready else ready
         in (ready', Map.insert c (t, ps') unmet)

-- | Ask what is wanted and owed, if the subscription is made: a fetch
-- first, then a reading.
--
-- The fetch goes first so that a reading owed because ids did not fit
-- ('drained') goes out as soon as the last of the ids that it waits for
-- are in a fetch, without waiting for the answer. Under steady traffic a
-- fetch is almost always out, and new ids come during each one: a reading
-- that waited for no fetch to be out, or for none to be wanted when an
-- answer comes, could wait for ever, and a node whose mempool is larger
-- than the room would never be mirrored whole. Since the node answers in
-- order, the fetch is answered before the reading, whose listing then
-- counts what it brought as the store's.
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

-- | A reading, if one is owed now, or if some ids did not fit and those
-- that did are all asked for: its listing then gives the next window of
-- what the store lacks, a room of ids, in the node's order.
readIfOwed :: Mirror i -> (Mirror i, [Output i t])
readIfOwed m
  | isJust m.out || isJust m.sending = (m, [])
  | Just w <- m.owed.now = issue w
  | m.owed.drained && Capped.size m.want == 0 = issue Mirroring
  | otherwise = (m, [])
  where
    -- what is owed at the next move stays owed: a reading now may be
    -- made while the node's chain is still not the store's, and then
    -- does none of what the reading at the move is for. Until 2026-12-05
    -- a reading dropped it, and a restoring put off to the move was
    -- never made ('listed')
    issue w =
      let r = Req m.next
          rd = Reading {request = r, why = w, first = Nothing, heard = Capped.empty m.settings.room, spoiled = False}
       in (m {out = Just rd, owed = clear {atMove = m.owed.atMove}, next = m.next + 1}, [Ask (ReadPool r)])

fetchIfWanted :: (Ord i) => Mirror i -> (Mirror i, [Output i t])
fetchIfWanted m
  | isJust m.asked || isJust m.out || isJust m.owed.now || Capped.size m.want == 0 = (m, [])
  | otherwise =
      let (taken, rest) = Capped.takeFirst m.settings.batch m.want
          r = Req m.next
          f = Fetching {fetchReq = r, ids = Capped.fromList m.settings.batch taken}
       in (m {want = rest, asked = Just f, next = m.next + 1}, [Ask (Fetch r (map fst taken))])

-------------------------------------------------------------------------------
-- Reading it
-------------------------------------------------------------------------------

-- | What the machine owes.
owed :: Mirror i -> Owed
owed m = m.owed

-- | Whether the subscription is made.
isLinked :: Mirror i -> Bool
isLinked m = m.linked

-- | The reading out, and why.
reading :: Mirror i -> Maybe (Req, Why)
reading m = (\rd -> (rd.request, rd.why)) <$> m.out

-- | The fetch out, with the ids of it that are still wanted.
fetching :: Mirror i -> Maybe (Req, [i])
fetching m = (\f -> (f.fetchReq, Capped.keys f.ids)) <$> m.asked

-- | The sending back out.
sendingBack :: Mirror i -> Maybe Req
sendingBack m = m.sending

-- | The ids to fetch, in order.
wanted :: Mirror i -> [i]
wanted m = Capped.keys m.want

-- | Whether the machine knows that the store's pool may differ from the
-- node's mempool for more than the time of the requests out: it is not
-- subscribed, it reads, it owes a reading, or a change waits for the next
-- block to be checked.
isDirty :: Mirror i -> Bool
isDirty m =
  not m.linked
    || isJust m.out
    || isJust m.owed.now
    || m.owed.drained
    || isJust m.owed.atMove

-- | Whether the store's pool holds the node's mempool as the last reading
-- showed it: the machine is not dirty, and has not been since everything
-- that the reading named was taken in (fetched, and offered or found gone
-- from the node), and what it sent back was answered. What the node took
-- after the reading is fetched as it comes, and does not make it wait:
-- a node that never stops taking transactions has an id on its way at
-- almost every instant. On Bitcoin Cash Node, short of what the node let
-- go silently since the last reading.
isSynced :: Mirror i -> Bool
isSynced m = m.latched

-- | Whether nothing is on its way at this instant: not dirty, and nothing
-- to fetch, refused, asked for or sent back. Not what 'isSynced' says: a
-- node that never stops taking transactions may never leave such an
-- instant to a store. The model checker shows the difference.
isQuiet :: Mirror i -> Bool
isQuiet m =
  not (isDirty m)
    && Capped.size m.want == 0
    && Capped.size m.refused == 0
    && isNothing m.asked
    && isNothing m.sending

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
    && isNothing m.sending
    && isNothing m.owed.now
    && not m.owed.drained
    && Capped.size m.want == 0

-- | How many ids the machine holds: never more than 'limit'.
held :: Mirror i -> Int
held m =
  Capped.size m.want
    + Capped.size m.refused
    + Capped.size m.inBlock
    + Capped.size m.named
    + inFetch
    + inReading
  where
    inFetch = case m.asked of
      Just f -> Capped.size f.ids
      Nothing -> 0
    inReading = case m.out of
      Just rd -> Capped.size rd.heard
      Nothing -> 0

-- | The requests that the machine waits for.
outstanding :: Mirror i -> [Req]
outstanding m =
  [rd.request | Just rd <- [m.out]]
    <> [f.fetchReq | Just f <- [m.asked]]
    <> [r | Just r <- [m.sending]]

-- | Give the requests new numbers, and the next request the number given:
-- for a model checker, so that two states that differ only in how many
-- requests were made are one. The numbers must keep their order, and the
-- next number must be above them all.
renumber :: (Req -> Req) -> Req -> Mirror i -> Mirror i
renumber f (Req n) m =
  m
    { out = fmap (\rd -> rd {request = f rd.request}) m.out,
      asked = fmap (\a -> a {fetchReq = f a.fetchReq}) m.asked,
      sending = fmap f m.sending,
      next = n
    }
