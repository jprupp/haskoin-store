# The mirror: a store's mempool follows its node's

What the store does so that its mempool is the mempool of the node it
follows, on Bitcoin Core and on Bitcoin Cash Node, what it guarantees on
each, and how that is known. The code is one pure machine,
`Haskoin.Store.Mirror`, and the runner that puts it to work in the store,
`Haskoin.Store.Mirror.Run`. [fleet-mempool.md](fleet-mempool.md) has the pool
that the mirror changes, and [publishing.md](publishing.md) how a store
publishes.

## In short

The node judges every transaction. The store judges none. So the store's
pool should hold exactly what the node's mempool holds: nothing that the
node dropped, and nothing that the node lacks.

An example. The node accepts a transaction T that spends an output of a
transaction U, already in its mempool. The pool must get T. Later the
node evicts U to make room, and T goes with it, since T spends U. The
pool must lose both.

The store learns of changes in two ways:

- **ZeroMQ**, a messaging library. The node publishes a short message for
  each change, as it happens, on a socket the store listens to. The messages of one kind
  form a **topic**, a named stream. Messages can be lost: the
  node drops them when the store reads too slowly, and while the store is
  connecting. Each message carries a number, the **counter**, and a jump
  in the counter shows that some were lost.
- **The RPC.** The store asks the node a question, and the node answers.
  To keep the pool, the store asks two things only: the ids of the
  node's whole mempool (a **reading**), and some transactions by id (a
  **fetch**). (On Bitcoin Cash Node it also reads the double-spend
  proofs, below.)

The store asks only when something happened: a message, a lost message, a
block, a loss of the pool. It never asks on a timer.

The node is the only memory of the mempool. The store keeps nothing of it
but the pool in Redis, which is a mirror. What the node lost in a crash,
the pool loses too, at the next reading. What the pool lost when it
started again, the store reads from the node again. A store that loses
Redis stops, and is started again.

On Bitcoin Core the store is exact. Call the store **at rest** when the
node does nothing more, every message is delivered, every question of
the store is answered, and the store has taken the node's last block. At rest, the
store's pool is the node's mempool, whatever ZeroMQ lost on the way. No
further event is needed for that (guarantee M2, below).

On Bitcoin Cash Node the node never says that a transaction left. So
after each block the store **sweeps** its pool: it reads the node's list
and takes out what the node let go, without holding back anything else.
Between two blocks, the store's pool may still hold what the node evicted
or let expire. That is the only difference, and it lasts until the sweep
that the store's next block causes is answered. In practice it does not
arise: Bitcoin Cash Node replaces no transaction, and between blocks it
drops one only after 336 hours in the mempool or when the mempool grows
past ten times the block size (`CTxMemPool::LimitSize`); every other
removal comes with a block, which the sweep follows.

The pool refuses a transaction that spends from a parent which the pool
lacks; such a transaction is an **orphan**. So
the store puts parents before their children: the node lists its mempool
in that order, and the store fetches in the order of the list.

The machine sees the store's pool as a list of ids, and holds no copy of
it. The lists of ids that it does keep (ids to fetch, ids the pool
refused, and others, in "What it remembers") are each emptied by an
event of their own, so none grows without end.

The store says that its mempool is **in sync** once it has dealt with
everything that its last reading found missing from the pool: fetched it
and put it, or learned that the node no longer has it. That
is all the word promises. A node that never stops taking transactions
always has a few on their way to the store; those are fetched as they
come, and do not undo "in sync" (below, "When the mirror is in sync").

## Words used here

The shared words (store, node, fleet, the pool, the tip, keeper, move of
the tip, by construction, checked, sampled, tested) are in
[README.md](README.md). This page adds:

| Word | What it means here |
| --- | --- |
| **the mirror**, **the machine** | The pure function `step` of `Haskoin.Store.Mirror`, with what it remembers. |
| **pure** | It only computes: it reads no clock, calls no node and writes no Redis. Others carry out what it says. |
| **input**, **output** | What the machine is told (a message, an answer, a move), and what it says to do (ask, put, remove). |
| **the runner** | The code that hands the machine its inputs and carries out its outputs. It decides nothing. |
| **message** | One message of the node's ZeroMQ topic: `sequence` on Bitcoin Core, `hashtx` on Bitcoin Cash Node. |
| **subscription** | The ZeroMQ connection to the node. A new one is the input `Linked`. |
| **linked** | A subscription is made, and the store keeps the pool. The machine asks nothing otherwise. |
| **counter** | The number that the node puts on each message of a topic. A jump means messages were lost. |
| **reading** | Asking the node for the ids of its whole mempool (`ReadPool`), then listing the ids of the store's pool, to compare the two. |
| **sequence number** | Bitcoin Core's count of the changes of its mempool. Not the counter. |
| **fetch** | Asking the node for some transactions by id (`Fetch`). |
| **kept** | What the store's pool holds, at the fleet tip. |
| **put**, **withdrawal** | Adding a transaction to the pool; taking one out, with all that spends from it. |
| **wanted** | Ids that the machine will fetch next. |
| **named** | Ids that the last reading found in the node and not in the pool, not yet taken in. |
| **taken in** | An id is taken in once it was fetched and put (whatever the pool said), found gone by its fetch, or said gone by the node. |
| **owed** | A reading that the machine will ask for: at once, or at the next move of the tip. |
| **dirty** | The machine knows that the pool may be wrong beyond the few transactions on their way, and waits for a reading, now or at the next move, to mend it. |
| **in step** | The machine is linked, in sync, and quiet: nothing is left to fetch, refused or asked for (`isQuiet`). The moment that ends the time of the pool after a block (below). |
| **at rest** | The node does nothing more, every message is delivered, every question is answered, and the fleet tip is the node's tip. |
| **loss behind the keeper** | Transactions that vanish from the pool in Redis without the keeper doing it, as when someone deletes its keys. |
| **lease**, **tenure** | How the keeper holds the keeping, in [keeper.md](keeper.md#words-used-here). |

## What each node says

These facts were read in the sources of the pinned versions, Bitcoin Core
32.1 and Bitcoin Cash Node 29.2.0.

### Bitcoin Core

- The topic `sequence` says `A` when a transaction enters the mempool and
  `R` when it leaves, each with its sequence number. It says `C`
  (connected) and `D` (disconnected) when a block joins or leaves the
  chain, with no sequence number.
- `R` comes for every reason of leaving but one: a transaction that a
  block confirms leaves in silence. It still takes a sequence number, so
  the numbers have gaps after a block (`CTxMemPool::removeUnchecked`).
- `getrawmempool false true` gives the ids and a sequence number, under
  one lock (`MempoolToJSON` in `rpc/mempool.cpp`). The list holds every
  change numbered **below** that number, and none numbered **at** it or
  above.

That boundary is easy to get wrong by one. A change takes its number with
`GetAndIncrementSequence`, which returns `m_sequence_number++`
(`txmempool.h`). The reading returns `pool.GetSequence()`, which is
`m_sequence_number`. So a change that carries the reading's own number
happened after the reading, and is kept. The spec has a named example of
it ("takes a change numbered at the reading's sequence number as newer").

- A block taken back returns its transactions to the mempool with an `A`
  each, after the new chain is connected.
- A replaced transaction leaves with an `R` before the `A` of the one that
  replaces it.
- The sequence number starts at 1 each time the node starts: each start
  makes a new mempool (`m_sequence_number{1}` in `txmempool.h`), and what
  it loads from `mempool.dat` takes numbers as any transaction that it
  accepts (`LoadMempool`, then `AcceptToMemoryPool`). So a number says
  nothing across a restart. A restart closes the node's sockets, which
  ends the subscription, and the machine forgets the reading out with it
  (A5): a listing made before the restart is never placed among the
  messages after it.

### Bitcoin Cash Node

- There is no `sequence` topic, no removal message and no sequence number
  (`zmqnotificationinterface.cpp`).
- `hashtx` fires when a transaction enters the mempool. It fires again for
  every transaction of a block connected or disconnected, the coinbase
  too. Nothing tells these apart.
- An eviction for room and an expiry say nothing.
- `hashds` names a transaction of the mempool that a double-spend proof
  was made against. The transaction stays in the mempool, so the mirror
  does not need it.
- `getrawmempool` lists the ids in the order of entry, which puts each
  transaction after those it spends from (the index `entry_id`).

### Both

- Each message carries a counter per topic. The node drops messages that
  a slow reader leaves, 1000 by default on Bitcoin Core. A jump
  in the counter shows the loss, at the next message. The counter is the
  publisher's, not the subscriber's, so the first message that a new
  subscription hears has no number to follow: what the node published
  while the subscription was being made is lost without a trace
  (`zmqpublishnotifier.cpp`).
- Both nodes send all the topics given one address through one socket
  (`mapPublishNotifiers` in `zmqpublishnotifier.cpp`), so they share
  that limit of a thousand messages waiting for a subscriber, which the
  first topic set up there sets for all. Both publish `hashtx` for every
  transaction of each block that they connect, all at once. A block of
  some thousands of transactions overflows the limit, and messages of
  every topic of that socket are lost, the one the mirror hears too. On
  Bitcoin Core the store therefore does not subscribe to `hashtx`: the
  node sends a subscriber only the topics it subscribed to, so the burst
  never reaches the store's queue, and `sequence`, one message for a
  block, keeps its own. On Bitcoin Cash Node `hashtx` is the mirror's
  topic, and the node has no setting of the limit; its blocks hold a few
  hundred transactions today (December 2026). Measured on regtest, with
  blocks of 3,500, it lost messages at most blocks, even with idle
  processors, and each loss costs a whole reading ("The time of the pool
  after a block", below).
- Both nodes write `mempool.dat`, the file from which a node reloads its
  mempool when it starts, only when they stop cleanly (`init.cpp`). A
  node that crashed starts with the mempool of its last clean stop, or
  none, and the store's pool follows it there.
- Bitcoin Core lists its mempool parents first too
  (`GetSortedScoreWithTopology`).

## The machine

The mirror is a pure machine. `step` takes what the machine remembers and
one input, and gives back what it now remembers and a list of outputs, in
order. It does nothing by itself. The runner, in a store, or a test,
hands it the inputs and carries out the outputs. That is what lets a test
feed it every possible order of inputs.

There is no clock among the inputs, so the machine cannot ask on one:
every question it asks answers an input.

### Inputs

- `Linked`: the subscription is made. What came before is unknown, and the
  node may have restarted.
- `Unlinked`: the subscription ended.
- `Heard`: a message. It is one of `Added id seq` and `Removed id seq`
  (Bitcoin Core's `A` and `R`), `Announced id` (Bitcoin Cash Node), or
  `Other` (a block). It comes with whether messages were lost before it:
  - `Broken`: messages were lost before it, or it could not be read;
  - `First`: it is the first of its topic in the subscription, so its
    counter shows nothing either way;
  - `Unbroken`: none was lost.
- `StoreMoved Forward` or `Back`: the store took a block, or took one
  back. It is said once the move is complete, when the pool is as the
  move left it.
- `PoolLost`: the store's pool was emptied, as when it starts again. The
  node still has its mempool, and a reading takes it again.
- `Listed`, `Fetched`: the answers to the machine's questions, with the
  number of the question.
- `Failed`: a question got no answer.
- `Unread n`: the node answered reading `n`, but the store could not read
  its own side of it, the ids of its pool, because its tip moved
  meanwhile.
- `Dragged ids`: what left the pool with the machine's last `Remove`s
  beyond the ids that they named, that is, what spends from those.
- `Offered id`: what the pool did with an `Add`:
  - `Taken`: it is in the pool;
  - `InBlock`: a block of the store's view already holds it;
  - `NotTaken`: the pool refused it.

`InBlock` happens in two cases. The store may have taken a block after the
node answered for the transaction: the store lags the node's mempool. Or
the store may still hold a block that the node took back: the store leads
the node's chain, and its own take-back of that block, a move of the tip,
will owe a reading that puts the transaction again. Either way the
machine owes nothing, and does not fetch that id again until the store's
tip moves: only a move changes the view, and until then the answer would
be the same.

### Outputs

- `Ask (ReadPool n)`: read the node's ids (with its sequence number on
  Bitcoin Core), then the ids that the store keeps.
- `Ask (Fetch n ids)`: get these transactions from the node's mempool.
- `Add id tx`: put the transaction in the pool.
- `Remove id reason`: take it, and what spends from it, out of the pool,
  and say what left beyond it (`Dragged`). The reason is `LeftNode` (the
  node said it left) or `NotInNode` (a reading did not list it).
- `Resubscribe`: end the subscription, and make it again once the node
  answers.

### What it remembers

| What | What it is for |
| --- | --- |
| **linked** | Whether a subscription is made. Nothing is asked without it. |
| **the reading out** | At most one, a whole reading or a sweep, with the messages heard since it was asked, and whether the subscription's first message came meanwhile. |
| **the fetch out** | At most one, of at most a thousand ids. |
| **wanted** | Ids to fetch, in the order they came. |
| **refused** | Ids the pool refused, to try again. |
| **in a block** | Ids whose put a block of the store's view held, not fetched again until the tip moves. |
| **named** | Ids that the last reading named and that are not taken in yet. |
| **in sync** | Whether the machine has been in sync since it was last dirty. |
| **owed** | Whether a reading is owed at once, whether one is owed at the next move, and whether a sweep is owed. |
| **last sequence number** | Bitcoin Core: the number of the last reading. A change below it is in that reading already. |

The messages heard during a reading are kept so that its answer can be
placed among them: the answer is a picture of one moment, and what was
heard after that moment is laid on top of it.

The machine holds no copy of the store's pool: a reading lists both
sides, as ids. It keeps its lists in plain sets and lists, with no bound
of their own, and each is emptied by an event:

| List | Emptied by |
| --- | --- |
| wanted | the fetch that asks for it |
| the fetch out | its answer, or a failed question |
| refused | the next reading, the next transaction that the pool takes, or the next move |
| in a block | the next move of the store's tip |
| what is heard during a reading | the answer of the reading |
| named | being taken in, or the next reading |

So none holds more than the node's mempool and what the node takes
meanwhile, which the node bounds (`maxmempool`). A lost subscription
empties them all. The only bound of the machine is the size of a fetch,
a thousand ids (`defaultBatch`). It is not there for the machine's
memory: a fetch is one call of the node, whose answer is read whole ("The
fetch", below).

### What it does

1. **A subscription is made.** The machine forgets everything and asks
   for a reading.
2. **A message comes.**
   - `Broken`: a reading is owed at once.
   - `First`: the machine makes sure that a reading made after this
     message comes, at the least cost (below, "The first message of a
     subscription").
   - `Other` (a block) does nothing more than what its counter says.
   - While a reading is out, `Added` and `Removed` are kept with their
     numbers, for its answer.
   - Otherwise, on Bitcoin Core, a change numbered below the last
     reading's number is in that reading already, and is skipped.
     `Added` and `Announced` make the id wanted. `Removed` takes it out
     of the pool at once.
3. **A reading is answered.** The node's mempool now is the list, with
   what was heard since laid on top: for each id, its last change, if
   that change is numbered at or above the list's number. Then:
   - what the node has and the pool lacks is wanted, in the order of the
     list, ahead of what was wanted before and that the list does not
     name; these ids are the named ones, which the machine must take in
     before it is in sync;
   - what the pool holds and the node said was removed leaves;
   - what the pool holds and the node lacks for any other reason leaves,
     but only if the node's chain was the store's while it listed (below,
     "A reading while the node mines"); otherwise nothing is taken out,
     and a reading is owed at the next move;
   - what leaving drags along is wanted again once the withdrawal says
     what it was (`Dragged`), and its fetch says what the node still has;
   - if the first message of the subscription came while the reading was
     out, and the reading may have been made before it, another reading
     is owed.

   A **sweep** is answered differently. It only takes out what the pool
   holds and the node lacks, and only if the node's chain was the store's
   while it listed; otherwise it does nothing, and the next move owes
   another. It wants nothing and names nothing. If the list holds an id
   that the pool lacks and that the machine does not know of (not wanted,
   asked for, refused, named, or in a block of the store's view), or if
   the subscription's first message came while it was out, the machine
   cannot tell what else it lacks, and owes a whole reading at once.
4. **A fetch is answered.** What the node still had is put, in the order
   of the question, so parents first. What it no longer had is left alone:
   a removal or a block says why. It is taken in all the same, since it is
   gone from the node.
5. **The pool refuses a put.** The id is kept, and wanted again when the
   pool takes another transaction or the store's tip moves: those are the
   only two events that can make the pool take it. While it stays
   refused the machine is dirty, and the next move owes a reading; if the
   pool takes it when it is tried again, nothing is owed (below, "What the
   machine could not apply").
6. **A question fails.** The machine is as after `Unlinked`, and says
   `Resubscribe`. The next `Linked` reads.
7. **The store cannot read its side of a reading** (`Unread`). Nothing is
   wrong with the node. The reading is dropped, and owed again at the
   next move (below, "A reading that the store cannot read").
8. **The store's tip moves.** Refused ids are wanted again. Taking a block
   back owes a reading, on both nodes (below, "After a reorganisation").
   A reading owed at the next move becomes a reading owed at once. On
   Bitcoin Cash Node a block taken with nothing else owed owes a sweep.
9. **After every input**, if linked, the machine asks what it can:
   - a fetch of what is wanted, if no fetch is out and no whole reading
     is out or owed at once (a sweep out holds back nothing);
   - then a reading, if one is owed at once and none is out, or else a
     sweep, if one is owed and no reading is out. A whole reading does
     all that a sweep would, and pays for it.

   A reading never waits for a fetch: under steady traffic a fetch is
   nearly always out, and a reading that waited for none to be out would
   never come. A fetch does wait for a reading out or owed at once, so
   that the list puts its ids in order before any of them is put (below,
   "When the mirror is in sync").
10. **Then it says whether it is in sync.** It is in sync if it is not
    dirty, and either it was in sync before or it has taken in all that
    its last reading named.

The writes of the pool never race with a move of the tip. A move of the
fleet's tip, and the machine's puts and removals, are all writes of the
keeper, made one after the other under one lock (`memberWriting` of
`Haskoin.Store.Fleet.Member`). A put or a removal waits for a move under
way, and nothing refuses it.

### Where the machine stands

The figure shows the five places where the machine can stand, and the
inputs that move it from one to another (BCHN is Bitcoin Cash Node).
Unlinked, Reading and WaitingForMove are **dirty**: the machine knows that
the pool may differ from the node's mempool.

```mermaid
stateDiagram-v2
    direction TB
    [*] --> Unlinked
    Unlinked --> Reading: Linked
    Reading --> TakingIn: answered, names ids the pool lacks
    Reading --> InSync: answered, names nothing
    TakingIn --> InSync: the last named id is taken in
    TakingIn --> Reading: lost message, pool lost, block taken back
    InSync --> Reading: lost message, pool lost, block taken back
    InSync --> InSync: block on BCHN, which owes a sweep
    TakingIn --> WaitingForMove: a put refused
    InSync --> WaitingForMove: a put refused
    WaitingForMove --> TakingIn: the refused put taken when tried again
    Reading --> WaitingForMove: not on the tip and the node lacks some of the pool, or Unread
    WaitingForMove --> Reading: the store's tip moves
    note right of Unlinked
        Unlinked, a failed question, or
        the store no longer keeps:
        back to Unlinked from any place
    end note
```

- **Unlinked**: no subscription, or the store does not keep the pool. It
  asks nothing.
- **Reading**: a reading is out, or owed at once.
- **WaitingForMove**: something waits for the next move of the tip: a
  refused put that is still refused, a reading that could not take out what it should, or a
  reading that the store could not read (`Unread`). A
  reading made while the node's best block is the store's tip ends this
  wait too (below, "What the machine could not apply").
- **TakingIn**: not dirty, and some ids that the last reading named are
  not taken in yet.
- **InSync**: not dirty, and everything that the last reading named was
  taken in. New ids that the node takes are fetched as they come, and the
  machine stays here.

Two dirty places can hold at once: a reading can be out while a refused
put waits for the move. The figure draws one place at a time, for
clarity; the machine is then in both.

A sweep is not a place of its own: it makes nothing dirty, so the store
stays in sync across a block on Bitcoin Cash Node, as on Bitcoin Core,
while the sweep runs. In the code,
dirty is `isDirty`, and in sync is `isSynced`.

### When the mirror is in sync

The store says that its mempool is in sync (`synced` of the check
`mempool` of `/health`) once everything that its last reading named is
taken in. The reading names what the node listed and the store lacked,
with what was heard during the reading laid on top. An id is taken in
when it was fetched and put in the pool, whatever the pool answered
(taken, in a block of the store's view, or refused), or when the fetch
found it gone from the node, or when the node said that it left. From
then on the store holds the node's mempool as that reading showed it.
What the node takes after that is fetched as it comes, and leaves the
mirror in sync. Whatever makes the machine dirty (a lost message, a
reading owed or out, something that waits for the next block) ends it,
until the next reading is taken in.

This is not the rule of an idle moment. A rule that waited for an
instant with nothing to fetch, nothing refused and no fetch out
(`isQuiet`) would not do. A node that takes transactions without a pause,
some sixty a second, leaves a fetch out at almost every instant, so a
store could wait tens of seconds for that instant, or for ever. The
model shows it (below, "Unceasing traffic").

The cases that the rule has to think about:

- **An id that waits for its parent, and the parent is in the same
  reading.** The node lists its mempool parents first, and the machine
  wants the ids of the list in that order, ahead of what came during the
  reading. No fetch goes out while a reading is out or owed at once. So
  the parent is put before the child, in the same fetch or an earlier
  one, and the pool takes both.
- **An id whose parent is not in the reading.** If the parent is in the
  store's pool, the child is taken. Otherwise the parent is confirmed in
  a block that the store has not taken, or the pool lost it without a
  word, and the pool refuses the child. The refusal keeps the mirror
  dirty until the store's next move, which puts the child again and reads
  the mempool again (below, "What the machine could not apply").
- **Ids heard during the reading.** On Bitcoin Core, what was added at
  or after the list's number is part of what the reading shows, and is
  named. On Bitcoin Cash Node, an id announced during the reading is
  named if the list holds it. Otherwise it came after the list and is
  fetched as it comes, like anything after the reading.
- **An id that leaves the node after the list, and comes back.** On
  Bitcoin Core its `R`, numbered at or above the list's number, takes it
  out of what the reading names, and its new `A` wants it as an arrival
  after the reading. Until that `A` is heard, the store says that it is
  in sync without it, as it does for anything that the node takes after
  the reading.
- **A reading that only removes.** It names nothing to fetch, and the
  mirror is in sync once it is taken.
- **Bitcoin Cash Node's silent removals.** What the node let go silently
  since the last reading may still be in the store's pool (below, "How
  far Bitcoin Cash Node can differ"). An id named and then let go is
  found gone by its fetch, and is taken in.

`isSynced` is the rule that the store uses; `isQuiet` is the rule of an
idle moment, which the model uses to show that it fails, and which the
store uses only to time the pool after a block (below, "The time of the
pool after a block").

A third test, `isIdle`, is for the tests of the store. It says that the
machine waits on nothing of its own: it is linked, no question is out, no
reading is owed at once, and nothing is left to fetch. The machine has no
clock, so an idle machine changes the pool again only when the node or
the store's tip gives it a new input. A test against a real node reads
it, with the queues of the store's thread, through `runnerRest`. A keeper
whose mirror is idle at the node's best block, with the same pool as the
node, has the node's mempool for as long as the node does nothing. So the
test can check it at once, with no wait to see that nothing changes
(`converges` of `Haskoin.Store.MempoolSpec`).

## What is guaranteed

Each guarantee is stated, then how it is known. "At rest" is defined
above: the node does nothing more, every message is delivered, every
question is answered, and the fleet tip is the node's tip ("Which tip the
guarantees speak of", below). "Checked" means that a model ran the real
machine through every order of events of small examples, called
**worlds**, each a node, a store and a short script of what happens to
them ("How it is known", below).

- **M1. The machine never asks on a clock.** Every question answers an
  input.
  *How it is known:* by construction: `Input` holds no time. Sampled:
  from any state that random inputs reach, answering its questions from
  a quiet node ends them within 20 answers. Checked: no world has a cycle
  of questions.
- **M2. Bitcoin Core: at rest, the store's pool is the node's mempool.**
  This holds after a crash of the node too, which restarts with the
  mempool of its last clean stop, or none: the pool loses what the node
  lost. One case needs care, and one is left
  out:
  - *A refused put.* If the pool refused a put, and does not take it
    when it is tried again, the store is not at rest until its next move
    of the tip, which tries the put again and reads the mempool again.
    Until that move the pool can lack the refused transaction ("What the
    machine could not apply").
  - *A loss behind the keeper is left out.* Say someone deletes the
    keys of U from Redis. Nothing tells the machine of it, and M2 does
    not promise U back on its own. The pool lacks U for as long as
    nothing touches U: no reading, and no put of U or of a transaction
    that spends from U. The first such event brings U back. For example,
    the node takes T, which spends U; the pool refuses T, since it lacks
    U; that refusal owes a reading at the next move of the tip; and that
    reading finds U missing and puts it.

  *How it is known:* checked, in every order of events of the small
  worlds. Sampled, in random scripts of a larger world.
- **M3. Bitcoin Cash Node: at rest, the store's pool holds the whole
  mempool, and maybe a little more, until the next block.** It holds
  every transaction of the node's mempool, short of a loss behind the
  keeper as in M2. What else it may hold, the node let go silently after
  the store's last block and after the last reading was asked for:
  - a transaction evicted to make room;
  - a transaction that expired;
  - a transaction that a block took out (a conflict with the block, or a
    child of a transaction that a reorganisation did not bring back),
    when the node took that block back before the store took it.

  These leave at the sweep that the store's next block causes.
  *How it is known:* checked and sampled as M2.
- **M4. The node is the only memory of the mempool.** After a crash of
  the node, what the node lost leaves the pool, at the next reading.
  *How it is known:* checked (the worlds with a crash).
- **M5. A pool that starts again is filled again from the node.**
  *How it is known:* checked (the worlds with the pool started again).
  After a restart of the store, the pool is mirrored again: tested
  against Bitcoin Core (`MirrorNodeSpec`, a store started again after
  transactions and a block that it could not hear of). A loss of Redis
  ends the store, which is started again.
- **M6. A lost message is repaired at the next message of the topic.**
  That next message shows the loss: its counter jumps, or it is the first
  of the subscription, after which a reading comes. No loss stays unseen
  once a later message comes, on either node, the losses of a new
  subscription included. On Bitcoin Cash Node it is also repaired at the
  store's next block: its sweep finds what the pool lacks, and owes a
  whole reading. A loss of the
  last message of a topic stays unseen until a later message comes (see
  the end of "What is assumed").
  *How it is known:* checked. The model loses messages. It gives the
  first message that each subscription delivers as `First`, whatever was
  lost before it, in every world, so in every world with a loss, a loss
  before the first message is among the orders gone through. And it lets
  the node mine one more block when the loss was the last message.
  Tested against both nodes: a proxy drops the first message of the
  session, then a later one.

### What a reading costs

A reading brings two lists into the store at once: the node's ids, and
the ids of the pool. The store reads the pool's ids in calls of ten
thousand ids each (`poolIds` of `Haskoin.Store.Fleet.Redis`, the mode
`after` of `read.lua`), all at the version of the pool that the first
call took, and reads no record of a transaction: Redis serves the other
stores between two calls. At 100,000 transactions that is eleven calls,
which bring 3.2 MB of ids of 32 bytes.

What a reading costs the node, in the pinned sources:

- Bitcoin Core (`MempoolToJSON` in `src/rpc/mempool.cpp`): under the
  mempool's lock, `entryAll` sorts every entry by the transaction graph's
  order (`GetSortedScoreWithTopology` in `src/txmempool.cpp`), N log N
  comparisons, and the hex id of each is put in the answer while the lock
  is held. At 300,000 transactions the answer is about 20 MB of JSON.
- Bitcoin Cash Node (`MempoolToJSON` in `src/rpc/blockchain.cpp`):
  `queryHashes` copies the ids in the order of entry under the lock, with
  no sort, and the hex strings are made after the lock is released.

Measured with the bench `pool-block` (below, "The time of the pool after
a block"), on four processors, at 76,000 to 96,000 transactions: the
node's list took 120 to 620 ms on either node, and the pool's ids 180 to
400 ms, about ten calls of 20 to 40 ms. On Bitcoin mainnet, with about
85,000 transactions, the slow log of Valkey showed those ten calls of the
pool's ids in the second after every block, while the mirror still read
the whole mempool at most blocks: 8 to 12 calls of 23 to 60 ms each,
which held Valkey's one thread for 0.3 to 0.5 s while the requests of the
clients waited, and nothing else over 10 ms. A block no longer causes a
reading on Bitcoin Core, and its sweep on Bitcoin Cash Node reads the
same ids but holds back nothing of the mirror; it still holds Valkey for
as long.

### The first message of a subscription

The counter of the first message of a topic in a subscription can bear any
number. Messages lost before it, while the subscription was being made,
show in no counter. From that message on, every loss shows. So one reading
made after the first message sees whatever was lost before it, and the
machine makes sure that one comes (`firstHeard`). It decides by where the
first message falls, correctness first:

- **A reading owed and not asked yet** (owed at once, or owed once the
  wanted ids are asked for): it is asked after the message, which the
  machine heard first, and the node answers it after publishing the
  message. Nothing more.
- **A reading out**: it may have been made at the node before or after the
  message. On Bitcoin Core its answer says which: a message numbered `s`,
  and a reading numbered `q`, the number of the next change; `s <= q`
  means that every change before the message is in the list. Otherwise,
  and for a block (`C`, `D`, which carry no number), and always on Bitcoin
  Cash Node, a reading is owed when the answer comes.
- **No reading out or owed**: the last reading came before the message. On
  Bitcoin Core, if `s <= q` for that reading, no change came between them,
  and nothing can have been lost. Otherwise, and always on Bitcoin Cash
  Node, a reading is owed.

The machine is linked a moment after its subscription in the store (once
the store keeps the pool and has the node's tip): a first message heard
before that is seen by the first reading of the link, and the runner
forgets it.

*The cost.* At most one reading more for each subscription, which comes
when the store starts, after the node restarts, after a failed call, or
after a ZeroMQ connection breaks: rare events. On Bitcoin Core it is
usually none: the first reading comes first, and the first `A` or `R`
after it carries its number exactly when no change came between, as on a
quiet node; a block between them takes numbers in silence and costs the
one reading. On Bitcoin Cash Node it is always one, at the first `hashtx`.
A reading costs what "What a reading costs" says above: on
Bitcoin Core a sort of the mempool under its lock, on Bitcoin Cash Node a
copy of the ids.

### How far Bitcoin Cash Node can differ, and for how long

The store's pool can hold transactions that the node no longer has. Each
of them was evicted for room or expired by the node, or spends from one
that was, and that happened after the store's last block. Or a block took
it out, as conflicting with the block or as spending from a transaction
that did not come back when the block was taken back, and the node took
that block back before the store took it: the store made no move that
took it out, and the node said nothing (`removeConflicts` in
`txmempool.cpp` takes it out, and its ZeroMQ has no message for a
removal). Nothing else differs at rest.

The difference ends when the sweep that the store's next block causes
is answered. Expiry takes 336 hours by default (`DEFAULT_MEMPOOL_EXPIRY`).
Eviction happens only when the mempool is full, which on Bitcoin Cash
Node, whose default mempool is ten times the largest block
(`DEFAULT_MAX_MEMPOOL_SIZE_PER_MB`), is rare. So in practice the
difference is the few transactions that a full mempool evicted since the
last block.

The store's own block is the trigger, not the node's `hashblock`: at that
moment the store has the node's tip, so the sweep compares the two at
the same block.

### After a reorganisation

When the store takes a block back, the move of the fleet's tip over it
takes out of the pool what spends from the transactions of the abandoned
blocks that the new ones do not confirm, with all that spends from it, and
empties the xpub cache (`changeOfWay` of `Haskoin.Store.Fleet.Member`,
`Reorganising` of `Haskoin.Store.Fleet.Pool.Decide`;
[fleet-mempool.md](fleet-mempool.md), "When the tip moves"). The rest of
the pool stays, and requests go on. The node takes the block's
transactions back into its mempool, but not all: Bitcoin Core keeps out a spend of a coinbase that is no longer
mature, and both nodes keep out one whose input the new branch spends.
What the node says of them it says when it reorganises, before the
store's move: Bitcoin Core an `A` and an `R`, Bitcoin Cash Node nothing
that says which. At that moment those transactions are still confirmed
for the store. So the reading that the move back owes, taken once the
move is complete, is what puts back the transactions of the abandoned
blocks and the children that the move took out with them. *How it is
known:* checked: the store of the model does what `changeOfWay` says, and
M2 and M3 hold in every order of events of its worlds of a block taken
back, with a payment beside it that the move keeps ("How it is known",
below).

**What `/health` says meanwhile.** The pool lacks what the move took
out until that reading is taken in, and every store says so: `restoring`
of the check `mempool` (below, "What the stores tell `/health`"). The
move counts itself in Redis (`fleet:reorganisations`), in the decision
that takes the transactions out. Before the keeper asks its node for a
whole reading, it notes that count. When the machine takes that reading
in and is in sync, the keeper writes the count it noted as restored
(`fleet:restored`, under its tenure, never lowered), before it shows
`synced`. A store is `restoring` while the first count is above the
second. A restart of the pool works the same way, with `fleet:restarts`
and `fleet:refilled`, and makes the check `fleet` say `rebuilding`.

Every store reads the four counts from Redis each time `/health`
answers, in one `MGET`: one round trip, well under a millisecond on the
same machine. A store does not wait for its next turn to learn of a
move: the shared pool is short from the step that moved the tip, and so
is the answer of every store, keeper or not. A Redis that cannot be read
makes both flags `true`. A client that must not miss a transaction
should check `/health` both before and after it reads the pool: a move
can come between the check and the read.

Why that is exact: the count is noted before the node is asked, and the
node reorganised before the store moved, so a reading noted with count
`n` was made after every move up to `n` and names everything that the
node took back. The machine is in sync only once the last whole reading
it asked was taken in (a reading lost, `Unread`, or a machine started
afresh leaves it dirty until a newer one is), and a sweep of Bitcoin
Cash Node is not a whole reading and notes nothing. So:

- A second reorganisation during the reading counts again; the reading
  noted the lower count, and the next reading, which the second move
  owes, restores the higher one.
- A reading that takes nothing out because the node was off the store's
  tip leaves the machine owing a reading, so not in sync, and restores
  nothing until a reading on the tip is taken in.
- A pool lost meanwhile is emptied and filled again: `rebuilding` says
  so, and the first reading of the refill was made after the move, so
  it restores the count too.
- A store started again, or a new keeper, reads the counts from Redis:
  nothing is lost.
- A Redis that lost its data lost the counts, the pool and the tenure.
  No keeper writes there until one takes the keeping anew, and that
  drops the counts it noted before. `fleet:refilled` is then absent,
  and `rebuilding` is `true` from the loss until a keeper fills the pool
  again.

`sayRestoredBy` of `Haskoin.Store.Mirror.Run` holds the proof.

**How long the pool lacks them.** Measured on 2026-12-07 on the release
build, with one store on a regtest node of about 100,000 transactions
(24 cores, load 0.5 to 2.3 from other work), three runs on each node. The
node mined chosen transactions of its mempool, parents of others, in
three blocks, then took the three back and mined four empty ones. The
store moved the fleet tip once over the reorganisation (Bitcoin Cash Node
twice, as it walked), and a thread read the whole mempool and `/health`
from the store all along:

| | Bitcoin Core | Bitcoin Cash Node |
| --- | --- | --- |
| mempool | 100,573 | 100,667 |
| parents in the three blocks | 600 | 3 |
| what left at the move (their descendants) | 763 | 736 |
| what came back, each as an event of the stream | 1,363 | 739 |
| the last back, after the move | 3.2, 6.6 and 6.9 s | 4.5, 5.5 and 5.6 s |
| reads of the whole mempool meanwhile | 20 to 28, all answered | 36 to 38, all answered |
| one read of the whole mempool | 0.30 s median, 0.74 s at most | 0.30 s median, 0.69 s at most |

So a client sees each of those descendants leave and enter again (two
events each), and each parent enter, within seven seconds, and nothing
else of the pool changes; the move itself is one step.

**A refill** reads the whole mempool of the node into an empty pool:
after a restart of the pool, and after a Redis that lost its data. It is
three things:

1. **The listing**: the node's mempool, read once (`getrawmempool`).
2. **The fetch**: the transactions, a thousand at a time, by the worker
   of the mirror, in four parts at once, each on its own connection to
   the node: `getmempoolentry` of each id of the part in one batch of
   calls, then `getrawtransaction` of each that the mempool has, the
   bytes alone (`fetchTxs` of `Haskoin.Store.Mirror.Node`, and below,
   "The fetch").
3. **The puts**: what a fetch brought, put in the pool in batches of
   200, each one native transaction of Redis (`memberPut`, `writeAll` of
   `Haskoin.Store.Fleet.Pool.Write`; [fleet-mempool.md](fleet-mempool.md),
   "Getting in: the put"): about 70 ms for a thousand on the bench of the
   pool.

The fetch of the next thousand is sent before the puts of these begin,
so the worker fetches while the pool takes them; each waits for the
other only when it is the faster. On a bed of 100,000 transactions over
TCP, on Bitcoin Core, a refill took 13.8 s (three runs, 2026-12-07): most
of it is the puts and the listing, not the fetch.

**The fetch.** Measured alone, on the release build, by the store's own
`fetchTxs` against regtest nodes holding 115,000 transactions, fetched a
thousand at a time as the worker does, through TCP on the same machine
(24 cores, load about 3 from other suites), two runs each, per 100,000
transactions:

| Fetch | Bitcoin Core 32.1 | Bitcoin Cash Node 29.2 |
| --- | --- | --- |
| one batch of both calls, verbose, one connection | 14.0 to 16.3 s | 5.5 to 7.5 s |
| entries then bytes, one connection | 8.7 s | 3.1 s |
| entries then bytes, four connections (the store's way) | 3.7 s | 1.3 to 1.5 s |
| entries then bytes, eight connections | 3.1 to 3.6 s | 1.1 to 1.3 s |

Why the fetch is made this way:

- **Several connections.** Each node runs the calls of one batch one
  after the other on one of its 16 threads of the RPC: one connection
  kept one thread busy. Four connections take most of what eight do, and
  eight do not get through a relay of a Unix socket made by `socat`, as
  the nodes of the tests have: it keeps room for
  five connections not yet taken, and resets connections with 8 or 16
  parts at once (the fetch test of `NodeAxiomsSpec`, on both nodes). On a
  TCP bed of 100,000 transactions eight connections refilled the pool in
  13.5 s against 13.8 s with four (three runs each, Bitcoin Core): the
  fetch is a small part of the refill, so `fetchConnections` is four. The mirror
  holds four of the node's threads at most, for a part's time, tens of
  milliseconds; the follower, `/health` and the publication of
  transactions have the twelve others, and a call that finds all busy
  waits in the node's queue for a part, not for the fetch.
- **The bytes alone.** The verbose `getrawtransaction ID true` would be
  asked only for its `blockhash`, which tells a transaction of a block on
  a node with `-txindex`; `getmempoolentry` says that the transaction is
  in the mempool instead. The verbose answer costs the node nearly twice as much (111
  microseconds against 63 on Bitcoin Core), and the store more to read.
- **The entries first, then the bytes of what they found.** Bitcoin Cash
  Node answers `getrawtransaction` of a transaction that a block has just
  confirmed: without `-txindex`, it finds the transaction's coins and
  reads the whole block from its disk, under its main lock
  (`GetTransaction` of `src/validation.cpp`). It announces every
  transaction of a block on `hashtx`, so the mirror fetches each of them
  after every block. One batch of both calls pays a read of the block for
  each: a thousand transactions of a block of 4.7 MB took 17.8 s that
  way, against 0.013 s with the entries first, which asks the bytes of
  none of them. Bitcoin Core never reads a block it is not named (0.084 s
  against 0.025 s). What this way still pays is a block that the node connects between the two
  batches of a part, a window of milliseconds: a read for each
  transaction of that block that the first batch found. The second round
  costs less than it saves: on one connection, entries then bytes took
  little more than half the time of the batch of both calls.
  Tested in `Haskoin.Store.NodeAxiomsSpec` on both nodes: a relay of the
  node's RPC holds the fetch until the node has mined a block of what it
  asks for, and counts no `getrawtransaction` that reaches the node.

### What the machine could not apply

The rule: what the machine could not apply to the pool, and still cannot
when it tries again, owes one reading at the next move of the store's
tip, however many refusals came before it.

What the machine cannot apply is a put that the pool did not take. That
happens in three cases:

- the transaction is an **orphan**: it spends an output that the store
  finds neither in the pool nor in its view at the tip;
- the store no longer keeps the pool;
- the store has no view of the tip.

In the last two the store puts nothing. Nothing else refuses a put or a
removal.

- **Why.** A put that the pool refuses is a transaction that the node
  holds and the pool lacks: a difference that the machine sees itself.
  Usually the store is merely a block behind: T spends an output of U, U
  was confirmed in block 101, and the store is still at block 100. The
  put of T is tried again at the move to block 101, and taken. (The
  model's world "a block of what the node never had" fails without that
  try.) But if the pool lost U, as when its keys are deleted from Redis
  behind the keeper, T would be refused at every block for ever, and the
  pool would hold fewer transactions than the node, which neither node's
  guarantee allows. The reading lists U as lacking, and takes it, and
  then T.
- **Not at once.** A reading at the refusal would be wasted when the
  store is a block behind, which is the ordinary case: the put would be
  refused again. The next move is the import of that very block, a moment
  later.
- **Nothing owed for what the next try takes.** A refused id is tried
  again whenever the pool takes another transaction. If the pool takes it
  then, nothing was missing, and nothing is owed: the mirror is in step
  again without waiting for a block. This is the common case on Bitcoin
  Cash Node after a lost message, measured on regtest with the bench
  `pool-block`: one fetch held children before their parents (the
  parents were at places 8 to 11 of a fetch of 15, the children before
  them), the children were refused, and taken when tried again a moment
  later. Until 2026-12-07 every refusal owed the reading at the next move
  all the same, and kept the mirror dirty until then: the pool was in step
  again only at the next block, 10 to 130 seconds later in the bench, a
  whole block interval on a real chain. While an id stays refused, the
  mirror is dirty, and a refused id that the last reading named stays
  named, so that the mirror is not in sync until it is taken.
- **The bound.** The pool can lack a transaction so refused until the
  store's next move: within a second when it was a block behind; until
  the next block when the pool lost what it spends. A transaction refused
  for a parent that comes a moment later is taken when the parent is.
- **Settled by a reading on the tip.** A reading made while the node's
  best block is the store's tip (`onTip`), after the refusal, is the
  reading that the move would owe: it lists what the pool lacks and takes
  it, and the debt ends there. Kept owed, the debt would wait for a move
  that may not come. A reorganisation of Bitcoin Cash Node that finds no
  block takes a parent out of the pool while a child is on its way; the
  pool refuses the child for the parent that it lost, the move's own
  reading takes both, and the mirror would still say that it is not in
  sync, until the next block. Tested in
  `Haskoin.Store.MirrorSpec` ("a refusal of the pool after a move back"),
  and the model fails any world that comes to rest with the machine
  still dirty.
- **The cost.** One reading at each block during whose import something
  was refused, on both nodes. None was refused in the measures of "The
  time of the pool after a block", below. A reading is `getrawmempool false
  true`, every id of the node's mempool, about 70 bytes each in JSON
  (some megabytes for a full mempool of mainnet), and the ids of the
  store's pool.

### A reading that the store cannot read

A reading sets the node's ids against what the store keeps: the pool at
the fleet tip, read when the answer comes. If the fleet
tip moves during that read, the pool's read stops (`TipMoved` of
`Haskoin.Store.Fleet.Redis`), and the machine hears `Unread`: it drops
the reading, and owes one for the same reason at the next move of the
tip, which the moving tip brings. The subscription stays.

- **Why not a failure.** A failure ends the subscription, which is for
  a node that does not answer. Nothing is wrong with the node here, and
  a new subscription would cost a reading at once, which a tip that
  keeps moving would make again and again.
- **Why at the move.** The tip moved, so a move comes, and a reading
  made before it would list the store at a tip that is no longer the
  fleet's. A store whose member stopped taking turns, as when its health
  checks fail, can keep reading a tip that another store moved: each
  read would fail again, and a reading at once would ask the node for its
  whole mempool in a loop.
- **The model.** The disturbance "the store's tip moves while it reads
  its pool" (`TipMoves`), only when a move is due.

### What a store behind its node sees, on Bitcoin Core

The store takes a block a moment after the node. Meanwhile a transaction
that the block confirmed is still in the store's pool and no longer in
the node's mempool. That is correct, not a difference: taking the block
takes it out. M2 is stated at rest, with the store at the node's tip.

Two effects of the gap are repaired where they happen, with no wait for a
later block:

- A reading taken while the store is behind does not list what the node
  confirmed. Such a reading takes nothing out (next section).
- What leaves the store drags along what spends from it, which the node
  may still have. The withdrawal says what that was, and it is wanted
  again at once (`Dragged`).
- The pool refuses a transaction that spends from a block that the store
  has not taken. It is tried again when the store's tip moves, and the
  refusal owes a reading at that move.

### A reading while the node mines

A list of the node's mempool says that a transaction is absent. Absent
means dropped only if the node's chain was the store's when the list was
taken. If the node was ahead, absent may mean confirmed in a block that
the store has not taken yet. Taking such a transaction out would tell
the clients of `/events` that it left the mempool, when the next block
confirms it, and the store would answer 404 for it until that block
came. On Bitcoin Cash Node a reading asked at one move can be listed
after the node mined the next block.

So the runner reads the node's best block just before and just after
the list, in the same batch of calls, which both nodes run one after
the other in their order (`readPool` of `Haskoin.Store.Mirror.Node`).
The listing is at the tip (`onTip` of `Listing`) when both are the
fleet tip that the machine was last told of. A reading that is not at
the tip:

- takes nothing out for what the node lacks;
- still takes out what the node said it removed (`R` of Bitcoin Core,
  which is never for a block);
- still wants what the node has and the pool lacks: a transaction of the
  node's mempool is not confirmed;
- owes a reading of the same kind at the next move of the store's tip.

The cost is that reading at the next move: one more listing of the
mempool for each reading that came while the node and the store were
apart, which, at the tip of the chain, is a block of difference for a
moment.

## In the store

`Haskoin.Store.Mirror.Run` runs the machine in a store that follows a node
(by its RPC and its ZeroMQ sockets), and `Haskoin.Store.Mirror.Node` makes its
calls. The runner decides nothing; it only turns what happens into inputs,
and outputs into actions.

### Who mirrors

The pool is one, in Redis, and one store writes it: the keeper. Only the
keeper runs the machine, and the pool it writes is its own node's
mempool. Every other store follows its node's blocks only. How the fleet
chooses the keeper, and how long the pool can go without one, is in
[keeper.md](keeper.md#one-stores-turn). Each write of the machine names
the keeper's **tenure**, its current spell of keeping, and writes nothing
if another store keeps now ([keeper.md](keeper.md#words-used-here), "fence").

A store that takes the keeping links its machine, which reads its node's
mempool at once, and so repairs the pool that the last keeper left by
the difference with its own node's mempool.

### What feeds the machine

| Input | From |
| --- | --- |
| `Linked` | the store keeps, its link has subscribed, and it has had the node's best block once since it started |
| `Unlinked` | the session ended, or the store no longer keeps |
| `Heard` | `sequence` on Bitcoin Core, `hashtx` on Bitcoin Cash Node (`HeardFirst` of `Haskoin.Store.Node.Link` for `First`) |
| `StoreMoved` | the fleet tip moved; `Back` when the move abandoned blocks or did not know its way (see below) |
| `PoolLost` | the member counted a refill: the pool started again |
| `Listed`, `Fetched`, `Failed` | the worker that makes the machine's calls, one at a time, in order (A2) |
| `Unread` | an answer to a reading whose side of the store the moving fleet tip stopped (`TipMoved`) |
| `Offered` | whether the pool took an `Add` |
| `Dragged` | what the withdrawals of a run of `Remove`s took out beyond the ids removed |

A move whose way abandoned blocks takes out of the pool what spends
from them. A move whose way is not known empties the pool. Both are
`Back` to the machine, since both owe a reading.

The machine is linked only once the store has had the node's best block.
Before that, while the store takes the node's chain, the pool is at a tip
far below the node's mempool and could place almost none of it, and each
move of the tip would fetch it all again.

### What it carries out

- `Ask`: the worker calls `getrawmempool` (with `false true` on Bitcoin
  Core), or, for a fetch, cuts the ids in four parts that go to the node
  at once, each on its own connection: `getmempoolentry` of each id in
  one batch, then `getrawtransaction` (the bytes alone) of each id that
  the node has in its mempool (`fetchTxs` of
  `Haskoin.Store.Mirror.Node`, above, "The fetch"). A
  call that fails is `Failed`.
- `Resubscribe`: the session of the link ends, and the link makes another.
- `Add`: a put into the pool, with nothing judged (`memberPut`). The
  transaction carries the time at which the node took it into its
  mempool (below, "The time of a transaction of the pool"). Adds that
  follow one another go in one call, in batches of 200. A fetch that the
  machine asks for right after them is sent first, so that the node
  works while the pool writes.
- What the put says (`PutResult`), and what the machine hears:

  | The put says | The machine hears | Meaning |
  | --- | --- | --- |
  | `Pooled` | `Taken` | it is in the pool |
  | `InBlock` | `InBlock` | a block of the store's view has it; nothing enters the pool, nothing is owed |
  | `Orphaned`, `Coinbase`, `Again` | `NotTaken` | refused |

- `Remove`: a withdrawal from the pool, with what spends from it
  (`memberWithdraw`). A move under way makes it wait, and never refuses
  it. A store that no longer keeps takes nothing out, and its machine is
  unlinked at the next turn.
- Removals that follow one another, as a reading says them, are taken out
  a thousand to a write. Each write goes in batches of the pool's size,
  one version of the pool each, as the adds do. A change of keeper
  between two nodes of wholly different mempools of 100,000 takes 17 to
  18 seconds so, and readers see about 1,000 versions on the way. One
  write for each removal took 75 to 143 seconds, and showed some 93,000.
- What the withdrawals took out beyond the ids removed, what spent from
  them, is told to the machine (`Dragged`), which fetches it again. The
  node lets a transaction go with all that spends from it, so the node
  usually lacks those too, and the fetch finds nothing; it is there for
  a removal made on a view of the node that is out of date, and costs
  one call.

The store keeps nothing of the pool in its own database.

### The store's pool, as the machine sees it

A reading lists what the store keeps: the ids of the pool at the fleet
tip (`kept`), and nothing else of it ("What a reading costs", above).
What leaves takes what spends from it along, and the withdrawal says
what that was, so the machine needs no parents. A store that takes the
keeping lists the pool that the last keeper left.

### Which tip the guarantees speak of

The pool in Redis is at the fleet tip, the newest block that every live
store took. So M2 and M3 speak of the fleet tip: "at rest" means also that the
fleet tip is the node's tip.

The keeper's node, and the keeper's own database, can be a block ahead of
the fleet tip while another store has not taken that block. Then:

- A reading leaves out of `kept` what the keeper's database has in a block,
  so a transaction that the node confirmed is not taken for one that the
  node dropped. The pool keeps it, as it must at its tip, until the fleet
  tip moves to that block and takes it out.
- A fetch that finds nothing, because a block confirmed the transaction
  after the node announced it, puts nothing, even while the fleet tip is
  behind that block. The pool lacks the transaction until the fleet tip
  moves to the block, which confirms it: the same difference as for a
  transaction that the node took and confirmed while the stores were
  apart, gone at rest, when the fleet tip is the node's.

So the pool does not drop early a transaction that the keeper has in a
block, and holds nothing that the node did not have in its mempool.

### The time of a transaction of the pool

The rule: a transaction carries the node's time. Only the mirror puts a
transaction into the pool: a move of the tip that abandons blocks takes
out, and puts nothing back.

A transaction of the pool has the time at which the node took it into its
mempool: `time` of `getmempoolentry`, asked in the same batch as the
transaction itself, so it costs no call more (`fetchTxs` of
`Haskoin.Store.Mirror.Node`). A transaction that the node says is not in
its mempool, by either call, is not put. The time is the node's in
both nodes, in seconds: the time of its entry (`CTxMemPoolEntry`), kept
across a restart in `mempool.dat`. So every store, and every fleet, that
follows a node gives the same time, which orders the pool's lists and is
`block.mempool` of the answers.

A transaction that a reorganisation gives back to the node's mempool
comes into the pool through the reading that the move owes, with the
time that the node gave it (Bitcoin Core the time of its return,
`MaybeUpdateMempoolForReorg`; Bitcoin Cash Node the same for the
transactions of the blocks, and their old time for those of the mempool,
`updateMempoolForReorg`).

The store's clock is still used for that, and for `/health`: the age of the newest
transaction of the pool and of the best block, against the store's clock.

### What the stores tell `/health`

The keeper says how its mirror stands, and writes it to Redis
(`fleet:says`, `KeeperStatus` of `Haskoin.Store.Fleet.Pool.Types`), under
its tenure, each time it changes; only the status of the tenure that runs
is read. The others read it at each
turn. A pool that no store keeps is not in sync, and dirty. The mempool is
never unknown.

The status also says whether the mirror fills the pool again
(`refilling`): from the moment that it hears the pool was emptied
(`PoolLost`) or its store took the keeping anew, until it is next in
sync. Every store shows it as `rebuilding` in its check `fleet` of
`/health`, which is degraded meanwhile and passes. `rebuilding` is also
`true` while the counts in Redis say that the pool was emptied and not
filled again since ("After a reorganisation", above). Every store reads
those counts as it answers, with no lag. Nothing in the store waits for
it.

The check `mempool` of `/health` shows, in its `data`
(`MempoolHealth` of `Haskoin.Store.Data`, in haskoin-core), what the
keeper said (`MirrorHealth` of `Haskoin.Store.NodeHealth`), and what this
store measures itself:

| Field | Meaning |
| --- | --- |
| `synced` | not dirty, and the machine has been in sync since it last was dirty: it took in everything that its last reading named, whatever the node took after it |
| `primed` | has been synced since the store started |
| `restoring` | a reorganisation took transactions out of the pool, and the pool has not yet taken in the first whole reading made after it ("After a reorganisation", above) |
| `dirty` | the machine is dirty, or not linked |
| `known` | ids wanted or in a fetch |
| `held` | ids that the machine holds, in all its lists |
| `pending`, `max-pending` | ids of the node's mempool that this store asked for and has not taken in, and the most before the check is degraded (10,000, `maxPendingTxs`) |
| `age`, `max-age` | seconds since the newest transaction of the pool or the best block, and the most before the check is degraded (`--tx-timeout`) |

Its `text` says the same, for people: whether the shared mempool holds
what the node's holds, whether it may have missed some, and how many
transactions are on the way. The check never fails: a pool that is not
in sync leaves the store healthy, as its blocks are what it answers from.
It is degraded when no transaction and no block came for `max-age`, or
when more than `max-pending` are asked and not taken in: the store works,
and someone should look at its node or its mirror.

### The time of the pool after a block

The keeper measures how long the pool takes to catch up with its node
after each block, and sends it to StatsD. The time of the import,
`store.block`, covers the database only. The work of the pool comes after
it, in two parts:

1. The keeper moves the fleet tip to the block, at its next turn. The move
   takes out of the pool what the block confirmed.
2. The mirror then catches up with what the node took and let go
   meanwhile.

Two timings say this, each with a gauge that keeps the value of the latest
block until the next one, as `store.last_block_ms` does for the import:

| Timing | Gauge | From | To |
| --- | --- | --- | --- |
| `store.block_tip` | `store.last_block_tip_ms` | the end of the import of the block | the end of the keeper's move of the fleet tip to it |
| `store.block_pool` | `store.last_block_pool_ms` | the same | the first moment after that move at which the machine is in step |

**In step** means linked, in sync, and quiet: nothing to fetch, nothing
refused, no fetch out (`isQuiet`). In sync alone would not do. On Bitcoin
Core a move forward owes no reading, so the machine stays in sync across
it, and the time would always be zero. Quiet adds that what came during
the block is fetched and put, and what the move owed (a reading at the
move, the ids that the pool refused) is done. The store looks for that
moment after each step of the machine (`settled` of
`Haskoin.Store.Mirror.Run`), which is an event it already has: the measure
adds no thread, no timer and no question to the node.

The rules of a measure (`blockTimed` of `Haskoin.Store.Mirror.Run`,
`BlockStart` of `Haskoin.Store.Fleet.Member`):

- It starts at the end of an import while the store keeps
  (`noteBest`), on the monotonic clock of the machine. A revert starts one
  too, so a move back is measured like a move forward.
- A block that comes before the pool is in step starts nothing new. The
  first start is kept, and one sample covers both blocks: it ends once the
  fleet tip is at the newer block and the pool is in step.
- It is dropped, and nothing is sent, when the store loses the keeping,
  when the machine is not linked (a store still taking the node's chain is
  not), and when the fleet tip reaches the block without this keeper's
  move.
- Only the keeper sends them, one sample for each move of the fleet tip
  that its mirror sees while it is linked. A store that stops keeping
  sends no more, and its gauges keep the values of its last sample.

**Under traffic that never pauses** a fetch is out at almost every moment,
and a quiet moment may come late ("When the mirror is in sync", above):
the time then runs to the first pause, beyond the work of the block. How
often a pause comes depends on the node's traffic and on how long a fetch
takes, which was not measured. A node that takes transactions without a
single pause would leave the measure open until the next block, which it
would then cover too. So a long
`store.block_pool` says that the pool was not quiet for that long, not
that it lacked anything for all of it: `pending` and `synced` of
`/health` say which.

It only observes. Nothing that the machine, the runner or the fleet
decides reads it. Tested: `Haskoin.Store.Mirror.RunSpec` states the start,
the end and the drop case by case. No test reads what a store sends to
StatsD.

#### Measured

The bench `haskoin-store-bench pool-block` (`bench/PoolBlock.hs`) runs
a keeper, a real node of either kind in Podman, and a real Valkey. It
fills the node and the pool with 100,000 transactions, then mines blocks
of about 3,500 while 10 new transactions come each second, and prints for
each block the time of the import, `store.block_tip`,
`store.block_pool`, and every reading, sweep, lost message and fetch in
between. The store ran on four processors (`taskset -c 0-3`, `+RTS -N4`)
and its node, Valkey and the relay of the node's sockets were pinned to
the same four after they started (rootless Podman here cannot limit a
container's processors); other work ran on the rest of the machine.
Medians of 5 to 8 blocks each, the pool going from 100,000 down to
76,000:

| | import | `block_tip` | `block_pool` | whole readings a block |
| --- | --- | --- | --- | --- |
| Bitcoin Core, before | not printed | 142 ms | 745 ms (644 to 1,986) | 1 or 2 |
| Bitcoin Core, after | 134 ms | 146 ms | 153 ms (106 to 206) | none |
| Bitcoin Cash Node, before | 93 ms | 150 ms | 1,489 ms (1,221 to 1,928) | 2 |
| Bitcoin Cash Node, after, no lost message (2 blocks) | 118 ms | 252 ms | 259 ms (253 to 265) | none, one sweep |
| Bitcoin Cash Node, after, lost messages (6 blocks) | 112 ms | 198 ms | 1,636 ms (1,309 to 2,635) | 1 or 2 |

`block_tip` is the move of the fleet tip, nearly all of it the clean-up of
the 3,500 transactions that the block confirmed (90 to 130 ms; the blocks
read in 1 to 9 ms). Before, a block made Bitcoin Core lose messages of
`sequence` in the burst of `hashtx` on the same socket ("What each node
says", "Both"), and Bitcoin Cash Node read at every block by design; a
reading answered before the move was not on the tip, and owed a second.
After, Bitcoin Core lost no message in 8 blocks, and Bitcoin Cash Node
is in step about 10 ms after the move, except when its node drops
messages of `hashtx`, its own topic, in the burst of a block of more
than about a thousand transactions: then the lost message is answered by
a whole reading, as any loss is. That happened at most blocks of 3,500,
even with twelve idle processors; blocks of Bitcoin Cash Node hold a few
hundred transactions today. No put was refused in any of these blocks.

The bench had no read load and no wallets in the cache of extended public
keys, which a server has, and its blocks were smaller. On Bitcoin mainnet
(production, the code before these changes, four processors 35 to 42%
busy between blocks, a pool of about 85,000, about 25 requests a second,
most of them for wallets), two blocks measured:

| Block | import | `block_tip` | `block_pool` |
| --- | --- | --- | --- |
| 5,459 transactions | 440 ms | 1,130 ms | 3,108 ms |
| 6,638 transactions | 303 ms | 1,037 ms | 2,632 ms |

So the move takes about a second there, five to ten times the bench, and
what came after it, the whole reading that these changes take off the
path of a block, about two seconds more. Where the second of the move
goes there was not measured. The parts of each move are in the line
"Fleet tip from ... moved in ...", which the keeper writes at the level
debug (`Haskoin.Store.Fleet.Member`, source `Fleet`).

### Double-spend proofs

On Bitcoin Cash Node the keeper reads the node's proofs as the node shows
them (`getdsprooflist 3`, `proofList` of `Haskoin.Store.Mirror.Node`) when
the node publishes one (`hashds`) and after each reading, which a block
causes. It writes the whole set to Redis at once
(`Haskoin.Store.Fleet.Proofs`):

- Each proof is kept as the node's object, whole, and filed under its id,
  and the id of its transaction points to it. The store reads three
  fields of it, the id, the transaction and the coin that both spenders
  spend, and decodes nothing else: a decoder of its own could only
  disagree with the node.
- `/dsproof` lists the ids, and `/dsproof/:id` serves the node's object
  as it is, by the id of the proof or by that of its transaction. Both
  read the proofs as the keeper wrote them last, and give nothing else of
  the pool ([fleet-mempool.md](fleet-mempool.md), "Weak points").
- The object has no `hex`, which only verbosity 1 shows and which comes
  without the other fields, and no `descendants`: those are the
  transactions of the mempool that spend the one of the proof, and they
  change with every transaction that enters or leaves the mempool, while
  the proofs are read again only when one comes or a block does. Kept,
  they would soon be wrong. A client finds them from the transaction of
  the proof.
- A proof whose transaction left the mempool is gone from the node's
  list, and from Redis at the next reading.

Bitcoin has no proofs, and the set stays empty.

### No clock

The machine has no clock input. The runner reads nothing on a clock, but
for the time of the pool after a block, which only observes. Two
waits remain, neither of which reads the node: the member's two-second
turn, which renews the lease; and the timer of a lease's length, which
lets the keeping go when the turns stop. The link gathers the ZeroMQ
messages of a burst without a timer: it takes all that is queued at once,
and what comes while the store handles one batch is the next (`hearNode`
of `Haskoin.Store.Node.Link`).

## What is assumed

- **A1.** Messages of one topic arrive in the node's order, with a counter
  that shows every loss between two messages of one subscription. *Why it
  holds:* ZeroMQ over one connection; the counter is the node's
  (`zmqpublishnotifier.cpp`). What was lost before the first message of a
  subscription no counter shows, and the machine reads after that message
  instead ("The first message of a subscription").
- **A2.** The RPC answers the machine's questions in the order asked. *Why
  it holds:* One worker asks them, one at a time: it sends a question
  only once the answer to the one before is whole. A fetch goes to the
  node in four parts at once, each on its own connection, and its answer
  is put together in the order of its ids. The runner must keep it so.
- **A3.** The node lists its mempool parents first. *Why it holds:* Read
  in both sources (above). The machine fetches in that order, and so
  puts parents first.
- **A4.** A fetch that finds a transaction proves that the node had it
  when the fetch reached it. *Why it holds:* a transaction is found only
  if `getmempoolentry`, which reads the mempool alone, found it, and
  `getrawtransaction` then gave its bytes.
- **A5.** A new subscription is the only way the node can have lost its
  mempool without saying so, and a new subscription reads it. *Why it
  holds:* A node that restarts closes its sockets; the ZeroMQ client
  reports every end.
- **A6.** The pool takes every transaction that the keeper puts, and the
  keeper puts one once it found each output that it spends in the pool or
  in its view at the tip. *Why it holds:* `Haskoin.Store.Fleet.Pool.Decide.put`
  checks only the fence, and `Haskoin.Store.Fleet.Member.memberPut` finds
  the outputs.

A message lost when it was the last of the topic stays unseen until the
next message. That is accepted: no clock looks for it.

## How it is known

### Checked: every order of events of small worlds

`Haskoin.Store.Mirror.Model` puts the real machine in a small world:

- a node of either kind that follows a script: take, replace, evict,
  expire, mine, take a block back, crash, stop cleanly, start; what
  leaves its mempool takes along what spends from it at any depth,
  whatever the order of the mempool (a parent that a block taken back
  returns comes after a child that stayed);
- a ZeroMQ connection that can lose a message or break;
- a withdrawal that answers what it took out beyond the ids removed, told
  back to the machine at once, as the runner does;
- an RPC whose answers come later, in order;
- a store that follows the node's chain and whose pool does what the
  fleet's pool does at a move of the tip, written from the rule of
  `changeOfWay`. A move that takes blocks back takes out, with all that
  spends from it, what spends a transaction of the abandoned blocks that
  no new block confirms, and what conflicts with the new blocks. The rest
  of the pool stays, and the reading that the move owes puts back what
  the node took back. After a fork the move may stop at the fork, or at
  any block of the node's new branch, since the keeper's database takes
  them one at a time. So a move to the fork alone takes out a child of a
  transaction that a later block of the branch confirms again, and a
  move over the whole way keeps it;
- a pool that is emptied when it starts again, and at a move over a way
  that the keeper cannot work out (`NotKnowing` and `TooLong` of
  `Haskoin.Store.Fleet.Pool.Decide`), which the mirror hears as a move
  back: the disturbance `WayUnknown`, in the worlds with a payment beside
  the block taken back, in the larger worlds of a reorganisation beside a
  payment, and in the random runs;
- a move of the store's tip in one step: the keeper makes it one write,
  between two of the machine's, so a put or a removal comes before it or
  after it, never during it;
- a pool that loses a transaction with what spends from it, with nothing
  to tell the store, when the node takes a child of it later. The pool may
  lack it at rest if nothing touched the loss since: no reading taken, and
  no put of it or of what spends from it. A child that the node takes
  may come and go before its fetch, or be in the mempool already; and, once
  the script is done, one more block when a reading waits for the next
  move;
- a node that does not take back into its mempool a transaction of a
  block taken back, as Bitcoin Core does not take back a spend of a
  coinbase that is no longer mature, or one that conflicts with the new
  branch;
- a pool that holds, across a move back, a payment that no abandoned
  block touches, beside children of the abandoned transactions;
- a reading that the node carries out after it mined a block that the
  store has not taken: the answer carries the node's chain, set against
  the store's tip when the answer comes, as the runner does;
- a reading whose side of the store cannot be read, because the store's
  tip moves meanwhile, when a move is due;
- a put of a transaction that a block of the store's view holds,
  answered `InBlock` as the fleet's pool answers it, around the block of
  a payment with a child: put after the store took the block, and
  announced again by the node after it took the block back, while the
  store still holds it.

It goes through every order of events. In every state it checks that no
transaction is taken out as lacking in the node when the node had
confirmed it at the moment it listed its mempool, and that the machine
never says
that it is in sync while the pool lacks an id of the last reading that
it took. That is an id that the node listed and the store's pool
lacked, and that the node has had ever since it listed it. It does not
count if the pool holds it, a block of the store's view holds it, or the
pool lost it without a word. Nor if it left the node after the listing,
even when the node took it back before the answer came, as a transaction
evicted for room and relayed to the node again. On Bitcoin Core the store
hears its `R` and its new `A` after the listing's number, and the new `A`
is an arrival after the reading, fetched as it comes, like any other. In
every state at rest it checks M2 or M3. It fails on a cycle, which a
machine that asked on its own would make.

It runs in `haskell-dev test Mirror` and `scripts/check-mirror.sh` on small
worlds, and on worlds of five transactions with `scripts/check-mirror.sh
longer`. On 2026-12-07 the 43 small worlds had 1,249,000 states in all
and took 44 seconds on six processors; the ten larger ones had 5,193,000
and took 234 seconds. The sweep of Bitcoin Cash Node added most of that:
before it, run beside them the same way, the 42 small worlds had 724,000
states and took 25 seconds, and the larger ones 3,147,000 in 134
seconds. The largest small world, a block taken back and two blocks on
another branch on Bitcoin Cash Node, went from 114,000 states to
294,000. The eight small worlds that keep a pool
across a move back, four on each node, are most of the small ones'
states. Their scripts are
cut to what reaches the case, and only the first of them, a block taken
back beside a payment, has `WayUnknown`. With one more block on the new
branch two of them went past the limit of 400,000 states of a small
world on Bitcoin Cash Node: they are among the larger worlds instead,
with `WayUnknown`. `WayUnknown` in the other small ones would have added
about 350,000 states.

The script builds the machine and its model with GHC alone, without the
store.

Each rule was broken on purpose once, and a world failed:

| Rule broken | Worlds that failed |
| --- | --- |
| a change numbered at the reading's number taken as old | 8 |
| refused puts not tried again | 8 |
| an id being fetched not wanted again when heard | 2 |
| a failed question not ending the subscription | 4 |
| no reading at a block on Bitcoin Cash Node | 2 |
| the first message of a subscription taken as following the last | 6, on both nodes |
| a put still refused owing no reading at the next move | 1 of the 43 small worlds (20 of 34 before) |
| a refused id taken out of what the reading named | 10 of the 43 small worlds |
| a reading taken while the node's chain was not the store's taking out what the node lacks | 2 and 3 |
| a reading that the store could not read taken as a failure of the node (`Failed`) | 2 |
| in sync without waiting for what the reading named | 35 |
| what the reading named, less what was wanted before it | 29 |
| a move back owing no reading, on Bitcoin Core | 5 of the 42 small worlds, 3 of them with a payment beside the block |
| no sweep at a block on Bitcoin Cash Node | 3 of the 43 small worlds |
| a sweep that takes nothing out | the same 3 |
| a sweep that takes out what the node lacks while its chain is not the store's | 1, a sweep made after the next block |

The world that a put still refused needs is "a pool that loses a parent,
then a child and a block", on Bitcoin Core; before 2026-12-07, when every
refusal owed the reading, breaking it failed 20 worlds. The three worlds
that need the sweep are those in which Bitcoin Cash Node lets a
transaction go without a word: two in which it does not take a payment
back, and one of an eviction seen at the next block. Every count but those of refused
puts and the last four is out of 34 small worlds: the eight worlds in
which a move back keeps part of the pool were not run against those
breaks. "No reading at a block on Bitcoin Cash Node" was broken
before the sweep took the place of that reading.

A refusal that does not make the mirror dirty fails no world either: a
refused id that the reading named keeps the mirror out of sync on its
own, and one that came after the reading does not count against it, as
any arrival after a reading does. The rule stays, as before the change.

Two rules of the sweep fail no world when broken. A sweep made dirty, as
a whole reading is, is the slower rule that came before. A sweep that
finds an id that the machine never heard of, and does not owe a whole
reading for it, fails none either: in the model a lost message always
shows at a later one, and a loss of the pool that nothing touched may
stay at rest (M2). The rule stays, so that a pool that lost keys in Redis
is mended at the next block on Bitcoin Cash Node, as it was when every
block read the whole mempool.

Breaking the rule that wants again what a withdrawal dragged fails no
world, small or larger: no node keeps a transaction whose parent it let
go, so what the pool drags along, the node lacks too. The rule stays,
and costs a fetch that finds nothing.

### Unceasing traffic

`unceasing` of the model runs one order of events for 200 rounds, on
each node: the busiest order of a world in which the node takes a
transaction at every round. The node has two chains of payments, each
spending the change of the one before, and a few of them before the store
subscribes. Each round, the node takes a transaction and carries out the
oldest question. The store then hears every message, and then the oldest
answer. So a fetch is out at every instant once transactions come. The
first reading lands in the first round. The store is in sync by the
third round on Bitcoin Core, and by the fourth on Bitcoin Cash Node, whose
first message owes one more reading. It stays in sync to the end. There is never an
instant with nothing on its way, so the rule of an idle moment
(`isQuiet`) never says so.

### Sampled

`Haskoin.Store.MirrorSpec` draws 300 random scripts of a larger world on
each node, each run in a random order of events, and checks what the
model checks. Three runs on which it once failed, each a fault of the
model, are kept beside it as examples: a transaction that left the node
after its listing and came back, a loss of the pool that nothing touched,
and a block that the store never took. It also samples M1 on random
inputs to the machine alone, and runs 1,000 transactions through a
machine that fetches ten at a time: it never holds more than 20 ids, and
none at the end.

### Tested

Named examples of the rule of being in sync: at once after a reading that
names nothing to fetch; not while a named id is wanted, asked for or
put; an id gone from the node taken in by its fetch; in sync while
what came after the reading is fetched; not once dirty, until the next
reading is taken in; and no fetch while a reading is out, then the
reading's ids in its order.

Named examples: the boundary of the sequence number, a change below it
after a reading, a removal during a reading, a reading after a lost
message and none after a block (Bitcoin Core), a sweep at each block
that keeps the mirror in sync and lets fetches go, takes out only on the
tip, and reads whole when it finds an id that the machine never heard of
(Bitcoin Cash Node), a failed question, a
reading that the store could not read (on both nodes), a
removal that drags along what the node still has, and each case of the
first message of a subscription: no reading on Bitcoin Core at or below
the last reading's number, one above it or for a block, one on Bitcoin
Cash Node, and the same placed against a reading out; what a withdrawal
dragged wanted again, and wanted no more once the node says that it
left.

`Haskoin.Store.Fleet.RedisSpec` lists the ids of a pool in pieces while
the keeper writes between them: every piece is of the version of the
first, and Redis runs no read of a record (`HGET`, in `INFO
commandstats`).

## What it does not cover

- Witness data. On Bitcoin Core two transactions with the same id can
  differ in their witness. The pool keys by id.
- What another store's node has. Only the keeper's node is mirrored; a
  store that is not the keeper may follow a node whose mempool differs.

## Designs that were rejected

- **Emptying the pool at a reorganisation**, and filling it again from the
  node: every store would hold its requests for the whole refill, about
  14 seconds for 100,000 transactions, where the move takes out only what
  spends from the abandoned blocks and the reading puts it back.
- **Putting the transactions of abandoned blocks back from the store's
  own data**, so that none is missing while the node is asked: it needs
  a read of the abandoned blocks at the old tip, a second way into the
  pool, and a decision that undoes blocks, while the node does all of it
  and the pool lacks those transactions only for one reading.
- **Filling the gap between the keeper's block and the fleet tip from the
  keeper's database**: on Bitcoin Cash Node, which announces every
  transaction of a block, it put in the pool transactions that the node
  never had in its mempool.
- **The store's own clock for the time of a transaction**: two fleets
  that follow one node gave it times a second apart. The node's time is
  the same for all.
- **Fetching while a reading is out**: on Bitcoin Cash Node an id
  announced during the reading was fetched ahead of the parents that the
  list then named, the pool refused it, and the mirror stayed out of sync
  until the next block.
- **A short wait to gather the messages of a burst**: the link takes all
  that is queued at once instead, with no timer.
