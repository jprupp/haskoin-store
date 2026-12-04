# The mirror: a store's mempool follows its node's

What the store does so that its mempool is the mempool of the node it
follows, on Bitcoin Core and on Bitcoin Cash Node, what it guarantees on
each, and how that is known. The code is one pure machine,
`Haskoin.Store.Mirror`. [fleet-mempool.md](fleet-mempool.md) has the pool
that the mirror changes.

## In short

The node judges every transaction. The store judges none. So the store's
pool should hold exactly what the node's mempool holds.

The node tells the store what changes, over ZeroMQ. It answers questions
over its RPC. The store asks only when something happened, never on a
clock. It asks for three things: the node's whole list, some transactions,
and that the node take some back.

On Bitcoin Core the store is exact. Once the node is quiet, the store has
taken the node's last block, and the store's questions are answered, the
store's pool is the node's mempool. Nothing more has to happen.

On Bitcoin Cash Node the node never says that a transaction left. So the
store reads the whole list at each block. Between two blocks, the store's
pool may still hold what the node evicted or let expire. That is the only
difference, and it lasts until the reading that the store's next block
causes is answered.

The machine holds at most a fixed number of ids, whatever the traffic.
A node's mempool larger than that is taken in windows, one reading each.

## Words used here

The shared words (store, node, fleet, the pool, the tip, by construction,
checked, sampled, tested) are in [README.md](README.md).

- **the mirror**, **the machine**: The pure function `step` of
  `Haskoin.Store.Mirror`, with what it remembers.
- **the runner**: The code that hands the machine its inputs and carries
  out its outputs. It decides nothing.
- **message**: One message of the node's ZeroMQ topic: `sequence` on
  Bitcoin Core, `hashtx` on Bitcoin Cash Node.
- **subscription**: The ZeroMQ connection to the node. A new one starts
  with `Linked`.
- **counter**: The number that the node puts on each message of a topic. A
  jump means messages were lost.
- **reading**: Asking the node for the ids of its whole mempool
  (`ReadPool`), and then the store for what it keeps.
- **sequence number**: Bitcoin Core's count of the changes of its mempool.
  Not the counter.
- **kept**: What the store holds of a transaction: in the pool, in its
  durable records, or both.
- **fetch**: Asking the node for some transactions by id (`Fetch`).
- **send back**: Giving the node transactions of the store's records with
  `sendrawtransaction` (`SendBack`).
- **restoring reading**: A reading after a new subscription. What the
  store keeps and the node lacks is sent back.
- **mirroring reading**: Any other reading. What the store keeps and the
  node lacks leaves the store.
- **dirty**: The machine knows that the pool may differ from the node's
  mempool for longer than its questions take.
- **room**: The most ids that the machine keeps in each of its places.
- **at rest**: The node does nothing more, every message is delivered,
  every question is answered, and the store has the node's tip.

## What each node says

These facts were read in the sources of the pinned versions, Bitcoin Core
32.1 and Bitcoin Cash Node 29.2.0.

### Bitcoin Core

- The topic `sequence` says `A` when a transaction enters the mempool and
  `R` when it leaves, each with its sequence number. It says `C` and `D`
  when a block joins or leaves the chain, with no sequence number.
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
  a slow reader leaves, 1000 a topic by default on Bitcoin Core. A jump
  in the counter shows the loss, at the next message.
- Both nodes write `mempool.dat` only when they stop cleanly (`init.cpp`).
  A node that crashed starts with the mempool of its last clean stop, or
  none.
- Bitcoin Core lists its mempool parents first too
  (`GetSortedScoreWithTopology`).

## The machine

`step` takes one input and gives a list of outputs, in order. It has no
clock among its inputs, so it cannot ask on one: every question answers an
input.

### Inputs

- `Linked`: The subscription is made. What came before is unknown, and the
  node may have restarted.
- `Unlinked`: The subscription ended.
- `Heard continuity what`: A message: `Added id seq`, `Removed id seq`
  (Bitcoin Core), `Announced id` (Bitcoin Cash Node), or `Other`. `Broken`
  if messages were lost before it, or it could not be read.
- `StoreMoved Forward` or `Back`: The store took a block, or took one
  back.
- `PoolLost`: The store's pool was emptied, as when Redis is lost. The
  records hold it still.
- `Listed`, `Fetched`, `SentBack`: The answers to the machine's questions,
  with the number of the question.
- `Failed`: A question got no answer.
- `Offered id Taken` or `NotTaken`: What the pool did with an `Add`.

### Outputs

- `Ask (ReadPool n)`: Read the node's ids (with its sequence number on
  Bitcoin Core), then what the store keeps.
- `Ask (Fetch n ids)`: Get these transactions from the node's mempool.
- `Ask (SendBack n ids)`: Send these to the node, one after the other, in
  this order.
- `Add id tx`: Offer the transaction to the pool.
- `Remove id reason`: Take it, and what spends from it, out of the pool
  and the records. The reason is `LeftNode`, `NotInNode` or
  `RefusedByNode`.
- `Resubscribe`: End the subscription, and make it again once the node
  answers.

### What it remembers

- linked: Whether the subscription is made. Nothing is asked without it.
- the reading out: At most one. With what was heard since it was asked, so
  that the answer can be placed among the messages.
- the fetch out: At most one, of at most `batch` ids.
- the sending back out: At most one. No reading starts while it runs, or
  the reading would take out what is about to be sent.
- wanted: Ids to fetch, in the order they came.
- refused: Ids the pool refused, to try again.
- owed: A reading at once (mirroring or restoring), a reading once wanted
  is all asked for, a reading at the next block.
- last sequence number: Bitcoin Core: the number of the last reading. A
  change below it is in that reading already.

It holds no copy of the store's pool. A reading lists both sides, so the
machine's memory does not grow with the mempool.

### What it does

1. **A subscription is made.** It forgets everything and asks for a
   restoring reading.
2. **A message comes.**
   - `Broken`: a mirroring reading is owed.
   - During a reading, `Added` and `Removed` are kept with their numbers.
   - Otherwise a change below the last reading's number is skipped.
     `Added` and `Announced` want the id. `Removed` takes it out of the
     store at once.
3. **A reading is answered.** The node's mempool now is the list, with
   what was heard since laid on top: the last change of each id, if its
   number is at or above the list's. Then:
   - what the node has and the pool lacks is wanted;
   - what the store keeps and the node said was removed leaves;
   - what the store keeps and the node lacks otherwise is sent back
     (restoring), or leaves (mirroring);
   - what leaving drags along, and the node still has, is wanted again.
4. **A fetch is answered.** What the node still had is offered, in the
   order of the question, so parents first. What it no longer had is left
   alone: a removal or a block says why.
5. **The pool refuses an offer.** The id is kept, and wanted again when
   the pool takes another transaction or the store's tip moves. Those are
   the only two events that can make the pool take it.
6. **A sending back is answered.** What the node refused leaves, and a
   mirroring reading is owed, to offer again what that dragged along.
7. **A question fails.** The machine is as after `Unlinked`, and says
   `Resubscribe`. The next `Linked` restores.
8. **The store's tip moves.** Refused ids are wanted again. Taking a
   block back owes a mirroring reading, on both nodes: the pool gets the
   block's transactions back, and the node may not take them all. On
   Bitcoin Cash Node every block owes one.
9. After every input, if linked: fetch what is wanted if no fetch is
   out, then ask for an owed reading if none is out and nothing is being
   sent back. The fetch goes first so that a reading owed because ids did
   not fit goes out as soon as the last of them is asked for. Under
   steady traffic a fetch is nearly always out: a reading that waited for
   none to be out would never come, and a mempool larger than the room
   would never be taken whole.

## What is guaranteed

- **M1.** The machine never holds more than `limit` ids, three times its
  room and one fetch. *How it is known:* By construction: every growing part is a
  `Capped`, whose only insert refuses when full. Sampled: a burst of ten
  times the limit, and random inputs.
- **M2.** Every question answers an input. Nothing is asked on a clock.
  *How it is known:* By construction: `Input` has no time. Sampled: from
  any state reached by random inputs, answering its questions from a quiet
  node ends them within 20 answers. Checked: no cycle in any world.
- **M3.** Bitcoin Core, at rest: the store's pool is the node's mempool,
  and nothing is in the records alone. *How it is known:* Checked, in
  every order of events of the small worlds. Sampled, in random scripts of
  a larger world.
- **M4.** Bitcoin Cash Node, at rest: the store's pool holds the whole
  mempool. What else it keeps the node let go silently (eviction or
  expiry) after the store's last block, and after the last reading was
  asked for. *How it is known:* Checked and sampled as M3.
- **M5.** After a crash of the node, what the store keeps and the node
  lacks is sent back, oldest first and parents first; what the node
  refuses leaves. *How it is known:* Checked (the worlds with a crash);
  tested (the named example).
- **M6.** A loss of Redis is refilled from the node; what the records hold
  and the node lacks leaves. *How it is known:* Checked (the worlds with
  Redis emptied).
- **M7.** A lost message is repaired at the next message of the topic,
  which shows the gap. On Bitcoin Cash Node also at the store's next
  block. *How it is known:* Checked: the model loses messages, and lets
  the node mine one more block when the loss was the last message.
- **M8.** A mempool of N transactions larger than the room is taken whole.
  From a quiet node, a store that starts empty reads it `max 1 (ceiling
  (N / room))` times, and each reading adds a room. With w new
  transactions coming while one reading is out, each reading adds
  `room - w` at least, so `ceiling (N / (room - w))` readings take the
  node's first N. This needs w below the room, and fewer new transactions
  during one fetch than `batch`. *How it is known:* Sampled, on both
  nodes: N up to twenty times the room, quiet or with traffic, the newest
  listed first so that traffic takes what it can of each window.

### A mempool larger than the room

The machine never holds the whole list of what the store lacks. A reading
lists the node's whole mempool and what the store keeps. The machine
wants what fits, a room of ids, in the node's order, which is parents
first. It forgets the rest and owes a reading. That reading goes out once
the last wanted id is in a fetch. Its list then counts what was fetched as
the store's, and the next room of ids is wanted. The store's pool, outside
the machine, is what remembers the progress.

At the default bound (room 100,000, batch 1,000), a store that starts
empty against a Bitcoin Core node holding 300,000 transactions reads the
pool three times; with 300,001 to 400,000, four times. Traffic of a few
transactions a second, and a reading answered in a second or two, take a
few dozen ids of each window, which changes nothing.

What a reading costs the node, in the pinned sources:

- Bitcoin Core (`MempoolToJSON` in `src/rpc/mempool.cpp`): under the
  mempool's lock, `entryAll` sorts every entry by the transaction graph's
  order (`GetSortedScoreWithTopology` in `src/txmempool.cpp`), N log N
  comparisons, and the hex id of each is put in the answer while the lock
  is held. At 300,000 transactions the answer is about 20 MB of JSON.
- Bitcoin Cash Node (`MempoolToJSON` in `src/rpc/blockchain.cpp`):
  `queryHashes` copies the ids in the order of entry under the lock, with
  no sort, and the hex strings are made after the lock is released.

This was not timed on a node. The default should stay where it is. Four
readings in place of one happen only when a store starts far behind a
full mempool, and cost the node four sorts. A larger room raises, for
ever, the most that the machine may hold: `limit` is three rooms and a
fetch, about 45 MB at the default.

### How far Bitcoin Cash Node can differ, and for how long

The store's pool can hold transactions that the node no longer has. Each
of them was evicted for room or expired by the node, or spends from one
that was, and that happened after the store's last block. Nothing else
differs at rest.

The difference ends when the reading that the store's next block causes
is answered. Expiry takes 336 hours by default (`DEFAULT_MEMPOOL_EXPIRY`).
Eviction happens only when the mempool is full, which on Bitcoin Cash
Node, whose default mempool is ten times the largest block
(`DEFAULT_MAX_MEMPOOL_SIZE_PER_MB`), is rare. So in practice the
difference is the few transactions that a full mempool evicted since the
last block.

The store's own block is the trigger, not the node's `hashblock`: at that
moment the store has the node's tip, so the reading compares the two at
the same block.

### What a store behind its node sees, on Bitcoin Core

The store takes a block a moment after the node. Meanwhile a transaction
that the block confirmed is still in the store's pool and no longer in
the node's mempool. That is correct, not a difference: taking the block
takes it out. M3 is stated at rest, with the store at the node's tip.

Two effects of the gap are repaired where they happen, with no wait for a
later block:

- A reading taken while the store is behind does not list what the node
  confirmed. Taking that out of the store drags along what spends from
  it, which the node still has. Those are wanted again at once.
- The pool refuses a transaction that spends from a block that the store
  has not taken. It is tried again when the store's tip moves.

## What is assumed

- **A1.** Messages of one topic arrive in the node's order, with a counter
  that shows losses. *Why it holds:* ZeroMQ over one connection; the
  counter is the node's (`zmqpublishnotifier.cpp`).
- **A2.** The RPC answers the machine's questions in the order asked. *Why
  it holds:* One connection to the node, used in turn. The runner must
  keep it so.
- **A3.** The node lists its mempool parents first. *Why it holds:* Read
  in both sources (above). The machine fetches in that order, and so
  offers parents first.
- **A4.** A fetch that finds a transaction proves that the node had it
  when the fetch reached it. *Why it holds:* `getrawtransaction` reads the
  mempool first.
- **A5.** A new subscription is the only way the node can have lost its
  mempool without saying so. *Why it holds:* A node that restarts closes
  its sockets; the ZeroMQ client reports every end.
- **A6.** The pool takes a transaction whose parents are in it or
  confirmed at the store's tip and that conflicts with nothing in it. *Why
  it holds:* `Haskoin.Store.Fleet.Pool.Decide.offer`.

A message lost when it was the last of the topic stays unseen until the
next message. The owner accepted that: no clock looks for it.

## How it is known

### Checked: every order of events of small worlds

`Haskoin.Store.Mirror.Model` puts the real machine in a small world:

- a node of either kind that follows a script: take, replace, evict,
  expire, mine, take a block back, crash, stop cleanly, start;
- a ZeroMQ connection that can lose a message or break;
- an RPC whose answers come later, in order;
- a store that follows the node's chain and whose pool does what the
  fleet's pool does; it can restart, and Redis can be emptied.

It goes through every order of events. In every state it checks M1. In
every state at rest it checks M3 or M4. It fails on a cycle, which a
machine that asked on its own would make.

| Run | Worlds | States each | Time |
| --- | --- | --- | --- |
| `haskell-dev test Mirror`, `scripts/check-mirror.sh` | 25 small | 266 to 128,828 | 25 s |
| `scripts/check-mirror.sh longer` | 4 of five transactions | 41,108 to 1,387,712 | 2 to 3 min |

The script builds the machine and its model with GHC alone, without the
store.

Each rule was broken on purpose once, and a world failed:

| Rule broken | Worlds that failed |
| --- | --- |
| a change numbered at the reading's number taken as old | 8 |
| what a removal drags along not wanted again | 1 |
| refused offers not tried again | 8 |
| an id being fetched not wanted again when heard | 2 |
| nothing sent back after a new subscription | 12 |
| a failed question not ending the subscription | 4 |
| no reading at a block on Bitcoin Cash Node | 1 |

### Sampled

`Haskoin.Store.MirrorSpec` draws 300 random scripts of a larger world on
each node, each run in a random order of events, and checks what the
model checks. It also samples M1 and M2 on random inputs to the machine
alone, and runs 1,000 transactions through a machine with room for 50: it
never holds more than 20 ids, and none at the end. It also starts
stores empty against nodes of up to twenty rooms of transactions, quiet or
busy, and counts their readings (M8), in under two seconds.

### Tested

Named examples: the boundary of the sequence number, a change below it
after a reading, a removal during a reading, a reading after a lost
message and none after a block (Bitcoin Core), a reading at each block
(Bitcoin Cash Node), the order of sending back, a failed question, and a
removal that drags along what the node still has.

## What it does not cover

- The runner. The machine is not wired into the store yet. The wiring
  must keep A2, turn a failed RPC into `Failed`, and carry out `Remove`
  as a withdrawal from the pool and from the records.
- The real nodes. The facts above were read in their sources; the tests
  of the store against real nodes come with the wiring.
- Witness data. On Bitcoin Core two transactions with the same id can
  differ in their witness. The pool keys by id, as before.
