# The mempool: one pool in Redis

How the stores of a fleet keep one mempool in Redis, and why the design
holds. This page is the home of the pool: its keys, its versions, the
put, what a move of the tip does to it, and how a request reads it. What
the stores of a fleet share is in [one-fleet.md](one-fleet.md), how the
keeper is chosen in [keeper.md](keeper.md), and how the keeper follows
its node's mempool in [mempool-mirror.md](mempool-mirror.md). This page
describes the code; it is not part of the package.

## In short

Stores that answer from the same block must also answer from the same
mempool. So the fleet keeps one mempool in Redis, the pool, and every
answer reads it. The pool is the mempool of the node, mirrored: one
store, the keeper, follows what its node says of its mempool and writes
it to the pool, and judges nothing, since the node did
([mempool-mirror.md](mempool-mirror.md)). The node is the only memory of
the mempool: when Redis loses the pool, the keeper reads it from the node
again, and no store keeps a copy of its own. The pool is always
valid on top of the tip, and the two change together. Between two blocks
the pool only grows: each write of the keeper is one native transaction of
Redis that adds to it and overwrites nothing, under a new **version**, and
a request reads every part of the pool at the one version that it took
with the tip. So an answer is of one block and one moment of the pool,
whatever the keeper writes while it is made. The cost: a store without
Redis knows nothing of the mempool, and is unhealthy. The tests hold the
pool to sums worked out again from its transactions, to a model of the
fleet, and to real nodes. The [weak points](#weak-points) are near the
end.

## Words used here

The shared words (store, fleet, the pool, the tip, view, decision, turn and
others) are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **keeper** | The one store of the fleet that writes the pool and moves the tip ([keeper.md](keeper.md)). |
| **tenure** | The keeper's current spell of keeping: its name and a random word, which every write of the keeper names. A write whose tenure is not the one in Redis writes nothing: that check is the **fence** ([keeper.md](keeper.md#words-used-here)). |
| **put** | The keeper writes transactions of its node's mempool into the pool, each with the outputs that it spends. Nothing is judged. |
| **rival** | A transaction of the pool that spends an output that another one also spends: one being put, or one of a block. |
| **orphan** | A transaction that spends an output that the keeper finds neither in its view at the tip nor in the pool. A parent is missing, and it is not put yet. |
| **replaced** | Lost its output to another transaction: one put in its place (by fee), or one of a block. |
| **withdraw** | Remove a transaction from the pool unconfirmed, with everything that spends from it. |
| **live** | A store whose report of its blocks was accepted in the last ten seconds ([keeper.md](keeper.md#words-used-here)). |
| **one write at a time** | The keeper makes its writes to the pool one after the other (`writing` of `Haskoin.Store.Fleet.Member`): a put, a withdrawal, and a move of the tip. |
| **the floor** | The right of the store that moves the tip to have the builders of the xpub cache wait ([concurrency.md](concurrency.md), "The floor"). Not the same as the lowest readable version below. |
| **version** | A number of the pool's counter (`pool:ver`): each write of the keeper takes the next one. A version names one state of the pool, which never changes once written. |
| **life** | The versions at which a transaction entered and left the pool, in turn (`pool:life`). It is in the pool at a version when an odd number of them are at or below it. |
| **posting** | A line of a sorted set that says what one transaction does at one address or to one category of tokens: what it spends there and what it pays. Sums are made from postings when they are read. |
| **published** | The version that requests take (`pool:published`). A write ahead of it is not seen by any request until a move publishes it. |
| **lowest readable version** | `pool:floor`: the version at which the oldest of the last three tips began. A request may read the pool at any version from there up to what is published. |
| **clean-up** | The removal, after a move, of what left the pool below the lowest readable version. |
| **abandoned block** | A block that a reorganisation dropped from the chain. |
| **restart** | The pool is emptied and the tip moved, when no store can say what the blocks did. |

## What Redis holds

- **The tip** (`fleet:tip`): the block that every store answers from.
- **The pool**, in a few keys of fixed names (`Haskoin.Store.Fleet.Pool.Layout`):

  | Key | What it holds |
  | --- | --- |
  | `pool:tx` | the record of each transaction: the time it first entered a mempool, the outputs that it spends, its body, and what it does at addresses and to tokens. Written once. |
  | `pool:life` | the life of each transaction: its versions, in decimal, separated by spaces |
  | `pool:addr` | the postings of every address, in one sorted set ordered by bytes: the address, the time (newest first), the transaction, and what it does there |
  | `pool:cat` | the postings of every category of tokens, the same way |
  | `pool:spent` | the inputs of the pool, by the output that each spends: the output, the transaction, the number of the input |
  | `pool:time`, `pool:ids` | every transaction by its time, for the list of the pool, and by its id, for a lookup by the first bytes of an id and for the keeper's list of the pool's ids at a reading, a piece at a time. One order cannot serve both: a sorted set orders by bytes only among members of equal score. |
  | `pool:addrs` | the addresses that have postings, for the cache of xpubs to ask which of its addresses the pool touches |
  | `pool:died` | each transaction that left, by the version at which it last left, for the clean-up |
  | `pool:ver`, `pool:published`, `pool:floor`, `pool:tips` | the counter, the version that requests take, the lowest readable version, and the versions at which the last three tips began |
  | `pool:epoch` | the word of the counter: the tenure of the keeper that first counted, set once. A Redis that lost its data counts again from one under another word, so a version taken before never names a state of after. |
  | `pool:changed` | for each address (`a` and the address) and each category (`c` and the category) that a transaction born or dying touched, the version at which that last happened, written by the keeper in the same batch |
  | `pool:memo` | the folds that readers keep of a busy address or category, each under the version of its last change ("Folds kept for each change", below) |

  Nothing of the pool is overwritten or deleted between two blocks, but
  the last two keys, which no read needs to be right: a put adds a
  record, postings and a version to a life, and a withdrawal adds a
  version to lives. A request that reads at version V sees each
  transaction whose life says that it was in the pool at V, and the same
  bytes whatever the keeper wrote after V, until the clean-up removes what
  left below the lowest readable version. The rule of a life is written
  once in Haskell (`alive`) and once in Lua (`pool.alive` of `pool.lua`).
- **The tokens of the pool** (CashTokens, on Bitcoin Cash): the postings
  of each category, and the token entries of the postings of each address.
  The store reads the tokens of each output and sends them with the
  transaction, so nothing in Redis reads a token prefix
  ([cashtokens.md](cashtokens.md)).
- **Counters** next to the tip: how many times the tip moved
  (`fleet:moves`), how many times the pool was restarted
  (`fleet:restarts`), how many moves abandoned blocks
  (`fleet:reorganisations`), and how many of the moves and of the
  restarts the keeper's mirror has made up for (`fleet:restored`,
  `fleet:refilled`, under its tenure). `/health` reads them when it
  answers: `restoring` and `rebuilding`
  ([mempool-mirror.md](mempool-mirror.md#after-a-reorganisation)).
- **A stream of events** (`fleet:events`): what entered, what left, which
  blocks the tip went through, written in the step that publishes them.
- **The keeping**: the keeper's tenure (`fleet:tenure`,
  `fleet:tenure-ends`), each store's lease, recent blocks and ballot
  (`fleet:lease`, `fleet:recent`, `fleet:votes`), and the keeper's next
  block (`fleet:next`). What each is, and which step writes it, is in
  [keeper.md](keeper.md#the-steps-and-what-each-reads-and-writes).
- **The keeper's status** for `/health` (`fleet:says`, under its tenure,
  with whether its mirror is filling the pool again), and the
  double-spend proofs of Bitcoin Cash Node
  ([mempool-mirror.md](mempool-mirror.md#what-the-stores-tell-health)).
  A write of the pool, of the status or of the proofs whose tenure is not
  the one in Redis writes nothing ([concurrency.md](concurrency.md),
  "The keeper of the pool").

Only the keeper writes the pool and the tip. A put or a withdrawal is a
**batch**, written by `Haskoin.Store.Fleet.Pool.Write`: it watches the
tenure and the counter, reads what it needs (the lives of the transactions
that it names, and what spends their inputs), works out its writes in
Haskell, and sends them in one native transaction of Redis (`MULTI` and
`EXEC`), with the next version and the publication of it. If the tenure or
the counter changed meanwhile, Redis carries out nothing, and the batch is
read again. The keeper makes one write at a time, so no write of its own
comes between the steps of another. A move of the tip is a decision
(`advance` of `Haskoin.Store.Fleet.Pool.Decide`), which moves the tip and
publishes the pool together.

In 2.2.0 every write was such a decision, and kept a sum for each
address and each category, and the lists of every cached xpub, up to date:
thirty writes or more for each transaction, a move of a full block that
held Redis for seconds, and reads that saw the pool of the moment of each
read.

## Getting in: the put

How a transaction gets from the node to the pool is a machine of its own,
`Haskoin.Store.Mirror`, with a document of its own
([mempool-mirror.md](mempool-mirror.md)). In brief: the keeper hears from
its node that a transaction entered its mempool, fetches it from the node,
and puts it at once (`memberPut`). A store that does not keep the pool
puts nothing. A transaction comes after those that it spends from: the
node lists its mempool parents first, and the mirror fetches in that
order.

The pool takes whatever the keeper gives it. The node took the
transaction, and its mempool holds no two transactions that spend one
output: there is nothing for the pool to judge, no script, no fee, no rule
of relay, and no conflict. What the keeper must find is data: the output
that each input spends, for what the transaction does at addresses and to
tokens. For each transaction, in order:

1. It takes the tip, and opens its own view of its database at that block.
   A store without that view puts nothing (`Again`), and the mirror reads
   the node's mempool again at the next move of the tip.
2. If that view has the transaction confirmed, there is nothing to put
   (`InBlock`): the node told of it after the store took the block. A
   coinbase that no block of the view has is not put either (`Coinbase`):
   a node tells of the coinbase of a block that it takes back, and no
   mempool holds one.
3. It reads each output that the transaction spends, from that view, from
   a transaction before it in the list that is put, or from the pool. If
   one is in none of them, the transaction is an orphan, and it is not put:
   it waits in the mirror until the pool takes another transaction, or the
   tip moves. What spends from an orphan later in the list is an orphan
   too: only the transactions put before it count, or the child of an
   orphan would go into the pool without its parent.
4. The batch checks the fence, and puts the transaction in, with the time
   at which the keeper's node took it, and an event says it entered. A
   transaction that the pool has already is left as it is. One that spends
   an output that a transaction of the pool spends takes its place: that
   one is withdrawn first, with all that spends from it, and the events
   say they left. A transaction put again after it left keeps its record,
   and so its time and its place in every list: its life gets one more
   version.

What one fetch brought, up to a thousand transactions, is put in
**batches** of 200 (`batchSize` of `Haskoin.Store.Fleet.Pool.Write`), each
one native transaction of Redis with its own version, published at once.
A batch of 200 holds Redis for about 5 ms on the bench
(`haskoin-store-bench pool-reads`), so no read of a store waits longer
behind it; the import of 100,000 transactions takes 6.6 seconds, against
6.5 in batches of 1,000, which held Redis for 24 ms each. One at a time,
a transaction costs about a millisecond, nearly all of it round trips to
Redis: minutes for a mempool of a hundred thousand.

**Replacement by fee** is the last rule of the put. For example, X is in
the pool and spends output A:0. The node replaces X by Y, which also
spends A:0. On Bitcoin Core the node says that X left, and the keeper
withdraws it before it puts Y. On Bitcoin Cash Node the node says nothing
of X, and the put of Y withdraws X, then puts Y in.

In 2.2.0 each store offered each transaction with a flag for each input
(is the output unspent at the tip?), and the pool answered taken, known,
late, conflict or orphan, judging each against the tip. Under one keeper
that writes one thing at a time and follows one node, those answers would
only repeat what the node decided.

## Getting out

A transaction leaves the pool only for a reason:

- **It was replaced** by fee (above).
- **The node let it go**: it was evicted from a full mempool, expired,
  or is no longer valid after a reorganisation. The keeper hears that
  from the node, or finds it when it reads the node's mempool, and
  withdraws it ([mempool-mirror.md](mempool-mirror.md)). The pool has no
  clock of its own: nothing leaves it because it is old.
- **The tip moved** to a block that confirms it, or that spends what it
  spends.

Whatever leaves takes along everything that spends from it, since those
would spend outputs that no longer exist. A confirmed transaction leaves
alone: what spends from it now spends a confirmed output.

## When the tip moves

Only the keeper moves the tip. When its turn finds that its own newest
block is a newer one, it moves the tip there (`moveTip`), under its
tenure. A store that has not imported the block yet holds its requests
until it has ([one-fleet.md](one-fleet.md), "At each block"). A move
whose tenure is not the one in Redis changes nothing
(`NotKeeping`). A store becomes the keeper only in its turn step (`turn`
of `Haskoin.Store.Fleet.Pool.Decide`; [keeper.md](keeper.md#the-rules)), with or
without the tip's block: a keeper that lacks it moves the tip over a way
that it does not know, and the pool starts again there.

1. **It reads what the blocks did** between the old tip and the new one,
   from its views of its database:
   - the transactions that they confirmed, which leave quietly, with no
     event;
   - the outputs that they spent, whose rivals in the pool leave with
     everything that spends from them;
   - the transactions of the blocks that the way abandons, in a
     reorganisation, which the new blocks do not confirm. They are no
     longer in the chain at the tip, so whatever in the pool spends one of
     their outputs leaves, with all that spends from it, as a rival does
     (`changeOfWay` of `Haskoin.Store.Fleet.Member`). The xpub cache is
     emptied in the step of the move, since what the abandoned blocks did
     at its addresses is not read. The node takes most of those
     transactions back into its mempool, and the move makes the keeper's
     mirror read its node's mempool again, which puts them back with what
     spends from them ([below](#filling-the-pool-again)).
2. **It writes what leaves ahead of the readers**: batches that only add
   versions to lives, above the published version, where no request
   looks (`fleetCommitTelling` of `Haskoin.Store.Fleet.Redis`). What was
   written ahead for a move that does not happen is taken back
   (`discardAhead`), and so is what a keeper that lost its tenure left
   there, by the next batch that publishes.
3. **One decision moves the tip** (`advance`), with the xpub entries
   ([xpub-indexing.md](xpub-indexing.md)). It checks that the store still
   keeps, that the tip is still the one that it read, that the new block is
   the keeper's, and that the counter is still at the version that the
   keeper wrote ahead. Then it moves the tip, publishes that version,
   raises the lowest readable version to where the oldest of the last
   three tips began, counts the move, and appends the events of what left
   and of the blocks.
4. **The clean-up** removes for good what left below the lowest readable
   version: records, postings, inputs and lives, a few hundred at a time
   (`cleanUp`). No request can read it any more, so the clean-up needs no
   version and publishes nothing.

No two stores move the tip, so no two moves race. In 2.2.0 every live
store moved it, the second of two at once found the tip changed, and a
store that did not know the way waited for one that did.

For example, P is in the pool and spends output A:0. A block confirms Q,
which also spends A:0. P is a rival of Q and can never be confirmed. It
leaves, with everything that spends from it.

### In one step

The move publishes, in its own step, the version at which everything that
its blocks confirmed or made invalid has left, with all that spends from
what they made invalid. So from the moment that the tip is at a block:

- no read returns a transaction that the block confirmed as unconfirmed:
  it is returned as confirmed only;
- a transaction that lost its coin to the block, and all that spends from
  it, are found by no read (404);
- a child of a confirmed transaction stays in the pool, and is returned.

That is the rule for reads, and a test states it through the
queries of a store and a real Redis, naming no key of the pool
(`Haskoin.Store.Fleet.CacheSpec`, "from the move of the tip on").

A request that took the old tip goes on reading the old block and the old
pool, whole, for as long as three more moves: what left is removed only
below the lowest readable version.

The step itself is a handful of writes. The writes ahead for a block of
4,000 transactions take 24 ms on the bench, in batches that each hold
Redis for a few milliseconds, and the clean-up of 4,000 takes half a
second, in pieces, after the move.

### A transaction that left unconfirmed

The pool keeps nothing of a transaction that left it without a block
confirming it: replaced by fee, in conflict with a transaction of a block,
or let go by the node. A request for it is answered 404, as for a
transaction that the store never had. 2.2.0 kept such a transaction for
2,016 blocks with the transaction of the block that won, and answered 410
with both; that took six keys of the pool, a bookkeeping in every move of
the tip and every withdrawal, and its own tests, for an answer that no
client needed.

## When nobody can say what the blocks did

A store goes through 50 blocks at most on each side of a fork. Two cases
are past that:

- **The keeper does not have the old tip**, or the blocks between do not
  connect in its database. It restarts the pool and moves the tip: no
  other store moves the tip, so none would say the way instead. A
  reorganisation from a tip that it has but cannot read yet is not this
  case: it waits for its next turn (`Unsettled`).
- **The way is longer than 50 blocks.** That is true for every store, and
  the keeper restarts the pool and moves the tip.

Either way the decision deletes the keys of the pool, takes one more
version of the counter, publishes it and raises the lowest readable
version to it, so that a request that took an older version is answered
again; it also empties the xpub cache, and counts the restart
(`fleet:restarts`). Each store sees the count
change at its turn (`noteRestarts`), and the keeper fills the pool again
([below](#filling-the-pool-again)).

A store reads the count after it reads the tip, and counts the refill
before it notes that tip: the store that restarted the pool in the same
turn, any other at its next. Whoever reads the tip and then the count
never sees the store at the new tip without the emptying. That is what
keeps the keeper from saying that its mempool is `synced` in the moment
between having its blocks and the restart: the mirror hears the refill
(`PoolLost`) as soon as the member counts it.

## When Redis goes away

Redis is a hard dependency: a store whose connection to Redis ends stops
with a message that names Redis, and whatever runs it starts it again
([one-fleet.md](one-fleet.md#when-redis-goes-away)). A store that starts
with an empty Redis sets the tip at its first turn, and its keeper fills
the pool from the node.

A Redis that loses its data while the stores run, as one restarted with
no copy on disk, loses the fleet tip, the lease, the pool and its counter
at once. What a request sees then, in order:

1. **Until a store takes the keeping again** (its next turn, within two
   seconds): there is no fleet tip. A request that took its state before
   the loss reads `gone` at its next read of the pool, since the word of
   the counter (`pool:epoch`) is no longer the one that it took; a request
   that starts reads `raced`, since the tip of its first read is not in
   Redis (`pool.pin` of `lua/pool.lua`). Either is answered again from the
   tip that Redis has, which is none, and gets 503 `behind-fleet`
   (`sharedW` of `Haskoin.Store.Web`). A request that reads nothing of the
   pool asks Redis for the tip when its handler is done, finds none, and
   gets the same 503.
2. **From the first move of the tip** by the new keeper: the move finds
   no tip, so it is the first tip of a fleet (`emptied` of
   `Haskoin.Store.Fleet.Pool.Decide`): it publishes the first version of
   a new counter, with nothing in the pool, sets the tip, and counts no
   restart. Requests are answered again, at
   that tip, with the pool as it is: empty at first.
3. **While the keeper reads its node's mempool again**: the lease was
   taken anew, so its mirror starts from the node (`leaseTurn` of
   `Haskoin.Store.Mirror.Run`), and each batch of 200 is published as it
   is written. A request sees the pool as far as it is filled, one state
   of it for the whole request. Nothing holds requests back meanwhile.
   The keeper's mirror says that it fills the pool again from the taking
   of the lease until it is in sync (`refilling` of the keeper's status in
   `fleet:says`), and every store's check `fleet` of `/health` says
   `"rebuilding": true` and is degraded meanwhile, without failing. A
   restart says the same. Every store also says it from the loss itself,
   with no lag: `fleet:refilled` went with the data, and `/health`
   reads it when it answers.

So between the first move and the end of the reading, a store answers
the chain at the tip with part of the pool, as after the first start of
a fleet. A transaction that the pool lacks is answered 404 meanwhile.

## Filling the pool again

The keeper reads the whole mempool of its node when it has a reason to,
and on no clock ([mempool-mirror.md](mempool-mirror.md) has the rules and
the proof that every loss is repaired). It reads it:

- when its subscription to the node is made, since what the node
  published before is lost;
- when a message of the node was lost, which the counter of its topic
  shows;
- when the pool lost what it had, after a restart;
- when the store takes a block back, and when the fleet tip moves over
  abandoned blocks, since a node does not announce again the transactions
  that it puts back in its mempool;
- not because of a block: a block that the store takes moves the fleet
  tip, and the move takes out what the block confirmed. On Bitcoin Cash
  Node, which says nothing of the transactions that it lets go, the keeper
  then sweeps the pool: it reads the node's ids and the pool's, and takes
  out what the node lacks, while the mirror goes on fetching what the
  node takes and stays in step
  ([mempool-mirror.md](mempool-mirror.md), "What it does").

A reading asks the node for its ids, and the pool for its ids, and
fetches only what the pool lacks. So reading a mempool that the pool
already has costs the two lists of ids and no more. The keeper reads the
pool's ids in short calls of ten thousand, all at one version of the
pool, and no record: Redis serves the other stores between two calls
([mempool-mirror.md](mempool-mirror.md), "What a reading costs"). A store that does not
keep the pool does none of this: it reads the pool in Redis when it
answers, and takes the keeper's word for how the mirror stands
(`/health`, `mempool`).

## Reading

A request takes the tip, opens the store's own view of its database at that
block, and lays the pool on top (`Haskoin.Store.Database.Query.Pooled`).
Its first read of the pool takes the version that the keeper published,
if the tip is still that block (`pool.pin` of `pool.lua`); the tip and the
version are published together, so they go together. Every later read of
the request names that version, with the word of the counter, and reads
the pool as it was then, whatever the keeper wrote since
(`Pin` of `Haskoin.Store.Fleet.Redis`). The block alone would not do: the
tip can leave a block and come back to it with another pool. A read at a
version below the lowest readable one, or of another counter, is refused,
and the request is answered again from the state of now.

So a balance and the list of transactions of an address agree, an output
that a transaction of the pool spends is not listed with that transaction,
and a body read after the list of the pool is there. The reads of an xpub
read the same version, with the version of its entry, and the request is
answered again if the entry changes.

The sums are made in Haskell from the postings, at the version (`summarise`
and the others of `Haskoin.Store.Fleet.Pool.Layout`). An ordinary address
is read in 0.05 to 0.09 ms on the bench, and the newest 100 transactions of
an address with 10,000 in the pool in 0.3 ms. The whole sum of that
address takes 29 ms, of which 19 ms in Redis, when it is folded; it is
folded once for each change there, and read as kept in 0.05 ms by every
other request.

### Folds kept for each change

What the pool has at an address changes only when a transaction that
touches it enters the pool or leaves it. Each batch of the keeper that
readers see at once (a put, a withdrawal) writes, in the same native
transaction, its version for each address and category that its
transactions touch (`pool:changed`, `changedFields`): those of the new
transactions are the addresses of the postings that it writes, and those
of the others are read from their records. The move of the tip writes no
mark: what it kills is seen from the start of the new tip, whose version
is in `pool:tips`.

So a request at version V, of a tip that began at S, that finds the last
change C at or below V reads the same postings as any other request of
that tip from C on, and the fold of (C, S) is its fold. The first request
that folds 256 postings or more there (`memoAbove`) keeps the fold under
(C, S) (`pool:memo`), after its answer is made, through a script that
keeps it only if C is still the last change (`remember` of `read.lua`);
the next ones read it in the same call that pins them (`sums`,
`poolFolds` of `Haskoin.Store.Fleet.Redis`). A request below C, or one
that finds a fold of other versions, folds the postings itself. Four
folds are kept: the summary of an address and its tokens by category,
the summary of a category and its holders. A busy address is folded once
for each change there and once for each block.

Why it is right: versions only grow, so a fold kept under (C, S) is the
fold of every version of that tip from C to the next change, and a request
never reads it outside that span. A move's deaths happen at the start of
a tip, which changes S. A write ahead that is never published is taken
back, and leaves the pool as it was. A request of a tip that left the
last three readable ones is refused before it reads.
After a Redis that lost its data, both keys are gone with the rest, and
the emptying of the pool deletes them; the clean-up deletes the fields of
an address or a category left with no posting.

`pool:memo` is the one key of the pool that the readers write. A fold of a
store that runs other code than the keeper's is kept under the same
check, and a wrong one would be wrong only until the next change there:
the fleet trusts its stores as it trusts their nodes.

The ways that were weighed, for one busy address read 10 or 100 times a
second while the pool takes 10 writes a second, and one write in ten
touches the address:

| Way | Cost at 10 / 100 reads a second | Why not |
| --- | --- | --- |
| No kept sum, a fold at each read | 0.19 / 1.9 s of Redis each second | at 100 a second, Redis does nothing else |
| (a) Sums written at each block, with what came since | each read folds what came since the block, which is most of the pool: about the same 0.19 / 1.9 s | the summary is not a sum: what a transaction both pays and spends at the address depends on pairs of transactions, so the totals of the block and those since cannot be added; the postings hold no version to read "since" by |
| (b) A scan of the newest postings | the same fold over what is newer than the totals | the time of a posting is the first time a node saw it, and a refill puts old times: newest by time is not newest by version |
| (c) A short history of (version, total) for each busy address, written by the keeper | one read, 0.05 ms; the keeper folds at each write that touches the address | the keeper would keep the sums logic of Haskell in step with the writes, for each of four folds, and decide which addresses are busy |
| (d) A fold kept for each published version | 10 writes a second publish 10 versions, each folded once: 0.19 / 0.2 s | at 10 reads a second nearly every read folds, as before; at 100 it saves nine folds in ten |
| (d) A fold kept for each change (this) | one fold a second, 19 ms of Redis, and the others read as kept, 0.03 ms each: 0.02 / 0.02 s of Redis each second | |

So the kept fold costs one fold for each change, whatever the number of
readers. Of the ways that work, it adds the least: two hashes, a field
written in each batch, and a script of a few lines. The marks cost the
import of 100,000 transactions about 0.6 s, 8 to 9% (0.4 to 1.0 s in four
pairs of runs on a loaded desktop): Redis writes about 960 fields for each
batch of 200, 0.4 ms more of its EXEC, and the store allocates 0.6 GB more.
The move costs nothing more: it writes no mark.

A long answer sent in pieces reads as it sends. If the state that it took
cannot be read any more before its end, three moves of the tip later, it
is cut: the connection ends without the last piece, which a client tells
from a whole answer.

## What a fleet reads of a store's database

RocksDB holds the chain alone. A fleet reads:

- **The blocks between two tips** (`moveTip`): the blocks, and the records
  of the transactions that they confirmed, with their inputs, and whether
  the way abandons any block.
- **The chain at the tip**, through a view of the database at that block,
  for the put and for every request.

The block store imports a block [in stages](block-import.md), and takes a
mined block to be valid without checking it. That changes nothing here: for
a block that could be mined, the import leaves the chain's column families
as they always were.

## Why it holds

These hold after every decision:

- **Valid at the tip.** Each input of each transaction of the pool spends
  an output made by another transaction of the pool, or an output that is
  unspent at the tip. The keeper's node checked it, and the keeper puts a
  transaction only once it found each output that it spends in its view at
  the tip or in the pool. A move of the tip removes what the new blocks
  confirmed or spent, and what spends from the transactions of abandoned
  blocks that the new blocks do not confirm.
- **No double spends.** At most one transaction of the pool spends each
  output. The node's mempool has none, and a put of one that spends what
  another spends withdraws that one first, in the same step.
- **Closed under parents.** Removing a transaction removes everything that
  spends from it, except when it was confirmed.
- **Tip and pool together.** The move publishes the pool and moves the tip
  in one step, after checking the tip that it was given. A request reads
  the pool at the version published with its tip, never another.
- **What a block took out is out.** At the version that a move publishes,
  each transaction that the blocks confirmed or replaced is out of the
  pool.
- **A version never changes.** No write overwrites or deletes what a
  version can see until no request may read it, and the counter never goes
  back: an emptying takes the next version, and a Redis that lost its data
  counts under another word.

What the keeper reads of its view, outside Redis, is safe to use in the
put: no move of the tip comes between the read and the put, for the keeper
makes both, one write at a time, and notes the tip of a move before the
move's write ends. Redis checks it too: a batch that puts names the fleet
tip that it was planned at, and is carried out only if that is still the
tip (`Fence` of `Haskoin.Store.Fleet.Pool.Write`), so a put planned at an
old tip, however the tip moved, writes nothing: it could put a rival of
what the new block spent, or a child of a transaction of an abandoned
block.

## Weak points

**1. Redis losing data.** A store stops when its connection to Redis ends.
A Redis emptied while the connections hold is not watched for: the
keeper finds no tenure at its next turn, takes a new one, and reads its
node's mempool again, as after a lease that ran out; its old tenure
writes nothing meanwhile; xpub entries are built again
on demand. What the node lost, in a crash, is lost to the pool too:
nothing else keeps a mempool.

**2. A Redis that fills up stops the fleet until someone makes room.** A
Redis that may evict keys could drop one key of the pool and keep the
others: postings without their record, lives without their postings. So
the store refuses one at its start (`allkeys-` policies, `evictionProblem`
of `Haskoin.Store.Startup`), and takes `noeviction` or a `volatile-`
policy, which evicts nothing of the store's: its keys have no expiry.
Such a Redis, past its `maxmemory`, refuses every command that needs
memory, and takes deletions.

The cache of xpubs is bounded in memory (`--redis-max-xpub-mb`,
[xpub-indexing.md](xpub-indexing.md), "How much memory"), and the pool
follows the node's mempool, which the node bounds (`maxmempool`). So
Redis fills up only when its `maxmemory` is less than the two together,
with what the rest of the fleet keeps: the README says how to size it.
What the store does then is **tested** in `Haskoin.Store.Fleet.FullSpec`,
against Valkey 9:

| Writer | When Redis is full |
| --- | --- |
| A put, a withdrawal, a write ahead of a move (`Pool.Write`) | Refused whole: Valkey refuses a `MULTI` that holds one command that needs memory. The keeper throws, and stops. |
| A turn (`memberTurn`), a move (`moveTip`), the keeper's status, the proofs | Refused whole: a decision is one script, and Valkey refuses a script at its first command that needs memory, before anything is written. The store throws, and stops. |
| The clean-up past the floor (`cleanUp`) | Runs: it only deletes. A piece that holds a transaction put again since also writes a shorter life, and is refused whole. |
| The eviction of the cache | Runs: it deletes each entry before it writes. Valkey frees a large entry in a thread of its own (`lazyfree-lazy-user-del`, on by default), so the room comes a moment after. |
| The cache: a read of an entry, a build | Refused: a read notes the use of the entry, and a build takes a lock. The request is answered 500. |
| A read of a busy address | Answered 500: it keeps its fold after its answer, and that write is refused. |

So:

- **Nothing is half written, and no read answers wrong.** A refused batch
  or decision writes nothing. Once a script has written anything, a
  deletion included, Valkey lets it run to its end, past the limit: a
  decision is never cut in two. A build is cut between its pieces, as a
  move of the tip cuts it, and an entry with fewer addresses than its key
  is a miss.
- **The store stops, and says what to do**: the keeper at its next
  write, every store at its next turn, two seconds at most. Its last line
  says that Redis is full, and names the remedies: raise `maxmemory`, or
  lower `--redis-max-xpub-mb`; in an emergency, delete the cache
  (`hs3:<network>:fx:*` and the index `hs3:<network>:areas:fx:`), which
  the stores build again. Whatever runs it starts it again, and it stops
  again at its first turn until there is room. `/health` says nothing of
  it: the store answers as before until it stops.
- **Nothing frees room by itself.** Between two blocks the pool only
  grows, the clean-up runs only after a move, and the eviction only after
  a build, which are refused. Once there is room, the stores run again,
  and the keeper's mirror reads its node's mempool at its start, as after
  any restart, so the pool is the node's again.

**3. A restart is abrupt for clients.** When the pool is restarted, the
events do not say that its transactions left. Only the new block is told,
not the ones skipped. A client of `/events` should read again what it
follows when it sees a block that it cannot connect. The emptying walks
no key space: the pool has a few keys of fixed names, deleted one by one,
and the cache keeps an index of its keys ([concurrency.md](concurrency.md),
"The index of an area"). A Redis that other programs share sees a pause as long
as the keys of the pool take to delete, and no more.

**4. The store trusts its node.** It checks no script and no rule of
relay. A transaction that the node took is in the pool, and every store
shows it until the node lets it go, a block confirms it or a block
conflicts with it. That is no risk when the node is the one you run,
which is the only case the store is made for.

**5. The pool follows the node's mempool, with a delay on Bitcoin Cash
Node.** That node never says that a transaction left. A transaction that
it evicted for a low fee, or let expire, stays in the pool until the
sweep that the store's next block causes
([mempool-mirror.md](mempool-mirror.md), "How far Bitcoin Cash Node can
differ").

**6. "First seen" is the node's, not the pool's.** Of two transactions in
conflict, the pool keeps the one that the node kept: the keeper puts the
winner, and the put withdraws the loser. Miners may confirm the other. The
pool then corrects itself when that block comes.

**7. After a reorganisation, the pool keeps what the new tip makes invalid
for another reason** until the keeper's mirror hears it from its node. A
transaction can stay valid by its inputs and still be refused on top of
the new tip: a time lock that the new height no longer reaches, or the
spend of a coinbase that is no longer old enough. The move takes out only
what spends from what the chain at the tip no longer has; the node takes
the others out of its mempool, and the mirror withdraws them when it hears
(Bitcoin Core says so, Bitcoin Cash Node does not) or at the reading that
the move causes. Measured on the release build, with one store on a
regtest node of 100,000 transactions: a transaction whose lock time was
the height of the old tip, made not final by a reorganisation to a shorter
chain, left the pool 10 ms before the tip moved on Bitcoin Core, which
said that it removed it, and 2.3 seconds after the move on Bitcoin Cash
Node, at the reading. That reading ends within 7 seconds of the move for
such a mempool ([mempool-mirror.md](mempool-mirror.md), "After a
reorganisation").

**8. Small ones.**
- The whole sum of an address with tens of thousands of transactions in
  the pool, as an exchange's, is folded once for each change there and
  once for each block: 34 ms on the bench for the first reader after one. An address changed
  by every write of the pool is folded at every read.
- The double-spend proofs of Bitcoin Cash Node are read as the keeper
  wrote them last, not at the version of the request: a proof can name a
  transaction that the pool of the request does not have, or be missing
  for one that it has. No answer mixes the two states for it: only
  `GET /dsproof` (the ids of the proofs) and `GET /dsproof/:id` (the
  node's object, as it is) read proofs, and neither gives anything else
  of the pool with them (`dsProofs` and `dsProof` of
  `Haskoin.Store.Web.Mempool`). An endpoint that gave a proof with
  transactions or sums of the pool would have to read it at the version
  of the request: written by a batch of the keeper, with its version, and
  seen at a version only while its transaction is in the pool there.
- Pool times are the clock of the keeper that put them. Skewed clocks of
  two keepers, one after the other, skew the order of the mempool list by
  as much.

## How it is tested

Random histories are **sampled**, and particular cases are **tested**
([README.md](README.md), "How sure we are").

| Where | What is held to what | How sure |
| --- | --- | --- |
| `Haskoin.Store.Fleet.RedisSpec` | The postings of the pool, by address, by category of tokens and by page, folded as a store folds them, against the sums worked out again from its transactions (`PoolSums`, in the tests). The rules for emptying the pool, the events, and a request whose tip left its block and came back to it, which is answered again. | tested |
| The same, "the folds of the pool kept for each change" | Random histories of puts that pay, spend and move tokens, withdrawals, confirmations written ahead, publications and clean-ups: after each step, each of the four kept folds, read twice, equals the fold of the postings, for a new request and for one that began before the step. It fails when the deaths are not marked as changes, and when a fold of another version is read. | tested: every history of up to three of a put of one address, a category and a payment, a put of two others, a withdrawal, a confirmation, a publication and a clean-up; sampled: ten histories |
| The same, "a change of keeper with writes ahead" | Every order of four steps: the old keeper's deaths written ahead of the readers, the loss of its tenure, the new keeper's `discardAhead`, and the new keeper's first published batch. A request pinned before the steps and one pinned after each read the summaries of the addresses, folded and as kept: what the old keeper wrote ahead shows to none, and the new keeper's batch shows to the requests after it only. It fails when `discardAhead` takes nothing back. | tested: all 24 orders |
| `Haskoin.Store.Fleet.DecideSpec` | A move over a block of 40 and of 400 transactions, with children that stay and rivals that leave with their children. | tested |
| `Haskoin.Store.Fleet.CacheSpec`: two stores on one chain, and a real Redis | Histories of payments, blocks, reorganisations and builds, with each cached entry held to the queries at the tip and the pool. | sampled: ten histories |
| The same | The pool filling again after a restart. An orphan that names the transaction it waits for and is taken after it, a child put with its parent in one piece, the child of an orphan of the same piece left out with it, and a transaction that left the pool and is put again. The queries of the token endpoints on Bitcoin Cash, with tokens moved twice in the pool and then confirmed. | tested |
| The same | The rule for reads, through the queries of both stores and naming no key: right after the move of the tip, and after the keeper's whole turn, no read returns what the block confirmed as unconfirmed, the loser of a coin and its child are found by no read, and the child of a confirmed transaction stays. | tested |
| The same | A store that stops right after it moved the tip: its cached xpub is answered without what the block confirmed, and without what a transaction that the block made invalid paid it, a transaction that the pool had and the chain will never have. | tested |
| The same, "answers every route from one state whole" | Every route of the API, on Bitcoin Cash, with a busy address and a busy category of tokens in the corpus, whose summaries the requests read as kept while the pool and the tip move between their reads. The test holds an answer to the one of the same state, so it does not see a kept fold that is wrong for every request alike: the line above does. | tested |
| The same, "a request of a member of a fleet" | One request reads the balance, the transactions and the unspent outputs of an address, a transaction that spends one of its outputs and pays it another enters the pool, and the request reads them again: the same answers. The list of the pool and then the bodies, with one withdrawn between: every body. Both fail on 2.2.0. | tested |
| `IntegrationSpec`, the fleet test | Two stores against a real node and Redis answer alike, with a payment in the pool and after its block. | tested |
| `RedisSpec`, "a move of the tip over a reorganisation" | Random pools of chains of transactions, some of them confirmed in blocks that a reorganisation takes back, and a new branch that confirms some of those again or spends their outputs: at the move, every transaction of the pool spends only what the chain at the new tip or the pool has, with no double spend and nothing that the new blocks confirm; after each put of the mirror that follows, the same. It fails when the transactions of the abandoned blocks are left out of the move. | tested: 30 small reorganisations of every kind (`smallReorgs`); sampled: ten pools |
| `MempoolSpec`, "A store that follows its node through a reorganisation" | A store on Bitcoin Core, with chains of transactions in the pool whose parents were in the three blocks taken back: a reader asks the store all the while, and every answer is of one state that holds by the rule above, every request is answered, and the pool is the node's at the end. It fails when the transactions of the abandoned blocks are left out of the move. | tested, on Bitcoin Core: the move is the fleet's, the same on both nodes, and Bitcoin Cash Node's reorganisation is that of `alone` |
| `Haskoin.Store.Fleet.FullSpec` | Each writer of the pool, the turn, the move, the clean-up and the cache, run against a Valkey whose `maxmemory` is one byte: each refused with the words of Redis and nothing written, but the clean-up of deletions and the eviction; then each taken once there is room. An eviction in a Valkey over its limit frees the room for a build. | tested |
| `MempoolSpec`, "A store whose Redis loses its data while it keeps the pool" | The keeper says that the pool fills again (`rebuilding`) until it has its node's mempool again, then says so no more. It fails when a new tenure does not set the flag. | tested |

Not tested: Redis evicting keys, Redis filling up in the middle of a
move, more than two stores, and a pool of real size.

## Where the code is

| Part | Code |
| --- | --- |
| Which block the stores agree on, and when a member takes a turn | `src/Haskoin/Store/Fleet.hs` (the model of the move is in `RedisSpec`) |
| How the pool lies in Redis, and the sums made from postings | `src/Haskoin/Store/Fleet/Pool/Layout.hs`, `lua/pool.lua` |
| Put, withdraw, write ahead, take back, clean up | `src/Haskoin/Store/Fleet/Pool/Write.hs`, `lua/spent.lua` |
| Move the tip, empty the pool | `src/Haskoin/Store/Fleet/Pool/Decide.hs` |
| Decisions carried out in one step | `src/Haskoin/Store/Fleet/Atomic.hs`, `Atomic/Redis.hs`, `lua/atomic.lua` |
| Reads at a version | `src/Haskoin/Store/Fleet/lua/read.lua`, `lua/xpub.lua` |
| Calling them | `src/Haskoin/Store/Fleet/Redis.hs` |
| Putting, moving, restarting, one write at a time | `src/Haskoin/Store/Fleet/Member.hs` |
| The lease of the keeper, and the double-spend proofs in Redis | `src/Haskoin/Store/Fleet/Lease.hs`, `src/Haskoin/Store/Fleet/Proofs.hs` |
| The mirror of a node's mempool | `src/Haskoin/Store/Mirror.hs`, `src/Haskoin/Store/Mirror/Run.hs` |
| Answering from view and pool | `src/Haskoin/Store/Database/Query/Pooled.hs` |
