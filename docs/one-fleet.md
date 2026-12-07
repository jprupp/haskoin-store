# One fleet

What the store is built around, and why. It describes the code; it is not
part of the package.

## In short

Stores behind one load balancer must give the same answer to the same
question. So everything that changes between blocks is kept once, in Redis,
where every store reads it: the mempool, the answers about xpubs, and the
block to answer from. Each store keeps only the chain, in its own database.
A store alone is a fleet of one. The cost is a Redis on every install, and
a store that is behind the others does not answer.

## Words used here

The shared words (store, fleet, the pool, the tip, view, entry, turn and
others) are in [README.md](README.md). This page adds:

| Word | What it means here |
| --- | --- |
| **live** | A store whose report was accepted in the last ten seconds. |
| **report** | At each turn, a store tells Redis which recent blocks it has, and its ballot. |
| **ballot** | What a store says of itself with each report, accepted or not: its vote, and the height and work of its own newest block. It counts for ten seconds (`fleet:votes`). |
| **keeper** | The one store of the fleet that holds the keeping (its **tenure**, in Redis), and writes the pool. It changes only by the rules of "When the keeper changes" below. |
| **close** | A store is close to a block when its newest block is at most one block below it by height (fewer than `closeBlocks`, two, below it; see "Close to the keeper's block" below). |
| **next block** | The block that the keeper says it holds next, at each of its turns: its node's best block, with its height and the work of its chain as the node gives them (`fleet:next`). |
| **vote** | What a store says of the next block, with each report: it agrees (the block is on its chain), it is behind (its node has not given it the block yet), or it is in conflict (its node follows another branch). |
| **put** | The keeper writes a transaction of its node's mempool into the pool, with nothing judged ([fleet-mempool.md](fleet-mempool.md)). |
| **door** | Where a request about an xpub arrives. It answers from the entry (a hit), or asks for one to be built (a miss). |
| **indexer** | The background threads of a store that build entries. |

## The design in five rules

1. **Redis is mandatory.** The store does not start without the Redis of
   `--redis-url` (default `redis://localhost:6379`).
2. **Every store is a member of a fleet**, even a fleet of one. A fleet is
   the stores that share one Redis.
3. **The mempool lives only in Redis**, in one pool that the fleet shares.
   One store, the keeper, mirrors the mempool of its node into it and
   judges nothing: the node did ([mempool-mirror.md](mempool-mirror.md)).
   The pool in Redis is the only mempool that any answer reads.
4. **The chain lives only in RocksDB.** Each store imports blocks into its
   own database, which holds confirmed data and nothing else.
5. **Xpubs live only in Redis.** Each xpub is indexed once, by one store,
   into an entry that every store answers from.

## Why

Two stores that each kept their own mempool and their own xpub cache could
disagree. One has heard of a payment and the other has not: a wallet that
asks twice sees the payment come and go. Or one has a balance from the
last block, and the other from the block before.

So the fleet agrees on one block to answer from, the tip: the keeper's
newest block. A request reads the chain from its store's own database at
the tip, and the pool on top of it. A store that has not imported the
tip's block yet holds the request until it has (see "At each block"
below), and no store answers a request from a state older than the one
that the fleet had agreed on when the request began (see "The fleet only
moves forward" below).

A single store follows the same path. That costs a Redis on every install,
but it leaves one design to build and test, not two. A store alone runs
exactly the code that a fleet of ten runs.

## How a request is answered

```
node ──tx──▶ keeper ──reads at tip + pool──▶ put ──▶ pool, xpub entries, events
node ──block──▶ block store ──▶ RocksDB (chain only) ──▶ report ──▶ tip move
request ──▶ RocksDB view at the fleet tip + pool (Query.Pooled) ──▶ answer
xpub request ──▶ door ──hit──▶ entry in Redis ──▶ answer
                     └─miss──▶ indexer (one store, in the background) ──▶ entry
```

- **Transactions** come from the node, through the keeper, which puts
  them in the pool with nothing judged: the node took them. The keeper is
  the only writer of the pool, and makes one write at a time. See
  [fleet-mempool.md, "Getting in: the put"](fleet-mempool.md#getting-in-the-put).
- **Blocks** come from the node too, and go into RocksDB only
  ([block-import.md](block-import.md)). Each store reports the blocks it
  has. The keeper moves the tip to its own newest block: only the keeper
  does, and the pool, the tip and the xpub entries change in one step
  ([fleet-mempool.md](fleet-mempool.md), "In one step").
- **A reorganisation** is a move like any other, in that same step. No
  answer has a transaction both confirmed and unconfirmed, and requests go
  on throughout ([fleet-mempool.md, "When the tip moves"](fleet-mempool.md#when-the-tip-moves)).
- **A store that is reverting blocks** may find that its chain moved
  between its report and its move of the tip. It leaves the tip for its
  next turn, once its chain is settled (`Unsettled` in `moveTip` of
  `Haskoin.Store.Fleet.Member`).
- **Requests** take the tip when they start. A read that finds the tip
  moved has the request answered again from the new tip. No answer mixes
  two blocks. A height or a newest block that an answer gives is the
  tip's too (`requestBlock` of `Haskoin.Store.Web.Pinned`), and so is the
  block that a search by time finds (`chainOf` of
  `Haskoin.Store.Common`): never the newest block of the store or of its
  node, which run ahead of the tip at every block. An answer in pieces
  holds the view until its last piece is written, over HTTP/2 too, where
  the body is sent from another thread (`untilBodyEnds` of
  `Haskoin.Store.Web`). A request that writes
  (a post of a transaction, a delete of an xpub) does it once, however
  many times it is answered (`Once` of `Haskoin.Store.Web.Pinned`). A
  request that finds the tip at a block that its store has not imported
  yet waits until the store has it (`memberAwaitTip` of
  `Haskoin.Store.Fleet.Member`, and "At each block" below).
- **Xpubs** are answered only from their entries in Redis. A miss asks the
  indexer, which runs in background threads. One store builds the entry
  while the others wait for it. See [xpub-indexing.md](xpub-indexing.md).

## One state for a request

**What is guaranteed.** Every answer of a route that reads (all but the
reports: `/health`, `/dbstats`, the events) is the answer of one state
of the fleet, whole: the chain at the fleet tip that the request took,
the pool at the version that its first read of Redis pinned, and the
entries of the xpubs that it read at that pin. Never a mixture of two
states, and never an answer cut short. A request whose state is gone
before it ends (the tip moved before its first read of Redis, or is no
longer one of the three that stay readable, or an entry of an xpub that
it read changed) is answered again from the start, from a new state,
whole; once its first byte is sent, it fails loudly instead. A write (a
post of a transaction, a delete of an xpub) does its effect once however
many times it is answered (`Once`).

**How it is kept.** A handler gets two values, and has no other way to
read anything:

- `WebState` (`Haskoin.Store.Web.State`): the settings, limits and
  metrics of the server, the prices of Blockchain.info, and one function
  to give the node a transaction (`toNode`). No database, no Redis, no
  member of the fleet, no node to ask.
- `Pinned` (`Haskoin.Store.Web.Pinned`): the state of the request. Its
  view of the database is a snapshot of RocksDB at the block of the tip;
  its pool and its cache of xpubs read Redis at the pin. It is made in
  one place, `withPinned` of `Haskoin.Store.Web`, from `answeringWith`
  of `Haskoin.Store.Fleet.Member`.

The configuration of the server, which holds the running store
(`WebConfig`, `Haskoin.Store.Web.Config`), reaches only the server and
the reports. The modules of the handlers import no module that could
read the store: the compiler refuses a handler that names one, and a
test (`Haskoin.Store.Web.PinnedSpec`) fails if a module of the handlers
imports a module of the store outside a short list of modules of types
and pure functions, a new module of the store included.

```mermaid
flowchart LR
  req[request] --> wp["withPinned: one per answer"]
  wp --> view["view: snapshot of RocksDB at the tip"]
  wp --> pin["pool and xpub entries in Redis, at the pin"]
  wp --> once["Once: the write, done once"]
  view --> p[Pinned]
  pin --> p
  once --> p
  p --> h[handler]
  st["WebState: settings, metrics, toNode"] --> h
  h --> ans[answer]
  store["Store, Redis, node"] -. "not importable by handlers" .-x h
```

**What the tests show.** "answers every route from one state whole,
whatever moves between two of its reads"
(`Haskoin.Store.Fleet.CacheSpec`) asks every request of the corpus of
the endpoints, writes included, while a hook of the server (`wrapReads`,
`return` in a store) moves the state after each read of Redis, by turns:
a transaction enters the pool, one pays an address of a cached xpub, one
leaves, the entry of the xpub that the request read last is built again,
and the fleet tip moves to a new block with the clean-up of the pool.
Each answer must be byte for byte the answer asked before the moves, or,
when the request was answered again, the answer asked after them. And
exactly: a request that saw only writes of the pool between its reads is
never answered again, since an entry holds only the chain at the tip; a
request about an xpub is answered again if and only if it read an entry
after a build of that entry or a move of the tip, or read the pool after
the third move of the tip. A read of the pool made outside the pin, put
there on purpose, fails it on 25 routes. "answers every route from the
fleet tip, whatever the store imported after it" tests the same for a
store whose database and node are ahead of the fleet.

**Not yet pinned.** The double-spend proofs are read as the keeper wrote
them last ([fleet-mempool.md, "Weak points"](fleet-mempool.md#weak-points)); no answer combines
them with the pool. The prices of Blockchain.info are each store's own,
from the price service, and are no state of the fleet.

## The fleet only moves forward

**The rule.** Once the fleet has agreed on a state in Redis, no store
answers a request that begins after that from an older state. The state
only moves forward: a move of the tip moves it forward, and so does a
reorganisation, which is a move like any other. A request that began
before the change may still end at its own earlier state, whole.

**The state, and its order.** A state of the fleet is the fleet tip
together with the version of the pool that readers read. Two numbers in
Redis order the states: the count of moves of the tip (`fleet:moves`),
which rises by one at every move, and the published version of the pool
(`pool:published`), which never goes down. A state is later than another
when its count of moves is higher, or the same with a higher version.

**What guarantees it.**

1. **One move writes the tip and the published version together**, in one
   step of Redis (`advance` of `Haskoin.Store.Fleet.Pool.Decide`), and only
   the keeper moves, under its tenure. The counter of versions is never set
   back: a new keeper that takes back what an old one wrote ahead and never
   published (`discardAhead`) publishes the counter as it is, which is no
   lower, and an emptying of the pool takes the next version.
2. **Every request confirms the tip in Redis after it began.** A store
   starts a request at the tip that its last turn read, to save a round
   trip, and checks it: the first read of the pool or of the xpub cache
   checks the tip in the same step that pins the version, and a request
   that reads neither asks Redis for the tip when its handler is done
   (`answeringWith` of `Haskoin.Store.Fleet.Member`). A request that finds
   the tip moved is answered again from the tip that Redis has, or 503 if
   Redis has none. This costs a request that reads nothing else of Redis
   one read of the tip.
3. **A store without the tip's block waits.** It never answers from an
   older view of its own (`memberAwaitTip`, "At each block" below).

How it is known: (1) is checked by the checker of the keeping, property
(g) of [keeper.md](keeper.md), in every state of its worlds and in runs
drawn at random. (2) and (3) are by the code, and tested: "answers no
request that began after a move at the tip before, however recently it
saw that tip" and "holds a request at a tip that the store has not
imported until it has, never answering the tip before"
(`Haskoin.Store.Fleet.CacheSpec`).

**What is not guaranteed.** Nothing is built for these two cases.

- **A Redis that lost its data**, as one started again with no copy on
  disk. The counter of the pool starts again under a new word
  (`pool:epoch`), so a request that pinned a version before reads `gone`,
  and requests get 503 until a store takes the keeping. The first keeper
  then sets the tip at its own newest block, which may be below the tip
  that was lost: the fleet may answer from an older block than it did
  before the loss.
- **A Redis restored from an older copy.** The tip, the count of moves and
  the versions go back, under the same word, and the stores cannot tell:
  they answer from the restored state. A store would have to remember the
  latest state that it saw, and refuse anything older, to notice.

## At each block

The keeper imports each block as soon as its node has it, and moves the
tip there at its next turn, which its import wakes. Every other store
imports the same block at its own pace. So at each block, from the move
of the tip to the end of its own import, each store but the keeper holds
the requests that come, and answers them at the new tip when its import
ends (`memberAwaitTip` of `Haskoin.Store.Fleet.Member`). The wait follows
events only: the import, the member's turn, and its vote.

The time of the import (`store.block`) does not count the pool's work at
the block: the keeper times that apart, as `store.block_tip` to the move
of the tip and `store.block_pool` until the pool is in step with its node
again ([mempool-mirror.md](mempool-mirror.md), "The time of the pool after
a block"). Measured on regtest, on four processors, with a pool of
100,000 and blocks of 3,500 transactions, without read load or wallets in
the cache, the move took 100 to 260 ms after the import (about a second
on Bitcoin mainnet in production, before these changes), and
the pool was in step 10 ms after the move on both nodes: a block owes no
reading of the node's whole mempool, which took the pool to 0.6 to 2
seconds before and held Valkey for 0.3 to 0.5 s. Bitcoin Cash Node still
reads it whole when its node drops a message in the burst of a block of
more than about a thousand transactions.

- **What it costs.** The time of one import. The benchmark of
  [block-import.md](block-import.md) imports a block of 3,500
  transactions in about 150 ms, with its files in memory; it was not
  measured on a disk. A request held meanwhile keeps its slot of the web
  server, as a slow request does.
- **A store whose node is late** holds its requests for as long as its
  node takes to hear the block: one block below the keeper's block, it is
  still close, and well (see "Close to the keeper's block" below). A node
  that never hears the block leaves its store holding its requests until
  the next block, which makes the store two blocks below and unwell; its
  requests are then answered 503 at once, for the load balancer to send
  elsewhere.

## Close to the keeper's block

One figure says how far behind a store may be: a store is close to a
block when its newest block is fewer than two blocks below it
(`closeBlocks` and `close` of `Haskoin.Store.Fleet`). A store that is not
close to the keeper's next block is unwell (`behind`, see "Health"), and
the keeper steps down when every other store is two blocks or more past
its block, with at least as much work. Why two, on every network, and what a burst of blocks or a
stuck node does: [keeper.md, "Why two blocks"](keeper.md#why-two-blocks).

## When the keeper changes

The keeper steps down when more of the other live stores are in conflict
with its next block than agree with it (a tie keeps it), or when every
other live store is two blocks or more past its next block, with at
least as much work. A store that
is merely behind, or that merely imported a block first, never counts
against the keeper. When no store keeps, a store takes the keeping only
if these same rules would not make it step down at once. A change of
keeper is cheap: the new keeper repairs the pool from its node's mempool.

The rules, the steps that apply them and what a checker found of them are
in [keeper.md](keeper.md): "The rules", and what they mean for a fleet
(who decides what is valid, a fleet without a keeper, a fleet split three
ways) in
[keeper.md, "What the rules mean for a fleet"](keeper.md#what-the-rules-mean-for-a-fleet).

## Health

A store is unhealthy when it has no view of the tip, for example while it syncs or after it fell behind. It then
answers 503 to `/health` and to every request that needs the pool or an
xpub, so the load balancer sends the request elsewhere. Any answer of its
own could differ from those of the other stores, which is what a fleet is
there to prevent.

A store of a fleet is unhealthy too by two rules of the next block, which
its last report found (`F.ailment` of `Haskoin.Store.Fleet`):

- **in conflict** (`conflict` of the check `fleet`): its chain does not
  have the keeper's next block, and has at least as much work. Its node
  follows another branch, and will not go over to the keeper's by itself,
  since every node keeps the chain of the most work; the store could not
  answer at the block that the fleet moves to next. A chain of less work
  is not in conflict: its node has not heard of the keeper's branch yet,
  as every node at a reorganisation, and goes over when it does.
- **behind** (`behind` of the check `fleet`): its newest block is two
  blocks or more below the next block (not close to it). It may lack the
  tip's block and the one below it: a catch-up, not one import.

The work of each block is the node's own figure, `chainwork` of
`getblockheader`: the keeper's node's for the next block, which the
keeper writes with it, and each store's own node's for that store's
newest block, which the store asks its node for at each report
(`chainWork` of `Haskoin.Store.Node.Link`). The store never works it out.

The keeper agrees with its own next block, whatever its store has
imported (rule 7 of [keeper.md, "The rules"](keeper.md#the-rules)), so
that a walk back over a reorganisation does not make it unwell.

Either rule fails the check `fleet` of `/health`, and so `/health`, with a
text that says what the store sees and what mends it: its node, or the
keeper's, going over to the other's chain; or its node catching up. The
`node` check is not touched: its `stop` is only the follower's own. The
store goes on taking its turns, reporting and voting, so that the fleet
still counts it; a load balancer sends its requests elsewhere. A store that
is only one block behind is not unhealthy: every store but the keeper
is, for a moment, at every block, and holds its requests until its import
ends. One two blocks behind is: a
burst of two blocks a few seconds apart, which a node hears a few seconds
late, makes it so for those seconds, which costs a load balancer a probe
(see "Close to the keeper's block").

## When Redis goes away

Redis is a hard dependency. A store that loses its connection to Redis
stops, with a message that names Redis, and whatever runs it (systemd,
Kubernetes) starts it again. Nothing keeps a store running without Redis,
or puts its state right in place. A store that starts with an empty Redis
works: the first store of a fleet sets the tip, and the pool fills from
the mempool of the keeper's node ([mempool-mirror.md](mempool-mirror.md)).
Xpub entries are built again on demand.

## What this design gives up

- **A Redis on every install**, even for one store on a laptop.
- **Redis must never evict** the pool or the fleet's keys. Run it with
  `maxmemory-policy noeviction`. Xpub entries are evicted by the store
  itself, not by Redis.
- **A store behind the fleet does not answer** until it catches up, even
  where its own database could.
- **A store holds its requests at each block** from the move of the tip
  to the end of its own import, and for as long as its node is late (see
  "At each block").
- **A request that reads nothing of Redis asks Redis for the tip**, one
  round trip, so that it is never answered from an older state (see "The
  fleet only moves forward").
- **A burst changes the keeper** when the keeper's node hears two blocks
  a few seconds after every other node: on Bitcoin about twice a day for
  a node ten seconds late, and more often with blocks a minute apart. It
  is cheap by design: the new keeper repairs the pool by the difference
  with its node's mempool (see "Close to the keeper's block").
- **A fleet split three ways has no keeper** until the next block (see
  "When the keeper changes").
- **A request is one block, but not one moment of the pool.** A transaction
  can enter between two reads of the same request. Reads of one xpub are
  exact: they see one version of its entry.

## Designs that were rejected

- **Taking the tip without asking Redis when another request had just
  read it**: a request that began just after a move could be answered at
  the tip before it.
