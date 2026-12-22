# One fleet

What the store is built around, and why. For anyone who runs several stores behind one load balancer or changes
how they agree. It describes the code; it is not part of the package.

## In short

Stores behind one load balancer must give the same answer to the same question. So everything that changes
between blocks is kept once, in Redis, where every store reads it: the mempool, the balances of the addresses of
xpubs, and the block to answer from. Each store keeps only the chain, in its own database. A store alone is a
fleet of one. The cost is a Redis on every install, and a store that is behind the others does not answer.

## Words used here

The shared words (store, fleet, the pool, the tip, view, entry, turn and
others, entry included) are in [README.md](README.md). This page adds:

- **live**: a store whose report was accepted in the last ten seconds.
- **report**: at each turn, a store tells Redis which recent blocks it has, and its ballot.
- **ballot**: what a store says of itself with each report, accepted or not: its vote, and the height and work of
  its own newest block. It counts for ten seconds (`fleet:votes`).
- **keeper**: the one store that holds the keeping (its **tenure**, in Redis) and writes the pool. It changes only
  by the rules of "When the keeper changes".
- **close**: a store is close to a block when its newest block is fewer than `closeBlocks` (two) below it
  ("Close to the keeper's block").
- **next block**: the block that the keeper says it holds next, at each of its turns: its node's best block as the
  store last heard it, with its height and the work of its chain as the node gives them (`fleet:next`).
- **vote**: what a store says of the next block, with each report: it agrees (the block is on its chain), it is
  behind (its node has not given it the block yet), or it is in conflict (its node follows another branch).
- **put**: the keeper writes a transaction of its node's mempool into the pool, with nothing judged
  ([fleet-mempool.md](fleet-mempool.md)).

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
5. **The balances of xpubs live only in Redis.** A store makes the tree of
   an xpub when it has none, and every store answers from it.

## Why

Two stores that each kept their own mempool and copy of the xpubs could disagree: one has heard of a payment and
the other has not, so a wallet that asks twice sees the payment come and go; or one has a balance from the last
block, and the other from the block before.

So the fleet agrees on one block to answer from, the tip: the keeper's newest block. A request reads the chain
from its store's own database at the tip, and the pool on top of it. A store that has not imported the tip's
block yet holds the request until it has ("At each block"), and no store answers from a state older than the one
the fleet had agreed on when the request began ("The fleet only moves forward").

A single store follows the same path. That costs a Redis on every install, but leaves one design to build and
test, not two: a store alone runs exactly the code that a fleet of ten runs.

## How a request is answered

```
node ──tx──▶ keeper ──reads at tip + pool──▶ put ──▶ pool, events
node ──block──▶ block store ──▶ RocksDB (chain only) ──▶ report ──▶ tip move
request ──▶ RocksDB view at the fleet tip + pool (Query.Pooled) ──▶ answer
xpub request ──▶ tree in Redis (made at once if missing) + pool ──▶ answer
```

- **Transactions** come from the node, through the keeper, which puts them in the pool with nothing judged: the
  node took them. The keeper is the only writer of the pool, and makes one write at a time
  ([fleet-mempool.md, "Getting in: the put"](fleet-mempool.md#getting-in-the-put)).
- **Blocks** come from the node too, and go into RocksDB only ([block-import.md](block-import.md)). Each store
  reports the blocks it has. Only the keeper moves the tip, to its own newest block, and the pool and the tip
  change in one step ([fleet-mempool.md](fleet-mempool.md), "In one step").
- **A reorganisation** is a move like any other, in that same step. No answer has a transaction both confirmed
  and unconfirmed, and requests go on throughout
  ([fleet-mempool.md, "When the tip moves"](fleet-mempool.md#when-the-tip-moves)).
- **A store that is reverting blocks** may find that its chain moved between its report and its move of the tip.
  It leaves the tip for its next turn, once its chain is settled (`Unsettled` in `moveTip` of
  `Haskoin.Store.Fleet.Member`).
- **Requests** take the tip when they start. A read that finds the tip moved has the request answered again from
  the new tip. No answer mixes two blocks. A height or newest block that an answer gives is the tip's too
  (`requestBlock` of `Haskoin.Store.Web.Pinned`), and so is the block that a search by time finds (`chainOf` of
  `Haskoin.Store.Common`): never the newest block of the store or of its node, which run ahead of the tip at
  every block. An answer in pieces holds the view until its last piece is written, over HTTP/2 too
  (`untilBodyEnds` of `Haskoin.Store.Web`). A request that writes (a post of a transaction)
  does it once, however many times it is answered (`Once`). A request that finds the tip at a block that its
  store has not imported yet waits for it (`memberAwaitTip`, "At each block").
- **Xpubs** are answered at once by any store, from its tree in Redis, with the pool laid over it. A miss makes
  the tree in the request ([xpub-indexing.md](xpub-indexing.md)).

## One state for a request

**What is guaranteed.** Every answer of a route that reads (all but the reports: `/health`, `/dbstats`, the
events) is the answer of one state of the fleet, whole: the chain at the fleet tip that the request took, the pool
at the version that its first read of Redis pinned, and the trees of the xpubs, which are of the fleet tip.
Never a mixture of two states, and never an answer cut short. A request whose state is gone before it ends (the
tip moved before its first read of Redis, or is no longer one of the three that stay readable) is answered again
from the start, from a new state; once its first byte is sent, it fails loudly instead.

**How it is kept.** A handler gets two values, and has no other way to read anything:

- `WebState` (`Haskoin.Store.Web.State`): the settings, limits and metrics of the server, the prices of
  Blockchain.info, and one function to give the node a transaction (`toNode`). No database, no Redis, no member of
  the fleet, no node to ask.
- `Pinned` (`Haskoin.Store.Web.Pinned`): the state of the request. Its view of the database is a snapshot of
  RocksDB at the block of the tip; its pool reads Redis at the pin. It is made in one place, `withPinned` of
  `Haskoin.Store.Web`, from `answeringWith` of `Haskoin.Store.Fleet.Member`.

The configuration of the server, which holds the running store (`WebConfig`, `Haskoin.Store.Web.Config`),
reaches only the server and the reports. The modules of the handlers import no module that could read the store:
the compiler refuses a handler that names one, and `Haskoin.Store.Web.PinnedSpec` fails if a module of the
handlers imports a module of the store outside a short list of modules of types and pure functions.
`Haskoin.Store.Fleet.CacheSpec` asks every route while the pool and the tip move between reads, and holds each
answer to the one of a single state.

**Not pinned.** The double-spend proofs are read as the keeper wrote them last
([fleet-mempool.md, "Weak points"](fleet-mempool.md#weak-points)); no answer combines them with the pool. The
prices of Blockchain.info are each store's own, and are no state of the fleet.

## The fleet only moves forward

**The rule.** Once the fleet has agreed on a state in Redis, no store answers a request that begins more than one
second after that from an older state, and no store answers a request from a state older than one that it already
answered from. A move of the tip moves it forward, and so does a reorganisation, which is a move like any other
([fleet-mempool.md](fleet-mempool.md#when-the-tip-moves)). A request that began before the change may still end at
its own earlier state, whole.

**The state, and its order.** A state of the fleet is the fleet tip together with the version of the pool that readers
read. Two numbers in Redis order the states: the count of moves of the tip (`fleet:moves`), which rises by one at
every move, and the published version of the pool (`pool:published`), which never goes down. A state is later than
another when its count of moves is higher, or the same with a higher version.

**What guarantees it.**

1. **One move writes the tip and the published version together**, in one step of Redis (`advance` of
   `Haskoin.Store.Fleet.Pool.Decide`), and only the keeper moves, under its tenure. The counter of versions is never
   set back ([fleet-mempool.md](fleet-mempool.md#why-it-holds)).
2. **Every request takes a state that Redis held at most one second before it began.** Each store follows the news
   of the pool (`pool:news`, which the keeper appends in the step that changes the pool or publishes a version) and
   keeps the state that it read last in memory, with when it sent that read (`Haskoin.Store.Fleet.PoolView`). A
   request takes that state, with no round trip, if the read was sent less than one second before, the store has
   missed no news since it last read the pool whole, and the state is not older than any that a request of the store
   read from Redis. Otherwise it starts at the tip that the store's last turn read and checks it: the first read of
   the pool or of an xpub checks the tip in the same step that pins the version, and a request that reads neither
   asks Redis for the tip when its handler is done (`answeringFrom` of `Haskoin.Store.Fleet.Member`). A request that
   finds the tip moved is answered again from the tip that Redis has, never from memory, or 503 if Redis has none.
   The argument is in [design/pool-view-cache.md](design/pool-view-cache.md).
3. **A store without the tip's block waits.** It never answers from an older view of its own (`memberAwaitTip`, "At
   each block" below).
4. **A new keeper starts from where the last one had got to**, or from as much work ("When the keeper changes").

(1) and (4) are checked by properties (g) and (h) of [keeper.md](keeper.md); (2) and (3) by
`Haskoin.Store.Fleet.CacheSpec`.

**What is not guaranteed.**

- **A Redis that lost its data.** Requests get 503 until a store takes the keeping, and the first keeper sets the tip
  at its own newest block, which may be below the tip that was lost: the last keeper's next block, which would have
  kept a store from it, went with the data
  ([fleet-mempool.md](fleet-mempool.md#when-redis-goes-away)).
- **A Redis restored from an older copy.** The tip, the count of moves and the versions go back, under the same word,
  and the stores cannot tell: they answer from the restored state.

## At each block

The keeper imports each block as soon as its node has it, and moves the tip there at its next turn, which its import
wakes. Every other store imports the same block at its own pace. So at each block, from the move of the tip to the
end of its own import, each store but the keeper holds the requests that come, and answers them at the new tip when
its import ends (`memberAwaitTip` of `Haskoin.Store.Fleet.Member`). The wait follows events only: the import, the
member's turn, and its vote.

The time of the import (`store.block`) does not count the pool's work at the block: the keeper times that apart, as
`store.block_tip` and `store.block_pool` ([mempool-mirror.md](mempool-mirror.md), "The time of the pool after a
block").

- **What it costs.** The time of one import (`haskoin-store-bench`, see [block-import.md](block-import.md)). A request
  held meanwhile keeps its slot of the web server, as a slow request does.
- **A store whose node is late** holds its requests for as long as its node takes to hear the block: one block below
  the keeper's block, it is still close, and well. A node that never hears the block leaves its store holding its
  requests until the next block, which makes the store two blocks below and unwell; its requests are then answered
  503 at once, for the load balancer to send elsewhere.

## Close to the keeper's block

A store is **close** to a block when its newest block is fewer than `closeBlocks` (two) blocks below it (`closeBlocks`
and `close` of `Haskoin.Store.Fleet`). This is the one home of the figure. A store that is not close to the keeper's
next block is unwell (`behind`), and the keeper steps down when every other store is two blocks or more past its
block, with at least as much work. Why two, on every network, and what a burst of blocks or a stuck node does:
[keeper.md, "Why two blocks"](keeper.md#why-two-blocks).

## When the keeper changes

The keeper steps down when more of the other live stores are in conflict with its next block than agree with it (a
tie keeps it), or when every other live store is two blocks or more past its next block, with at least as much work.
A store that is merely behind, or that merely imported a block first, never counts against the keeper. When no store
keeps, a store takes the keeping only if these same rules would not make it step down at once. A change of keeper is
cheap: the new keeper repairs the pool from its node's mempool.

Nor does a store take the keeping while it is below what the fleet had reached: its newest block must have at least
the work of the block that the last keeper held next, and its node must have that much too. So a lone store that comes
back from a loss of power some blocks short, with a node that lost its newest blocks as well, waits for its node
instead of moving the tip back and emptying the pool. Until then it answers 503, or, one block short, holds its
requests.

The rules, the steps that apply them and what a checker found of them are in [keeper.md](keeper.md): "The rules", and
[keeper.md, "What the rules mean for a fleet"](keeper.md#what-the-rules-mean-for-a-fleet).

## Health

A store is unhealthy, and answers 503 to `/health` and to every request that needs the pool or an xpub, when it has
no view of the tip, is in conflict with the keeper's next block, or is two blocks or more behind it, so that the load
balancer sends the request elsewhere; any answer of its own could differ from the others. A store one block behind is
not unhealthy. The checks and their texts are in [monitoring.md](monitoring.md#health).

## When Redis goes away

Redis is a hard dependency: a store that loses its connection to it stops, and whatever runs it starts it again. What
a fleet does when Redis loses its data is in [fleet-mempool.md](fleet-mempool.md#when-redis-goes-away). Xpub trees
are built again on demand.

## What this design gives up

- **A Redis on every install**, even for one store on a laptop.
- **Redis must never evict** the pool or the fleet's keys. Run it with a `volatile-` policy and a `maxmemory`
  (`volatile-lru`): the store gives an expiry to the xpub trees and to no other key, so Redis evicts trees only.
  The store refuses to start on a Redis that would not.
- **A store behind the fleet does not answer** until it catches up, even where its own database could.
- **A store holds its requests at each block** from the move of the tip to the end of its own import, and for as long
  as its node is late.
- **A request that reads nothing of Redis asks Redis for the tip**, one round trip, when the store's view of the pool
  in memory is not fresh.
- **A request may answer from a state up to one second old**: a client that sends a transaction to one store and asks
  another for it at once may not see it yet.
- **A burst changes the keeper** when the keeper's node hears two blocks a few seconds after every other node. It is
  cheap by design: the new keeper repairs the pool by the difference with its node's mempool.
- **A fleet split three ways has no keeper** until the next block.
- **A fleet whose stores all lost their newest blocks has no keeper**, and answers 503 where a store lacks the tip,
  until a node has the work that the fleet had reached. The tip does not go back instead.
