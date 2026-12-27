# The mirror: a store's mempool follows its node's

How the store keeps its mempool equal to the mempool of the node it follows, on Bitcoin Core and on Bitcoin Cash
Node, and what it guarantees on each. Read it to change the mirror or to judge what `/health` says about the pool.
The code is one pure machine, `Haskoin.Store.Mirror`, and the runner that puts it to work,
`Haskoin.Store.Mirror.Run`. [fleet-mempool.md](fleet-mempool.md) has the pool that the mirror changes, and
[publishing.md](publishing.md) how a store publishes.

## In short

The node judges every transaction. The store judges none. So the store's pool should hold exactly what the
node's mempool holds: nothing that the node dropped, and nothing that the node lacks. For example, the node
accepts a transaction T that spends an output of a transaction U, already in its mempool: the pool must get T.
Later the node evicts U, and T goes with it, since T spends U: the pool must lose both.

The store learns of changes in two ways:

- **ZeroMQ**, a messaging library. The node publishes a short message for each change on a socket the store
  listens to; the messages of one kind form a **topic**. Messages can be lost: the node drops them when the store
  reads too slowly, and while the store is connecting. Each carries a **counter**, and a jump in it shows a loss.
- **The RPC.** The store asks the node two things only: the ids of its whole mempool (a **reading**), and some
  transactions by id (a **fetch**). On Bitcoin Cash Node it also reads the double-spend proofs, below.

The store asks only when something happened: a message, a lost message, a block, a loss of the pool. It never
asks on a timer. The node is the only memory of the mempool; the pool in Redis is a mirror. What the node lost in
a crash, the pool loses at the next reading. What the pool lost when it started again, the store reads again.
A store that loses Redis stops, and is started again.

On Bitcoin Core the store is exact. Call the store **at rest** when the node does nothing more, every message
is delivered, every question of the store is answered, and the store has taken the node's last block. At rest,
the store's pool is the node's mempool, whatever ZeroMQ lost on the way (guarantee M2, below).

On Bitcoin Cash Node the node never says that a transaction left. So after each block the store **sweeps** its
pool: it reads the node's list and takes out what the node let go. Between two blocks, the pool may still hold
what the node evicted or let expire. That is the only difference, and it ends when the sweep of the store's next
block is answered. It hardly arises: Bitcoin Cash Node replaces no transaction, and drops one only after 336 hours
in the mempool or when the mempool grows past ten times the block size.

The store says that its mempool is **in sync** once it has dealt with everything that its last reading found
missing from the pool: fetched it and put it, or learned that the node no longer has it. That is all the word
promises. Transactions on their way from a busy node do not undo it ("When the mirror is in sync").

## Words used here

The shared words (store, node, fleet, the pool, the tip, keeper, move of the tip, by construction, checked,
sampled, tested) are in [README.md](README.md). This page adds:

| Word | What it means here |
| --- | --- |
| **the mirror**, **the machine** | The pure function `step` of `Haskoin.Store.Mirror`, with its memory. |
| **input**, **output**, **runner** | What the machine is told; what it says to do; the code that feeds and obeys it. |
| **message**, **subscription** | One message of a topic of the node (`sequence`, `hashtx`); the connection to it. |
| **taken in** | Fetched and put (whatever the pool said), found gone by its fetch, or said gone by the node. |
| **linked** | A subscription is made, and the store keeps the pool. The machine asks nothing otherwise. |
| **wanted**, **named** | Ids to fetch next; ids that the last reading found missing from the pool, not taken in yet. |
| **owed** | A reading that the machine will ask for: at once, or at the next move of the tip. |
| **dirty** | The pool may be wrong beyond the transactions on their way; a reading mends it. |
| **loss behind the keeper** | Transactions that vanish from Redis without the keeper, as when keys are deleted. |

## What each node says

These facts hold for the pinned versions, Bitcoin Core 32.1 and Bitcoin Cash Node 29.2.0.

### Bitcoin Core

- The topic `sequence` says `A` when a transaction enters the mempool and `R` when it leaves, each with its
  sequence number. It says `C` (connected) and `D` (disconnected) when a block joins or leaves the chain, with
  no sequence number.
- `R` comes for every reason of leaving but a block: a transaction that a block confirms leaves in silence, but
  takes a sequence number, so the numbers have gaps after a block.
- `getrawmempool false true` gives the ids and a sequence number, under one lock. The list holds every change
  numbered **below** that number, and none numbered **at** it or above. A change takes its number before the
  count rises, and the reading returns the count, so a change that carries the reading's own number happened after
  the reading, and is kept (`MirrorSpec`: "takes a change numbered at the reading's sequence number as newer").
- A block taken back returns its transactions to the mempool with an `A` each, after the new chain is connected.
  A replaced transaction leaves with an `R` before the `A` of the one that replaces it.
- The sequence number starts at 1 each time the node starts, and what it loads from `mempool.dat` takes numbers
  as any transaction that it accepts, so a number says nothing across a restart. A restart closes the node's
  sockets, which ends the subscription (A5).
- It lists its mempool parents first.

### Bitcoin Cash Node

- There is no `sequence` topic, no removal message and no sequence number.
- `hashtx` fires when a transaction enters the mempool. It fires again for every transaction of a block
  connected or disconnected, the coinbase too. Nothing tells these apart.
- An eviction for room and an expiry say nothing.
- `hashds` names a transaction of the mempool that a double-spend proof was made against. The transaction stays
  in the mempool, so the mirror does not need it.
- `getrawmempool` lists the ids in the order of entry, which puts each transaction after those it spends from.

### Both

- The node drops messages that a slow reader leaves (1000 by default on Bitcoin Core), and a jump in the counter
  shows the loss at the next message. The counter is the publisher's, so the first message that a new
  subscription hears has no number to follow: what the node published while the subscription was being made is
  lost without a trace.
- Each node sends all the topics given one address through one socket, so they share that limit, and both publish
  `hashtx` for every transaction of each block that they connect, all at once. A block of some thousands of
  transactions overflows the limit, and messages of every topic of that socket are lost. So on Bitcoin Core the
  store does not subscribe to `hashtx`; `sequence` sends one message for a block. On Bitcoin Cash Node `hashtx` is
  the mirror's topic; its blocks are small, so a loss is rare, and costs a whole reading.
- Each node writes `mempool.dat`, from which it reloads its mempool when it starts, only when it stops cleanly. A
  node that crashed starts with the mempool of its last clean stop, or none, and the pool follows it there.

## The machine

The mirror is a pure machine. `step` takes what the machine remembers and one input, and gives back what it now
remembers and a list of outputs, in order. It does nothing by itself: the runner, in a store, or a test, hands it
the inputs and carries out the outputs, so a test can feed it every possible order of inputs. There is no clock
among the inputs, so every question it asks answers an input.

### Inputs

- `Linked`: the subscription is made. What came before is unknown, and the node may have restarted. `Unlinked`:
  the subscription ended.
- `Heard`: a message: `Added id seq` and `Removed id seq` (Bitcoin Core's `A` and `R`), `Announced id` (Bitcoin
  Cash Node), or `Other` (a block). It says whether messages were lost before it: `Broken`, `First` (the first of
  its topic in the subscription, so its counter shows nothing either way), or `Unbroken`.
- `StoreMoved Forward` or `Back`: the store took a block, or took one back, said once the move is complete.
- `PoolLost`: the store's pool was emptied, as when it starts again.
- `Listed`, `Fetched`: the answers to the machine's questions, with the number of the question. `Failed`: a
  question got no answer.
- `Unread n`: the node answered reading `n`, but the store could not read its own side of it, because its tip
  moved meanwhile.
- `Dragged ids`: what left the pool with the machine's last `Remove`s beyond the ids that they named.
- `Offered id`: what the pool did with an `Add`: `Taken`, `InBlock` (a block of the store's view holds it: the
  store took that block after the node answered, or has not yet taken back a block that the node took back; the
  machine owes nothing and does not fetch that id again until the store's tip moves), or `NotTaken`.

### Outputs

- `Ask (ReadPool n)`: read the node's ids (with its sequence number on Bitcoin Core), then the ids that the
  store keeps.
- `Ask (Fetch n ids)`: get these transactions from the node's mempool.
- `Add id tx`: put the transaction in the pool.
- `Remove id reason`: take it, and what spends from it, out of the pool, and say what left beyond it
  (`Dragged`). The reason is `LeftNode` (the node said it left) or `NotInNode` (a reading did not list it).
- `Resubscribe`: end the subscription, and make it again once the node answers.

### What it remembers

The machine holds no copy of the store's pool: a reading lists both sides, as ids. Its state is plain sets and
lists, each emptied by an event:

- **linked**: whether a subscription is made; nothing is asked without it. Emptied by `Unlinked`, a failed question.
- **the reading out** and **the fetch out**: at most one each. The reading (whole or sweep) keeps the messages heard
  since it was asked, so that its answer, a picture of one moment, can be placed among them. The fetch holds at
  most a thousand ids (`defaultBatch`), one call whose answer is read whole.
- **wanted**: ids to fetch, in the order they came; emptied by the fetch that asks for them.
- **refused**: ids the pool refused, to try again; emptied by the next reading, the next put taken, or the next move.
- **untaken**: ids the pool refused and has not taken in since, tried again or gone from the node; emptied by the
  next reading. While one is left the machine is dirty, and the next move owes a reading.
- **in a block**: ids whose put a block of the store's view held; emptied by the next move of the store's tip.
- **named**: ids that the last reading named and that are not taken in yet; emptied by being taken in, or the next
  reading.
- **in sync**, **owed**: whether it has been in sync since it was last dirty; whether a reading or sweep is owed.
- **last sequence number** (Bitcoin Core): the last reading's number. A change below it is in that reading.

No list holds more than the node's mempool and what the node takes meanwhile, which the node bounds
(`maxmempool`). A lost subscription empties them all.

### What it does

1. **A subscription is made.** The machine forgets everything and asks for a reading.
2. **A message comes.** `Broken`: a reading is owed at once. `First`: the machine makes sure that a reading made
   after this message comes, at the least cost ("The first message of a subscription"). While a reading is out,
   `Added` and `Removed` are kept with their numbers, for its answer. Otherwise, on Bitcoin Core, a change
   numbered below the last reading's number is in that reading already, and is skipped; `Added` and `Announced`
   make the id wanted; `Removed` takes it out of the pool at once.
3. **A reading is answered.** The node's mempool now is the list, with what was heard since laid on top: for
   each id, its last change, if that change is numbered at or above the list's number. Then:
   - what the node has and the pool lacks is wanted, in the order of the list, ahead of what was wanted before;
     these are the named ids, which the machine must take in before it is in sync;
   - what the pool holds and the node said was removed leaves;
   - what the pool holds and the node lacks for any other reason leaves, but only if the node's chain was the
     store's while it listed ("A reading while the node mines"); otherwise nothing is taken out, and a reading is
     owed at the next move;
   - what leaving drags along is wanted again once the withdrawal says what it was (`Dragged`);
   - if the first message of the subscription came while the reading was out, and the reading may have been made
     before it, another reading is owed.

   A **sweep** only takes out what the pool holds and the node lacks, under the same condition; it wants and names
   nothing. If the list holds an id that the pool lacks and that the machine does not know of (not wanted, asked
   for, refused, named, or in a block of the store's view), or if the subscription's first message came while it
   was out, the machine cannot tell what else it lacks, and owes a whole reading at once.
4. **A fetch is answered.** What the node still had is put, in the order of the question, so parents first. What
   it no longer had is left alone (a removal or a block says why), and is taken in all the same.
5. **The pool refuses a put.** The id is wanted again when the pool takes another transaction or the store's tip
   moves, the only two events that can make the pool take it. Until the pool takes it in the machine is dirty, and
   the next move owes a reading ("What the machine could not apply"), even if the id leaves the node meanwhile:
   the pool may have lost what it spends.
6. **A question fails.** The machine is as after `Unlinked`, and says `Resubscribe`. The next `Linked` reads.
7. **The store cannot read its side of a reading** (`Unread`: the fleet tip moved while the pool was read,
   `TipMoved` of `Haskoin.Store.Fleet.Redis`). The reading is dropped, and owed again at the next move. It is not
   a failure: a failure ends the subscription, which is for a node that does not answer.
8. **The store's tip moves.** Refused ids are wanted again. Taking a block back owes a reading, on both nodes
   ("After a reorganisation"). A reading owed at the next move becomes a reading owed at once. On Bitcoin Cash
   Node a block taken with nothing else owed owes a sweep.
9. **After every input**, if linked, the machine asks what it can: a fetch of what is wanted, if no fetch is out
   and no whole reading is out or owed at once; then a reading, if one is owed at once and none is out, or else a
   sweep, if one is owed and no reading is out. A reading never waits for a fetch, since under steady traffic a
   fetch is nearly always out; a fetch waits for a reading, so that the list puts its ids in order before any is
   put.
10. **Then it says whether it is in sync**: it is not dirty, and either it was in sync before or it has taken in
    all that its last reading named.

The writes of the pool never race with a move of the tip. A move of the fleet's tip, and the machine's puts and
removals, are all writes of the keeper, made one after the other under one lock (`memberWriting` of
`Haskoin.Store.Fleet.Member`; [concurrency.md](concurrency.md)). A put or a removal waits for a move under way, and
nothing refuses it.

### Where the machine stands

Unlinked, Reading and WaitingForMove are **dirty** (`isDirty`): the pool may differ from the node's mempool.
InSync is `isSynced`; TakingIn is not dirty, with some named ids not taken in yet (BCHN is Bitcoin Cash Node).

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
```

From any place, `Unlinked`, a failed question, or a store that no longer keeps leads back to Unlinked.

Reading is a reading out, or owed at once. WaitingForMove waits for the next move of the tip: a refused put that
the pool has not taken in since, a reading that could not take out what it should, or an `Unread`; a reading made
while the node's best block is the store's tip ends this wait too. Two dirty places can hold at once; the figure
draws one at a time. A sweep is not a place: it makes nothing dirty.

### When the mirror is in sync

The store says that its mempool is in sync (`synced` of the check `mempool` of `/health`) once everything that
its last reading named is taken in. The reading names what the node listed and the store lacked, with what was
heard during the reading laid on top. An id is taken in when it was fetched and put in the pool, whatever the
pool answered (taken, in a block of the store's view, or refused), or when the fetch found it gone from the node,
or when the node said that it left. What the node takes after that is fetched as it comes, and leaves the mirror
in sync. Whatever makes the machine dirty (a lost message, a reading owed or out, something that waits for the
next block) ends it, until the next reading is taken in.

This is not the rule of an idle moment (`isQuiet`: nothing to fetch, nothing refused, no fetch out). A node that
takes transactions without a pause leaves a fetch out at almost every instant, so a store could wait for ever for
that moment (the model runs this case, `unceasing`). `isSynced` is the rule that the store uses; `isQuiet` only
times the pool after a block. A third test, `isIdle` (linked, no question out, no reading owed, nothing left to
fetch), is for the tests (`converges` of `Haskoin.Store.MempoolSpec`).

- **An id that waits for its parent.** The node lists its mempool parents first, and the machine wants the ids of
  the list in that order, ahead of what came during the reading; no fetch goes out while a reading is out or owed
  at once. So the parent is put before the child. If the parent is neither in the reading nor in the pool
  (confirmed in a block that the store has not taken, or lost without a word), the pool refuses the child, and the
  mirror stays dirty until the store's next move, which puts it again and reads again.
- **Ids heard during the reading.** On Bitcoin Core, what was added at or after the list's number is named, and an
  id that left and came back is named by its new `A`. On Bitcoin Cash Node, an id announced during the reading is
  named if the list holds it; otherwise it is fetched as it comes. An id named and then let go silently is found
  gone by its fetch, and is taken in.

## What is guaranteed

"At rest" is defined above. "Checked" means that a model ran the real machine through every order of events of
small examples, called **worlds** ("How it is checked").

- **M1. The machine never asks on a clock.** Every question answers an input. By construction (`Input` holds no
  time); sampled; checked (no world has a cycle of questions). The runner reads no clock either, but for the
  measure of the time of the pool after a block, which only observes. Two waits remain, neither of which asks the
  node: the member's turn, which renews the lease, and the lease's length, which lets the keeping go when the turns
  stop ([keeper.md](keeper.md)). The link takes all the queued ZeroMQ messages of a burst at once, with no timer
  (`subscribe` of `Haskoin.Store.Node.Link`).
- **M2. Bitcoin Core: at rest, the store's pool is the node's mempool.** This holds after a crash of the node
  too: the pool loses what the node lost. Checked and sampled. Two cases:
  - *A refused put.* If the pool refused a put, and does not take it when it is tried again, the store is not at
    rest until its next move of the tip, which tries the put again and reads the mempool again ("What the
    machine could not apply").
  - *A loss behind the keeper is left out.* Say someone deletes the keys of U from Redis. Nothing tells the
    machine, and M2 does not promise U back on its own. The first event that touches U brings it back: the node
    takes T, which spends U; the pool refuses T; that refusal owes a reading at the next move of the tip; and
    that reading finds U missing and puts it.
- **M3. Bitcoin Cash Node: at rest, the store's pool holds the whole mempool, and maybe a little more, until the
  next block.** It holds every transaction of the node's mempool, short of a loss behind the keeper as in M2.
  What else it may hold, the node let go silently after the store's last block and after the last reading was
  asked for: a transaction evicted to make room, one that expired (or one that spends from either), or one that a
  block took out (as conflicting, or as spending from a transaction that did not come back) when the node took
  that block back before the store took it. These leave at the sweep that the store's next block causes. The
  store's own block is the trigger, not the node's `hashblock`: then the store has the node's tip, so the sweep
  compares the two at the same block. Checked and sampled.
- **M4. The node is the only memory of the mempool.** After a crash of the node, what it lost leaves the pool at
  the next reading. Checked.
- **M5. A pool that starts again is filled again from the node.** Checked, and tested against Bitcoin Core
  (`MirrorNodeSpec`).
- **M6. A lost message is repaired at the next message of the topic.** That next message shows the loss: its
  counter jumps, or it is the first of the subscription, after which a reading comes. No loss stays unseen once
  a later message comes, on either node, the losses of a new subscription included. On Bitcoin Cash Node it is
  also repaired at the store's next block: its sweep finds what the pool lacks, and owes a whole reading. A loss
  of the last message of a topic stays unseen until a later message comes (end of "What is assumed"). Checked,
  and tested against both nodes (a proxy drops the first message of the session, then a later one). Each loss
  seen by a jump of the counter is counted, in the runner's `Rest` and in the StatsD counter
  `store.mempool_lost`: a store that reads its socket too slowly loses messages, and each one owes a reading.

### The first message of a subscription

The counter of the first message of a topic in a subscription can bear any number. Messages lost before it,
while the subscription was being made, show in no counter. From that message on, every loss shows. So one
reading made after the first message sees whatever was lost before it, and the machine makes sure that one comes
(`firstHeard`):

- **A reading owed and not asked yet**: it is asked after the message. Nothing more.
- **A reading out**: it may have been made before or after the message. On Bitcoin Core its answer says which: a
  message numbered `s`, and a reading numbered `q`, the number of the next change; `s <= q` means that every
  change before the message is in the list. Otherwise, for a block (`C`, `D`, which carry no number), and always
  on Bitcoin Cash Node, a reading is owed when the answer comes.
- **No reading out or owed**: the last reading came before the message. On Bitcoin Core, if `s <= q` for that
  reading, nothing can have been lost. Otherwise, and always on Bitcoin Cash Node, a reading is owed.

This costs at most one more reading for each subscription: usually none on Bitcoin Core, always one on Bitcoin
Cash Node.

### After a reorganisation

When the store takes a block back, the move of the fleet's tip over it takes out of the pool what spends from
the transactions of the abandoned blocks that the new ones do not confirm, with all that spends from it
(`changeOfWay` of `Haskoin.Store.Fleet.Member`, `Reorganising` of `Haskoin.Store.Fleet.Pool.Decide`;
[fleet-mempool.md](fleet-mempool.md), "When the tip moves"). The rest of the pool stays, and requests go on. The
node takes the block's transactions back into its mempool, but not all: Bitcoin Core keeps out a spend of a
coinbase that is no longer mature, and both nodes keep out one whose input the new branch spends. The node says
this when it reorganises, before the store's move, when those transactions are still confirmed for the store. So
the reading that the move back owes, taken once the move is complete, is what puts back the transactions of the
abandoned blocks and the children that the move took out with them. M2 and M3 hold in every order of events of
the model's worlds of a block taken back.

**What `/health` says meanwhile.** The pool lacks what the move took out until that reading is taken in, and every
store says so, at most a second later: `restoring` of the check `mempool` ([monitoring.md](monitoring.md#health)). The
move counts itself in Redis (`fleet:reorganisations`), in the decision that takes the transactions out. Before the
keeper asks its node for a whole reading, it notes that count. When the machine takes that reading in and is in sync,
the keeper writes the count it noted as restored (`fleet:restored`, under its tenure, never lowered), before it shows
`synced`. A store is `restoring` while the first count is above the second. A restart of the pool works the same way,
with `fleet:restarts` and `fleet:refilled`, and makes the check `fleet` say `rebuilding`. A store whose view of the
pool in memory is fresh answers `/health` from the counts in that view, at most one second old
([design/pool-view-cache.md](design/pool-view-cache.md)). Any other reads them from Redis for that answer, and a Redis
that cannot be read then, or does not answer within two seconds, makes both flags `true`.

Why that is exact: the count is noted before the node is asked, and the node reorganised before the store moved,
so a reading noted with count `n` was made after every move up to `n`. A sweep notes nothing. A second
reorganisation during the reading counts again, and the next reading restores the higher count; a reading made off
the store's tip restores nothing until a reading on the tip is taken in; and a Redis that lost its data lost the
counts, the pool and the tenure, so `rebuilding` is `true` until a keeper fills the pool again (`sayRestoredBy` of
`Haskoin.Store.Mirror.Run`).

### To read the mempool in several requests

A wallet that asks whether a payment is still in the mempool needs more than `restoring` and `rebuilding`: a move
of the tip can take the payment out between its first look at `/health` and its read, and be made up for before its
second look. So the check `fleet` also gives the `generation` of the pool, another word after each such step. The
client does this:

1. It asks for `/health`, and waits for more than a second.
2. It reads what it needs, and waits for more than a second again.
3. It asks for `/health` again. The reading is good if `generation` is not `null` and is the same in both answers, and
   neither says `restoring` or `rebuilding`. If not, it starts again.

Both waits are needed because each store may answer from a view of the pool up to one second old, and a balancer may
send each request to another store. Without the first, the reads could come from a view older than the first look;
without the second, the second look could be older than the reads.

The generation is a hash of `fleet:reorganisations`, `fleet:restarts` and the word of the pool's versions
(`pool:epoch`), read in one command (`generationOf` of `Haskoin.Store.Fleet.Pool.Decide`). The step that takes the
transactions out writes the counts, so no reader sees one without the other. The word is there for a Redis that lost
its data, which counts from nothing again. The hash hides the name of the store that the word holds. All of it comes
from Redis, so every store of the fleet gives the same generation, and a change of keeper that keeps the pool does not
change it.

It does not cover a transaction that leaves the mempool by itself: the node drops it, or another transaction takes its
place. So a payment that is not in the pool is not seen now; it is dead only once a confirmed transaction spends the
same coins.

### The fetch

A **refill** reads the whole mempool of the node into an empty pool: after a restart of the pool, and after a
Redis that lost its data. It has three parts:

1. **The listing**: the node's mempool, read once (`getrawmempool`).
2. **The fetch**: the transactions, a thousand at a time, in four parts at once, each on its own connection to the
   node: `getmempoolentry` of each id of the part in one batch of calls, then `getrawtransaction` of each that the
   mempool has, the bytes alone (`fetchTxs` of `Haskoin.Store.Mirror.Node`).
3. **The puts**: what a fetch brought, put in the pool in batches of 200, each one native transaction of Redis
   (`memberPut`, `writeAll` of `Haskoin.Store.Fleet.Pool.Write`; [fleet-mempool.md](fleet-mempool.md), "Getting
   in: the put"). The fetch of the next thousand is sent before they begin, so the node works while the pool
   writes.

Why:

- **Four connections** (`fetchConnections`). Each node runs the calls of one batch one after the other on one of
  its 16 RPC threads. Four leave the other twelve to the follower, `/health` and the publication of transactions.
- **The bytes alone.** The verbose `getrawtransaction ID true` costs the node much more.
- **Entries first.** Bitcoin Cash Node answers `getrawtransaction` of a transaction that a block has just
  confirmed, without `-txindex`, by reading the whole block from disk, under its main lock. It announces every
  transaction of a block on `hashtx`, so one batch of both calls would pay that read for each. The entries first
  ask the bytes of none of them. Bitcoin Core never reads a block it is not named. Tested in
  `Haskoin.Store.NodeAxiomsSpec` on both nodes.

### What the machine could not apply

The rule: what the machine could not apply to the pool, and still cannot when it tries again, owes one reading
at the next move of the store's tip, however many refusals came before it.

What the machine cannot apply is a put that the pool did not take: the transaction is an **orphan** (it spends an
output that the store finds neither in the pool nor in its view at the tip), the store no longer keeps the pool,
or the store has no view of the tip. In the last two the store puts nothing. Nothing else refuses a put or a
removal.

- **Why.** A refused put is a transaction that the node holds and the pool lacks. Usually the store is merely a
  block behind: T spends an output of U, U was confirmed in block 101, and the store is still at block 100. The
  put of T is tried again at the move to block 101, and taken. But if the pool lost U, as when its keys are
  deleted from Redis behind the keeper, T would be refused at every block for ever, and the pool would hold fewer
  transactions than the node, which neither node's guarantee allows. The reading lists U as lacking, and takes
  it, and then T.
- **Nothing owed for what the next try takes.** A refused id is tried again whenever the pool takes another
  transaction. If the pool takes it then, nothing was missing (the common case on Bitcoin Cash Node after a lost
  message, when one fetch held children before their parents). Until the pool takes it in the mirror is dirty, and
  a refused id that the last reading named stays named.
- **Not paid by the id leaving.** A refused T that leaves the node (evicted, replaced), before or after it is tried
  again, still owes the reading: U, which the pool lost, may still be in the node. Only taking T in, or a reading,
  pays it (`untaken`). Found by the random runs of the model (seed 1188946993).
- **Settled by a reading on the tip.** A reading made while the node's best block is the store's tip (`onTip`),
  after the refusal, is the reading that the move would owe, and the debt ends there. Kept owed, it would wait
  for a move that may not come (a reorganisation of Bitcoin Cash Node that finds no block takes a parent out of
  the pool while a child is on its way). Tested in `Haskoin.Store.MirrorSpec` ("a refusal of the pool after a
  move back").

### A reading while the node mines

A transaction absent from the node's list is dropped only if the node's chain was the store's when the list was
taken. If the node was ahead, absent may mean confirmed in a block that the store has not taken yet; taking it out
would tell the clients of `/events` that it left the mempool, and the store would answer 404 for it until that
block came.

So the runner reads the node's best block just before and just after the list, in the same batch of calls
(`readPool` of `Haskoin.Store.Mirror.Node`). The listing is at the tip (`onTip` of `Listing`) when both are the
fleet tip that the machine was last told of. A reading that is not at the tip takes nothing out for what the node
lacks; still takes out what the node said it removed (`R`, never for a block) and wants what the pool lacks; and
owes a reading of the same kind at the next move of the store's tip.

## In the store

`Haskoin.Store.Mirror.Run` runs the machine in a store that follows a node (by its RPC and its ZeroMQ sockets),
and `Haskoin.Store.Mirror.Node` makes its calls. The runner decides nothing; it only turns what happens into
inputs, and outputs into actions.

### Who mirrors

Only the keeper runs the machine, and the pool it writes is its own node's mempool; every other store follows its
node's blocks only. [keeper.md](keeper.md) says how the fleet chooses the keeper. A store that takes the keeping
links its machine, which reads its node's mempool at once, and so repairs the pool that the last keeper left.

### What feeds the machine

The runner makes `Linked` once the store keeps, its link has subscribed, and it has had the node's best block
once since it started (before that, while the store takes the node's chain, each move would fetch the whole
mempool again). It makes `Unlinked` when the session ends or the store no longer keeps, `Heard` from `sequence`
(Bitcoin Core) or `hashtx` (Bitcoin Cash Node; `HeardFirst` of `Haskoin.Store.Node.Link` for `First`), and
`PoolLost` when the member counted a refill. `Listed`, `Fetched` and `Failed` come from the one worker that makes
the machine's calls, in order (A2). `StoreMoved` comes when the fleet tip moved: `Back` when the move abandoned
blocks or did not know its way (it empties the pool), since both owe a reading.

### What it carries out

- `Ask`: the worker calls `getrawmempool` (with `false true` on Bitcoin Core), or, for a fetch, cuts the ids in
  four parts that go to the node at once ("The fetch"). A call that fails is `Failed`. `Resubscribe`: the session
  of the link ends, and the link makes another.
- `Add`: a put into the pool, with nothing judged (`memberPut`), carrying the time at which the node took the
  transaction into its mempool. Adds that follow one another go in batches of 200. The machine hears `Taken` for
  `Pooled`, `InBlock` for `InBlock` (nothing enters the pool, nothing is owed), and `NotTaken` for `Orphaned`,
  `Coinbase` and `Again` (`PutResult`).
- `Remove`: a withdrawal from the pool, with what spends from it (`memberWithdraw`). A move under way makes it
  wait, and never refuses it. A store that no longer keeps takes nothing out, and its machine is unlinked at the
  next turn. Removals that follow one another are taken out a thousand to a write, so that a change of keeper does
  not publish one version for each removal. What the withdrawals took out beyond the ids removed is told to the
  machine (`Dragged`), which fetches it again; the fetch usually finds nothing, as the node lets go of what
  spends from a transaction too.

### The store's pool, as the machine sees it

A reading lists what the store keeps: the ids of the pool at the fleet tip (`kept`), nothing else of it. The store
reads them in calls of ten thousand ids (`poolIds` of `Haskoin.Store.Fleet.Redis`), all at the version of the pool
that the first call took, and reads no record of a transaction, so Redis serves the other stores between two
calls. What leaves takes what spends from it along, and the withdrawal says what that was, so the machine needs no
parents. A block causes no reading on Bitcoin Core; on Bitcoin Cash Node its sweep reads the same ids.

### Which tip the guarantees speak of

The pool in Redis is at the fleet tip, the newest block that every live store took. So M2 and M3 speak of the
fleet tip: "at rest" means also that the fleet tip is the node's tip. The keeper's node and database can be a block
ahead of it. Then a reading leaves out of `kept` what the keeper's database has in a block, so a transaction that
the node confirmed is not taken for one that the node dropped, and a fetch that finds nothing puts nothing.

### The time of a transaction of the pool

A transaction of the pool carries the node's time: `time` of `getmempoolentry`, asked in the same batch as the
transaction itself (`fetchTxs` of `Haskoin.Store.Mirror.Node`). A transaction that the node says is not in its
mempool, by either call, is not put. The time is the node's entry time in seconds, kept across a restart in
`mempool.dat`, so every store that follows a node gives the same time. It orders the pool's lists and is
`block.mempool` of the answers. Only the mirror puts a transaction into the pool: a move of the tip that
abandons blocks takes out, and puts nothing back. A transaction that a reorganisation gives back to the node's
mempool comes in through the reading that the move owes. One that leaves the pool and returns before the clean-up
of its old record keeps that record: its first time and its place in the lists. Otherwise it has the node's time
of its return. The store's clock is
used only for `/health`: the age of the newest transaction of the pool and of the best block.

### What the stores tell `/health`

The keeper writes how its mirror stands to Redis (`fleet:says`, `KeeperStatus` of
`Haskoin.Store.Fleet.Pool.Types`) under its tenure, each time it changes, and every store shows it in the check
`mempool` of `/health`. The fields and what they mean are in [monitoring.md](monitoring.md#health). The check never
fails: a pool that is not in sync leaves the store healthy, as its blocks are what it answers from.

### The time of the pool after a block

The keeper measures how long the pool takes to catch up with its node after each block, and sends it to StatsD
(`store.block` covers the database import only). Two timings, each with a gauge that keeps the value of the
latest block until the next one:

| Timing | Gauge | From | To |
| --- | --- | --- | --- |
| `store.block_tip` | `store.last_block_tip_ms` | end of the import | end of the keeper's move of the fleet tip |
| `store.block_pool` | `store.last_block_pool_ms` | the same | the first moment after it when the machine is in step |

**In step** means linked, in sync, and quiet (`isQuiet`: nothing left to fetch, refused or asked for). In sync
alone would not do: on Bitcoin Core a move forward owes no reading, so the machine stays in sync across it, and
the time would always be zero. The store looks for that moment after each step of the machine (`settled` of
`Haskoin.Store.Mirror.Run`); the measure adds no thread, no timer and no question to the node, and nothing that
decides reads it.

The measure (`blockTimed` of `Haskoin.Store.Mirror.Run`, `BlockStart` of `Haskoin.Store.Fleet.Member`) starts at
the end of an import while the store keeps, on the monotonic clock. A block that comes before the pool is in step
starts nothing new. It is dropped, and nothing is sent, when the store loses the keeping, when the machine is not
linked, and when the fleet tip reaches the block without this keeper's move. A store that stops keeping sends no
more, and its gauges keep their last values. `Haskoin.Store.Mirror.RunSpec` states each case. Under traffic that
never pauses a long `store.block_pool` says that the pool was not quiet that long, not that it lacked anything:
`pending` and `synced` of `/health` say which. The bench `haskoin-store-bench pool-block` measures both timings
against a real node and a real Valkey.

### Double-spend proofs

On Bitcoin Cash Node the keeper reads the node's proofs as the node shows them (`getdsprooflist 3`, `proofList`
of `Haskoin.Store.Mirror.Node`) when the node publishes one (`hashds`) and after each reading, which a block
causes. It writes the whole set to Redis at once (`Haskoin.Store.Fleet.Proofs`):

- Each proof is kept as the node's object, whole, under its id, and the id of its transaction points to it. The
  store reads three fields of it (the id, the transaction and the coin that both spenders spend) and decodes
  nothing else: a decoder of its own could only disagree with the node.
- `/dsproof` lists the ids, and `/dsproof/:id` serves the node's object as it is, by the id of the proof or by
  that of its transaction. Both read the proofs as the keeper wrote them last, and give nothing else of the pool
  ([fleet-mempool.md](fleet-mempool.md), "Weak points").
- The object has no `hex` and no `descendants`: those change with every transaction that enters or leaves the
  mempool, while the proofs are read only when one comes or a block does. A client finds them from the
  transaction of the proof.
- A proof whose transaction left the mempool is gone from Redis at the next reading.

Bitcoin has no proofs, and the set stays empty.

## What is assumed

- **A1.** Messages of one topic arrive in the node's order, with a counter that shows every loss between two
  messages of one subscription (ZeroMQ over one connection; the counter is the node's). What was lost before the
  first message of a subscription no counter shows, so the machine reads after that message ("The first message of
  a subscription").
- **A2.** The RPC answers the machine's questions in the order asked. One worker asks them, one at a time: it
  sends a question only once the answer to the one before is whole. A fetch goes to the node in four parts at
  once, and its answer is put together in the order of its ids. The runner must keep it so.
- **A3.** The node lists its mempool parents first (above). The machine fetches in that order, and so puts parents
  first.
- **A4.** A fetch that finds a transaction proves that the node had it when the fetch reached it: it is found only
  if `getmempoolentry`, which reads the mempool alone, found it, and `getrawtransaction` then gave its bytes.
- **A5.** A new subscription is the only way the node can have lost its mempool without saying so, and a new
  subscription reads it. A node that restarts closes its sockets; the ZeroMQ client reports every end.
- **A6.** The pool takes every transaction that the keeper puts, and the keeper puts one once it found each
  output that it spends in its view at the tip, in the transactions put before it, or in the pool
  (`Haskoin.Store.Fleet.Member.memberPut`). `writeAll` of `Haskoin.Store.Fleet.Pool.Write` judges nothing and
  checks only the fence (the keeper's tenure and the fleet tip); `memberPut` answers `Again` when the fence fails.

A message lost when it was the last of the topic stays unseen until the next message. That is accepted: no clock
looks for it.

## How it is checked

Everything marked "checked" above is checked by `Haskoin.Store.Mirror.Model`, which puts the real machine
(`Haskoin.Store.Mirror`, not a copy) in small worlds and goes through every order of events of each. A world is a
node of either kind that follows a script (take, replace, evict, expire, mine, take a block back, crash, stop
cleanly, start), a ZeroMQ connection that can lose a message or break, an RPC whose answers come later, in order,
and a store that follows the node's chain, with a pool that does what the fleet's pool does at a move of the tip
(written from `changeOfWay`). Disturbances include a pool that is emptied or loses a transaction silently, a move
over a way that the keeper cannot work out (`WayUnknown`), a reading made after the node mined a block that the
store has not taken, and a reading whose side of the store cannot be read (`TipMoves`).

In every state it checks that no transaction is taken out as lacking when the node had confirmed it at the
listing; that the machine is never in sync while the pool lacks an id of the last reading it took (leaving out one
that a block holds, that the pool lost without a word, or that left the node after the listing); that M2 or M3
holds at rest; and that no world has a cycle of questions.

```sh
scripts/check-mirror.sh           # every small world; builds the machine and its model with GHC alone
scripts/check-mirror.sh longer    # the larger worlds
haskell-dev test Mirror           # the same small worlds, as `Haskoin.Store.MirrorSpec`
```

A failure prints the world, the order of events and the state that broke a check: either the machine breaks a
guarantee in that order, or the model's world no longer matches the machine's rules. Reproduce it in the model or
in `Haskoin.Store.MempoolSpec` before fixing it on a server. `Haskoin.Store.MirrorSpec` also holds `unceasing`,
random scripts of a larger world, M1 on random inputs, and named examples of each rule. Against real nodes:
`MirrorNodeSpec` and `MempoolSpec`. [testing.md](testing.md) and [coverage.md](coverage.md) list the tests.

## What it does not cover

- Witness data. On Bitcoin Core two transactions with the same id can differ in their witness. The pool keys by id.
- What another store's node has. Only the keeper's node is mirrored; a store that is not the keeper may follow a
  node whose mempool differs.
