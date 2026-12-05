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
pool should hold exactly what the node's mempool holds.

The node tells the store what changes, over ZeroMQ. It answers questions
over its RPC. The store asks only when something happened, never on a
clock. It asks for three things: the node's whole list, some transactions,
and that the node take some back.

On Bitcoin Core the store is exact. Once the node is quiet, the store has
taken the node's last block, and the store's questions are answered, the
store's pool is the node's mempool, whatever ZeroMQ lost on the way.
Nothing more has to happen.

On Bitcoin Cash Node the node never says that a transaction left. So the
store reads the whole list at each block. Between two blocks, the store's
pool may still hold what the node evicted or let expire. That is the only
difference, and it lasts until the reading that the store's next block
causes is answered.

The machine holds at most a fixed number of ids, whatever the traffic.
A node's mempool larger than that is taken in windows, one reading each.

The store says that its mempool is in sync once it has taken in all that
its last reading of the node named, even while the node goes on taking
transactions (below, "When the mirror is in sync").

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
  jump means messages were lost. The first message of a topic in a
  subscription can bear any number, so it shows nothing of what came
  before it.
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
  a slow reader leaves, 1000 a topic by default on Bitcoin Core. A jump
  in the counter shows the loss, at the next message. The counter is the
  publisher's, not the subscriber's, so the first message that a new
  subscription hears has no number to follow: what the node published
  while the subscription was being made is lost without a trace
  (`zmqpublishnotifier.cpp`).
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
  if messages were lost before it, or it could not be read; `First` if it
  is the first of the topic in the subscription, whose counter shows
  nothing; `Unbroken` otherwise.
- `StoreMoved Forward` or `Back`: The store took a block, or took one
  back. Said once the move is complete, when the pool is as the move left
  it.
- `PoolLost`: The store's pool was emptied, as when Redis is lost. The
  records hold it still.
- `Listed`, `Fetched`, `SentBack`: The answers to the machine's questions,
  with the number of the question.
- `Failed`: A question got no answer.
- `Unread n`: The node answered reading `n`, and the store could not read
  its own side of it, what it keeps, because its tip moved meanwhile.
- `Offered id Taken`, `InBlock` or `NotTaken`: What the pool did with an
  `Add`. `InBlock` is an offer that a block of the store's view already
  holds: the store took that block after the node answered for the
  transaction (it lags the node's mempool), or still holds a block that
  the node took back (it leads the node's chain), whose take-back, a move
  of the tip, owes the reading that offers the transaction again. It owes
  nothing, and the machine does not fetch that id again until the store's
  tip moves: only a move changes the view, and until then the answer
  would be the same.
- `NotRemoved id`: The pool could not carry a `Remove` out now, because a
  move of the tip held it. Nothing changed.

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
  that the answer can be placed among the messages, and whether the first
  message of the subscription came meanwhile, with its number.
- the fetch out: At most one, of at most `batch` ids.
- the sending back out: At most one. No reading starts while it runs, or
  the reading would take out what is about to be sent.
- wanted: Ids to fetch, in the order they came.
- refused: Ids the pool refused, to try again.
- in a block: Ids whose offer a block of the store's view held, not
  fetched again until the store's tip moves.
- named: Ids that the last reading named and that are not taken in yet
  (below, "When the mirror is in sync").
- in sync: Whether the machine has been in sync since it last was dirty.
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
   - `First`: a reading made after this message is made sure of, at the
     least cost (below, "The first message of a subscription").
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
     (restoring), or leaves (mirroring), but only if the node's chain was
     the store's while it listed (below, "A reading while the node
     mines"); otherwise nothing is sent back or taken out, and the
     reading, with its reason, is owed at the next move. A reading made
     meanwhile leaves that owed, and while a restoring is owed so, the
     first reading on the tip restores, whatever it was made for: a
     store whose first reading came while its node had a block more, and
     whose next was a mirroring, took out as not in the node the pool
     that the node had lost, until 2026-12-05;
   - what leaving drags along, and the node still has, is wanted again;
   - what is wanted is in the order of the list, ahead of what was wanted
     before and that the list does not name, and is what the machine
     must take in before it is in sync;
   - if the first message of the subscription came while it was out, and
     the reading may have been made before it, a mirroring reading is
     owed.
4. **A fetch is answered.** What the node still had is offered, in the
   order of the question, so parents first. What it no longer had is left
   alone: a removal or a block says why. It is taken in all the same: it
   is gone from the node.
5. **The pool refuses an offer.** The id is kept, and wanted again when
   the pool takes another transaction or the store's tip moves. Those are
   the only two events that can make the pool take it. The refusal also
   owes a mirroring reading at the next move (below, "What the machine
   could not apply").
6. **A sending back is answered.** What the node refused leaves, and a
   mirroring reading is owed, to offer again what that dragged along. A
   transaction whose body the store no longer has, in its records or in
   the pool at the fleet tip, was not sent (`Unsent`): only a move of the
   tip takes one out of the pool behind the keeper, and the move owes its
   own reading, so nothing leaves and nothing more is owed.
7. **A question fails.** The machine is as after `Unlinked`, and says
   `Resubscribe`. The next `Linked` restores.
   **The store cannot read its side of a reading** (`Unread`). Nothing is
   wrong with the node: the reading is dropped and owed again, for the
   same reason, at the next move (below, "A reading that the store cannot
   read").
8. **The store's tip moves.** Refused ids are wanted again. Taking a
   block back owes a mirroring reading, on both nodes (below, "After a
   reorganisation"). On Bitcoin Cash Node every block owes one, and that
   one is the reading: there are not two.
9. **The pool refuses a removal.** A move of the fleet's tip holds the
   pool, which refuses every other change until the move is done and its
   transactions have left. A move that holds the pool ends in a move of
   the tip, so the machine owes a mirroring reading at the next move,
   which lists the transaction again if the store still keeps it.
10. After every input, if linked: fetch what is wanted if no fetch is
   out and no reading is out or owed at once, then ask for an owed
   reading if none is out and nothing is being sent back. The fetch goes
   first so that a reading owed because ids did not fit goes out as soon
   as the last of them is asked for. Under steady traffic a fetch is
   nearly always out: a reading that waited for none to be out would
   never come, and a mempool larger than the room would never be taken
   whole. A fetch waits for a reading out or owed at once, so that the
   list puts its ids in order before any of them is offered (below).
11. Then the machine is in sync if it is not dirty and either was in sync
   before or has taken in all that its last reading named and nothing is
   being sent back; otherwise it is not.

### When the mirror is in sync

The store says that its mempool is in sync (`synced` of `/health`) once
everything that its last reading named is taken in. The reading names
what the node listed and the store lacked, with what was heard during
the reading laid on top. An id is taken in when it was fetched and
offered to the pool, whatever the pool answered (taken, in a block of
the store's view, or refused), or when the fetch found it gone from the
node, or when the node said that it left. What the node sent back for a
restore must be answered too. From then on the store holds the node's
mempool as that reading showed it. What the node takes after that is
fetched as it comes and leaves the mirror in sync. Whatever makes the
machine dirty (a lost message, a reading owed or out, ids that did not
fit, something that waits for the next block) ends it, until the next
reading is taken in.

This is not the rule of an idle moment. The rule before it waited for an
instant with nothing to fetch, nothing refused, no fetch out and nothing
sent back (`isQuiet`). A node that takes transactions without a pause,
some sixty a second, leaves a fetch out at almost every instant, so a
store could wait tens of seconds for that instant, or for ever. The
model shows it (below, "Unceasing traffic").

The cases that the rule has to think about:

- **An id that waits for its parent, and the parent is in the same
  reading.** The node lists its mempool parents first, and the machine
  wants the ids of the list in that order, ahead of what came during the
  reading. No fetch goes out while a reading is out or owed at once. So
  the parent is offered before the child, in the same fetch or an earlier
  one, and the pool takes both. Before this, on Bitcoin Cash Node, an id
  announced during the reading was fetched before the reading's answer,
  ahead of the parents that the list then named. The pool refused it,
  and the refusal kept the mirror dirty until the next block.
- **An id whose parent is not in the reading.** The parent is in the
  store's pool, and the child is taken. Or it is confirmed in a block
  that the store has not taken, or the pool lost it without a word. Then
  the pool refuses the child. The refusal keeps the mirror dirty until
  the store's next move, which offers it again and reads the mempool
  again (below, "What the machine could not apply").
- **Ids heard during the reading.** On Bitcoin Core, what was added
  after the list's number is part of what the reading shows, and is
  named. On Bitcoin Cash Node, an id announced during the reading is
  named if the list holds it. Otherwise it came after the list and is
  fetched as it comes, like anything after the reading.
- **An id that leaves the node after the list, and comes back.** On
  Bitcoin Core its `R`, numbered at or above the list's number, takes it
  out of what the reading names, and its new `A` wants it as an arrival
  after the reading. Until that `A` is heard, the store says that it is
  in sync without it, as it does for anything that the node takes after
  the reading.
- **The cap of wanted ids.** What does not fit is not named. It owes the
  next window (`drained`), which makes the mirror dirty, as before, until
  the reading of that window is taken in.
- **A reading that only removes.** It names nothing to fetch, and the
  mirror is in sync once it is taken, unless something is sent back.
- **Bitcoin Cash Node's silent removals.** As before: what the node let
  go silently since the last reading may still be in the store's pool
  (below, "How far Bitcoin Cash Node can differ"). An id named and then
  let go is found gone by its fetch, and is taken in.

`isSynced` is the latch; `isQuiet` keeps the old predicate, which only
the model uses, to show that it fails.

A third reading, `isIdle`, is for the tests. It says that the machine
waits on nothing of its own: it is linked, no request is out, no reading
is owed at once, and nothing is left to fetch. The machine has no clock,
so an idle machine changes the pool again only when the node or the
store's tip gives it a new input. A test against a real node reads it,
with the queues of the store's thread, through `runnerRest`: a keeper
whose mirror is at rest at the node's best block, with the same pool as
the node, has the node's mempool for as long as the node does nothing.
That is a proof that the test can check at once, where it once waited
two seconds to see that nothing changed (`converges` of
`Haskoin.Store.MempoolSpec`).

## What is guaranteed

- **M1.** The machine never holds more than `limit` ids: five times its
  room and two fetches. *How it is known:* By construction: every growing part is a
  `Capped`, whose only insert refuses when full. Sampled: a burst of ten
  times the limit, and random inputs.
- **M2.** Every question answers an input. Nothing is asked on a clock.
  *How it is known:* By construction: `Input` has no time. Sampled: from
  any state reached by random inputs, answering its questions from a quiet
  node ends them within 20 answers. Checked: no cycle in any world.
- **M3.** Bitcoin Core, at rest: the store's pool is the node's mempool,
  and nothing is in the records alone. At rest includes the store's next
  move when something that the machine could not apply waits for it (a
  refused offer or removal, "What the machine could not apply"): until
  then the pool can lack what the pool refused. Short of what the pool
  lost behind the keeper, as when its keys are deleted from Redis, and that
  nothing touched since: no reading, and no offer of it or of what spends
  from it. Nothing tells the machine of such a loss. *How it is known:*
  Checked, in every order of events of the small worlds. Sampled, in random
  scripts of a larger world.
- **M4.** Bitcoin Cash Node, at rest: the store's pool holds the whole
  mempool, short of a loss behind the keeper as in M3, until the next
  block. What else it keeps the node let go silently after the store's
  last block, and after the last reading was asked for: an eviction, an
  expiry, or what a block took out (a conflict, or a child of a transaction
  that a reorganisation did not bring back) when the node took that block
  back before the store took it. *How it is known:* Checked and sampled as
  M3.
- **M5.** After a crash of the node, what the store keeps and the node
  lacks is sent back, oldest first and parents first; what the node
  refuses leaves. *How it is known:* Checked (the worlds with a crash);
  tested (the named example).
- **M6.** A loss of Redis is refilled from the node; what the records hold
  and the node lacks leaves. *How it is known:* Checked (the worlds with
  Redis emptied).
- **M7.** A lost message is repaired at the next message of the topic
  that the store hears: its counter shows the gap, or it is the first of
  the subscription, after which a reading comes. No loss stays unseen
  once a later message comes, on either node, the losses of a new
  subscription included. On Bitcoin Cash Node also at the store's next
  block. *How it is known:* Checked: the model loses messages, gives the
  first message that each subscription delivers as `First` whatever was
  lost before it, in every world (so in every world with a loss, a loss
  before the first message is among the orders gone through), and lets
  the node mine one more block when the loss was the last message.
  Tested against both nodes: a proxy drops the first message of the
  session, then a later one.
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
ever, the most that the machine may hold: `limit` is five rooms and two
fetches, about 75 MB at the default, never reached together.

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
  Cash Node, a mirroring reading is owed when the answer comes.
- **No reading out or owed**: the last reading came before the message. On
  Bitcoin Core, if `s <= q` for that reading, no change came between them,
  and nothing can have been lost. Otherwise, and always on Bitcoin Cash
  Node, a mirroring reading is owed.

A mempool larger than the room keeps its windows: the reading owed for
the next window is a reading made after the message, so the first message
adds none, and a reading that it makes owed lists what the store lacks, as
any reading does. Nothing starts over.

The machine is linked a moment after its subscription in the store (once
the store keeps the pool and has the node's tip): a first message heard
before that is seen by the restoring reading of the link, and the runner
forgets it.

*The cost.* At most one reading more for each subscription, which comes
when the store starts, after the node restarts, after a failed call, or
after a ZeroMQ connection breaks: rare events. On Bitcoin Core it is
usually none: the restoring reading comes first, and the first `A` or `R`
after it carries its number exactly when no change came between, as on a
quiet node; a block between them takes numbers in silence and costs the
one reading. On Bitcoin Cash Node it is always one, at the first `hashtx`.
A reading costs what "What a reading costs the node" says above: on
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

### After a reorganisation

When the store takes a block back, the move of the fleet's tip puts the
block's transactions back into the pool from the store's own data, all of
them, judging none, so that none is missing while the node is asked. The
node takes them back into its mempool too, but not all: Bitcoin Core
keeps out a spend of a coinbase that is no longer mature, and both nodes
keep out one whose input the new branch spends. What the node says of
them it says when it reorganises, before the store's move: Bitcoin Core
an `A` and an `R`, Bitcoin Cash Node nothing that says which. At that
moment those transactions are still confirmed for the store, and taking
them out does nothing. So the reading that the move back owes, taken once
the move is complete, is what takes them out, and what takes in whatever
else the node now holds.

So the pool can hold, for the time of one reading after a
reorganisation, transactions that the node has already dropped. If that
reading's removals come while the next move holds the pool, the pool
refuses them (`NotRemoved`), and the reading at that move takes them
out. Before that rule, a removal refused so was taken as done, and the
pool kept for good a payment that the node had dropped: the integration
test of a payment that its node forgot found it, and the model then
failed two worlds (below).

### What the machine could not apply

One rule: what the machine could not apply to the pool owes one
mirroring reading at the next move of the store's tip, however many
refusals came before it. That is an offer that the pool did not take,
for any reason (an input that neither the pool nor the store's tip has, a
conflict with what the pool holds and the node dropped, a move that held
the pool), and a removal that a move held off (`NotRemoved`).

- **Why.** An offer that the pool refuses is a transaction that the node
  holds and the pool lacks: a difference that the machine sees itself.
  Tried again at the move alone, it is taken when the store was merely a
  block behind, its input confirmed in the block that the store had not
  taken; the model's world "a block of what the node never had" fails
  without that try. But if the pool lost what it spends, as when its keys
  are deleted from Redis behind the keeper, it would be refused at every
  block for ever, and the pool would hold fewer transactions than the
  node, which neither node's guarantee allows. The reading lists what
  the pool lacks, and takes it.
- **Not at once.** A reading at the refusal would be wasted when the
  store is a block behind, which is the ordinary case: the offer would be
  refused again. The next move is the import of that very block, a moment
  later.
- **The bound.** The pool can lack a transaction so refused until the
  store's next move: within a second when it was a block behind; until
  the next block when the pool lost what it spends.
- **The cost.** On Bitcoin Core, one reading at each block during whose
  import something was refused; on Bitcoin Cash Node nothing more, since
  every block owes a reading already. A reading is `getrawmempool false
  true`, every id of the node's mempool, about 70 bytes each in JSON
  (some megabytes for a full mempool of mainnet), and the list of what
  the store keeps, read from its records and the pool.

### A reading that the store cannot read

A reading sets the node's ids against what the store keeps: its records
and the pool at the fleet tip, read when the answer comes. If the fleet
tip moves during that read, the pool's read stops (`TipMoved` of
`Haskoin.Store.Fleet.Redis`), and the machine hears `Unread`: it drops
the reading, and owes one for the same reason at the next move of the
tip, which the moving tip brings. The subscription stays.

- **Why not a failure.** The runner told it to the machine as `Failed`,
  a question with no answer. The machine then ended the subscription,
  and the reading after every new subscription restores a mempool that
  the node may have lost: it gave back to the node what the node lacked.
  One run of `IntegrationSpec` on Bitcoin Cash Node, under load, saw it:
  a reorganisation left out of the node's mempool a payment whose
  coinbase was no longer mature, the store's pool took it back with the
  abandoned block, the fleet tip moved while the next reading read the
  pool, and the restore that followed gave the payment back to the node,
  which took it, its coinbase mature again three blocks later. The store
  kept for good what its node had forgotten.
- **Why at the move.** The tip moved, so a move comes, and a reading
  made before it would list the store at a tip that is no longer the
  fleet's. A store whose member stopped taking turns, as when its health
  checks fail, can keep reading a tip that another store moved: each
  read would fail again, and a reading at once would ask the node for its
  whole mempool in a loop.
- **The model.** The disturbance "the store's tip moves while it reads
  its pool" (`TipMoves`), only when a move is due, and a check: a restore
  gives nothing back unless something happened since the last restore
  that may hide a restart of the node (the store started, the connection
  was cut, a question failed, the node went down). The world "a payment
  that the node does not take back, read while the tip moves" fails on
  both nodes when `Unread` is taken as `Failed`.

### What a store behind its node sees, on Bitcoin Core

The store takes a block a moment after the node. Meanwhile a transaction
that the block confirmed is still in the store's pool and no longer in
the node's mempool. That is correct, not a difference: taking the block
takes it out. M3 is stated at rest, with the store at the node's tip.

Two effects of the gap are repaired where they happen, with no wait for a
later block:

- A reading taken while the store is behind does not list what the node
  confirmed. Such a reading takes nothing out (next section).
- What leaves the store drags along what spends from it, which the node
  may still have. Those are wanted again at once.
- The pool refuses a transaction that spends from a block that the store
  has not taken. It is tried again when the store's tip moves, and the
  refusal owes a reading at that move.

### A reading while the node mines

A list of the node's mempool says that a transaction is absent. Absent
means dropped only if the node's chain was the store's when the list was
taken. If the node was ahead, absent may mean confirmed in a block that
the store has not taken yet. Taking such a transaction out told the
clients of `/events` that it left the mempool, when the next block
confirms it, and the store answered 404 for it until that block came.
One run of `EndToEndSpec` on Bitcoin Cash Node saw it: a reading asked
at one move was listed after the node mined the next block.

So the runner reads the node's best block just before and just after
the list, in the same batch of calls, which both nodes run one after
the other in their order (`readPool` of `Haskoin.Store.Mirror.Node`).
The listing is at the tip (`onTip` of `Listing`) when both are the
fleet tip that the machine was last told of. A reading that is not at
the tip:

- takes nothing out and sends nothing back for what the node lacks;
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

The pool is one, in Redis, and one store writes it: the keeper, which
holds the lease (`Haskoin.Store.Fleet.Lease`). Only the keeper runs the
machine, and the pool it writes is its own node's mempool. Every other
store follows its node's blocks only.

The lease is taken or renewed at each turn of the store's member, the
two-second turn on which every store already reports its blocks to the
fleet. It reads nothing of the node. It bounds how long the pool goes
without a keeper once its keeper dies: the length of the lease (ten
seconds) and one turn of another store. A keeper whose store is unwell
takes no turn; it lets the keeping go when the lease it last renewed runs
out, by a timer of that length, because by then another store may keep.

### What feeds the machine

| Input | From |
| --- | --- |
| `Linked` | the store keeps, its link has subscribed, and it has had the node's best block once since it started |
| `Unlinked` | the session ended, or the store no longer keeps |
| `Heard` | `sequence` on Bitcoin Core, `hashtx` on Bitcoin Cash Node; a skipped counter is `Broken`, the first message of the topic in the session `First` (`HeardFirst` of `Haskoin.Store.Node.Link`) |
| `StoreMoved` | the fleet tip moved: `Back` if the blocks between abandoned any, or cannot be read |
| `PoolLost` | the member counted a refill: Redis lost its data, or the pool started again |
| `Listed`, `Fetched`, `SentBack`, `Failed` | the worker that makes the machine's calls, one at a time, in order (A2) |
| `Unread` | an answer to a reading whose side of the store the moving fleet tip stopped (`TipMoved`) |
| `Offered` | whether the pool took an `Add` |
| `NotRemoved` | the pool refused a `Remove` while a move of the tip held it (`poolWithdrawNow`) |

The machine is linked only once the store has had the node's best block.
Before that, while the store takes the node's chain, the pool is at a tip
far below the node's mempool and could place almost none of it, and each
move of the tip would fetch it all again.

### What it carries out

- `Ask`: the worker calls `getrawmempool` (with `false true` on Bitcoin
  Core), `getmempoolentry` and `getrawtransaction` of each id in one batch,
  or `sendrawtransaction` in one batch with no limit on the fee (each was
  in a mempool already). A call that fails is `Failed`.
- `Resubscribe`: the session of the link ends, and the link makes another.
- `Add`: an offer to the pool, with nothing judged (`memberOffer`), and
  the transaction recorded in the store's database if the pool took it,
  with the time at which the node took it into its mempool (below, "The
  time of a transaction of the pool").
  The offer says what became of the transaction (`OfferResult`): `Pooled`,
  and a record is written, which the machine hears as `Taken`; `InBlock`,
  which it hears as `InBlock`: a block of the store's view has the
  transaction, nothing enters the pool, nothing is recorded and nothing
  is owed; and `Orphaned`, `Coinbase` and `Again`, which it hears as
  refused (`NotTaken`).
- `Remove`: a withdrawal from the pool with what spends from it, and the
  record deleted. If a move of the tip holds the pool, nothing is changed,
  and the machine hears `NotRemoved`.

While the store keeps, its records follow the fleet tip: a move deletes
the records of what the blocks confirmed, and records what an abandoned
block gave back to the pool.

### The store's pool, as the machine sees it

A reading lists what the store keeps: its records and the pool at the fleet
tip, each once (`kept`). It is the union always, a take-over too: a store
that takes the keeping has records from when it last kept, and the pool
that the last keeper left. The pool does not win over the records, because
a Redis restored from an older snapshot is not empty, and would delete the
records that exist for exactly that case. The cost: a transaction that the
node evicted or let expire, still in the new keeper's records, is sent back
and may be taken again, as a wallet that rebroadcasts would have it taken.

### Which tip the guarantees speak of

The pool in Redis is at the fleet tip, the newest block that every live
store took. So M3 and M4 speak of the fleet tip: at rest means also that
the fleet tip is the node's tip.

The keeper's node, and the keeper's own database, can be a block ahead of
the fleet tip while another store has not taken that block. Then:

- A reading leaves out of `kept` what the keeper's database has in a block,
  so a transaction that the node confirmed is not taken for one that the
  node dropped. The pool keeps it, as it must at its tip, until the fleet
  tip moves to that block and takes it out.
- A fetch that finds nothing, because a block confirmed the transaction
  after the node announced it, offers nothing, even while the fleet tip is
  behind that block. The pool lacks the transaction until the fleet tip
  moves to the block, which confirms it: the same difference as for a
  transaction that the node took and confirmed while the stores were
  apart, gone at rest, when the fleet tip is the node's.

So the pool does not drop early a transaction that the keeper has in a
block, and holds nothing that the node did not have in its mempool. The
pool once filled that gap from the keeper's database, with the store's
clock for the time; on Bitcoin Cash Node, which announces every
transaction of a block, it put into the pool transactions of a block that
the node never had in its mempool.

### The time of a transaction of the pool

The rule: a transaction that the mirror takes from the node carries the
node's time; a transaction that a move of the tip puts back carries the
time of that move.

A transaction of the pool has the time at which the node took it into its
mempool: `time` of `getmempoolentry`, asked in the same batch as the
transaction itself, so it costs no call more (`fetchTxs` of
`Haskoin.Store.Mirror.Node`). A transaction that the node says is not in
its mempool, by either call, is not offered. The time is the node's in
both nodes, in seconds: the time of its entry (`CTxMemPoolEntry`), kept
across a restart in `mempool.dat`. So every store, and every fleet, that
follows a node gives the same time, which orders the pool's lists and is
`block.mempool` of the answers. Each store's own clock gave it before,
and two fleets that followed one node, as in `EndToEndSpec`, differed by
a second.

A transaction that a reorganisation brings back into the pool still has
the time of the move of the fleet tip, by the clock of the store that
moved it: the move puts it back from the store's own data, so that the
pool does not lack it for a moment, before the node is asked anything.
The node gives it a time of its own (Bitcoin Core the time of its return,
`MaybeUpdateMempoolForReorg`; Bitcoin Cash Node the same for the
transactions of the blocks, and their old time for those of the mempool,
`updateMempoolForReorg`). That is a clock read at the moment of the
reorganisation too, and the store's at its own move is the same kind of
value, a moment apart: re-timing those transactions after the move would
take a new operation of the pool, rewriting bodies, entries, the index of
times and the records in the most delicate path of the fleet, for an
exact second on a rare event. Two fleets that follow one node may differ
by that moment on such a transaction (`EndToEndSpec` compares two, and
its abandoned blocks are empty).

The store's clock is still used for that, for the time of the records of
what a move gave back, and for `/health`: the age of the newest
transaction of the pool and of the best block, against the store's clock.

### What the stores tell `/health`

The keeper says how its mirror stands, and writes it to Redis, for as long
as a lease, each time it changes. The others read it at each turn. A pool
that no store keeps is not in sync, and dirty. The mempool is never unknown.

The `mempool` section of `/health` shows (`MempoolHealth` of
`Haskoin.Store.Data`, in haskoin-core):

| Field | Meaning |
| --- | --- |
| `dirty` | the machine is dirty, or not linked |
| `synced` | not dirty, and the machine has been in sync since it last was dirty: it took in everything that its last reading named, whatever the node took after it |
| `primed` | has been synced since the store started |
| `known` | ids wanted or in a fetch |
| `held` | ids that the machine holds (M1) |
| `text` | the same, for people: whether the shared mempool holds what the node's holds, whether it may have missed some, and how many transactions are on the way |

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
  as it is, by the id of the proof or by that of its transaction.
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

The machine has no clock input. The runner reads nothing on a clock. Two
waits remain, neither of which reads the node: the member's two-second
turn, which renews the lease; and the timer of a lease's length, which
lets the keeping go when the turns stop. The link gathers the ZeroMQ
messages of a burst without a timer: it takes all that is queued at once,
and what comes while the store handles one batch is the next (`hearNode`
of `Haskoin.Store.Node.Link`). Until 2026-12-05 it waited twenty
milliseconds after the first message of each batch.

## What is assumed

- **A1.** Messages of one topic arrive in the node's order, with a counter
  that shows every loss between two messages of one subscription. *Why it
  holds:* ZeroMQ over one connection; the counter is the node's
  (`zmqpublishnotifier.cpp`). What was lost before the first message of a
  subscription no counter shows, and the machine reads after that message
  instead ("The first message of a subscription").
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
  expire, mine, take a block back, crash, stop cleanly, start; what
  leaves its mempool takes along what spends from it at any depth,
  whatever the order of the mempool (a parent that a block taken back
  returns comes after a child that stayed);
- a ZeroMQ connection that can lose a message or break;
- an RPC whose answers come later, in order;
- a store that follows the node's chain and whose pool does what the
  fleet's pool does: a block taken back puts all its transactions back,
  judging none; it can restart, and Redis can be emptied;
- in every world, a move of the store's tip that holds the pool while up
  to three other steps come, and refuses the machine's changes
  meanwhile; other moves are one step, so that the worlds stay small;
- a pool that loses a transaction with what spends from it, with nothing
  to tell the store, when the node takes a child of it later. The pool may
  lack it at rest if nothing touched the loss since: no reading taken, and
  no offer of it or of what spends from it. A child that the node takes
  may come and go before its fetch, or be in the mempool already; and, once
  the script is done, one more block when a reading waits for the next
  move;
- a node that does not take back into its mempool a transaction of a
  block taken back, as Bitcoin Core does not take back a spend of a
  coinbase that is no longer mature;
- a reading that the node carries out after it mined a block that the
  store has not taken: the answer carries the node's chain, set against
  the store's tip when the answer comes, as the runner does;
- a reading whose side of the store cannot be read, because the store's
  tip moves meanwhile, when a move is due;
- an offer of a transaction that a block of the store's view holds,
  answered `InBlock` as the fleet's pool answers it, around the block of
  a payment with a child: offered after the store took the block, and
  offered again by the node after it took the block back, while the
  store still holds it.

It goes through every order of events. In every state it checks M1,
that no transaction is taken out as lacking in the node when the node
had confirmed it at the moment it listed its mempool, that a restore
gives nothing back without a cause: something since the last restore
that may hide a restart of the node, and that the machine never says
that it is in sync while the pool lacks an id of the last reading that
it took. That is an id that the node listed and the store's pool
lacked, and that the node has had ever since it listed it. It does not
count if the pool holds it, a block of the store's view holds it, or the
pool lost it without a word. Nor if it left the node after the listing,
even when the node took it back before the answer came, as a transaction
evicted for room and relayed to the node again. On Bitcoin Core the store
hears its `R` and its new `A` after the listing's number, and the new `A`
is an arrival after the reading, fetched as it comes, like any other. In
every state at rest it checks M3 or M4. It fails on a cycle, which a
machine that asked on its own would make.

| Run | Worlds | States each | Time |
| --- | --- | --- | --- |
| `haskell-dev test Mirror`, `scripts/check-mirror.sh` | 35 small | 368 to 137,352 | 40 s |
| `scripts/check-mirror.sh longer` | 6 of five transactions | 44,136 to 1,307,466 | 3 min |

The script builds the machine and its model with GHC alone, without the
store.

Each rule was broken on purpose once, and a world failed:

| Rule broken | Worlds that failed |
| --- | --- |
| a change numbered at the reading's number taken as old | 8 |
| what a removal drags along not wanted again | 1 |
| refused offers not tried again | 8 |
| an id being fetched not wanted again when heard | 2 |
| nothing sent back after a new subscription | 14 |
| a failed question not ending the subscription | 4 |
| no reading at a block on Bitcoin Cash Node | 2 |
| the first message of a subscription taken as following the last | 6, on both nodes |
| a removal that the pool refused during a move taken as done | 0, 10 |
| a refused offer owing no reading at the next move | 20 |
| a reading taken while the node's chain was not the store's taking out what the node lacks | 2 and 3 |
| a reading that the store could not read taken as a failure of the node (`Failed`) | 2 |
| in sync without waiting for what the reading named | 35 |
| what the reading named, less what was wanted before it | 29 |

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
instant with nothing on its way, so the rule before it never said so.
With fetches let out during a reading, Bitcoin Cash Node never came to be
in sync: a child announced during the reading was offered before its
parents and refused.

### Sampled

`Haskoin.Store.MirrorSpec` draws 300 random scripts of a larger world on
each node, each run in a random order of events, and checks what the
model checks. Three runs on which it once failed, each a fault of the
model, are kept beside it as examples: a transaction that left the node
after its listing and came back, a loss of the pool that nothing touched,
and a block that the store never took. It also samples M1 and M2 on random inputs to the machine
alone, and runs 1,000 transactions through a machine with room for 50: it
never holds more than 20 ids, and none at the end. It also starts
stores empty against nodes of up to twenty rooms of transactions, quiet or
busy, and counts their readings (M8), in under two seconds.

### Tested

Named examples of the rule of being in sync: at once after a reading that
names nothing to fetch; not while a named id is wanted, asked for or
offered; an id gone from the node taken in by its fetch; in sync while
what came after the reading is fetched; not once dirty, until the next
reading is taken in; and no fetch while a reading is out, then the
reading's ids in its order.

Named examples: the boundary of the sequence number, a change below it
after a reading, a removal during a reading, a reading after a lost
message and none after a block (Bitcoin Core), a reading at each block
(Bitcoin Cash Node), the order of sending back, a failed question, a
reading that the store could not read (on both nodes), a
removal that drags along what the node still has, and each case of the
first message of a subscription: no reading on Bitcoin Core at or below
the last reading's number, one above it or for a block, one on Bitcoin
Cash Node, the same placed against a reading out, none added to a reading
owed, and the windows of a large mempool kept.

## What it does not cover

- Witness data. On Bitcoin Core two transactions with the same id can
  differ in their witness. The pool keys by id, as before.
- What another store's node has. Only the keeper's node is mirrored; a
  store that is not the keeper may follow a node whose mempool differs.
