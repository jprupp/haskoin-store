# The mempool of the node, kept by one store

How the stores of a fleet decide which transactions the pool holds, as
the reference nodes decide it, and how the pool in Redis follows. The
code is `Haskoin.Store.Keeper` and `Haskoin.Store.Fleet.Keeper`. This
page describes the code; it is not part of the package.

## In short

A node relays a transaction only if its mempool takes it. Whether it
takes it depends on everything else in the mempool: a transaction that
spends the same coin as one already there, a chain of unconfirmed
transactions that is too long, a mempool that is full. The store used to
let the newest of two conflicting transactions win, whatever it paid,
and had no limits. So its pool could hold what the node refused, and the
other way round.

Now one store of the fleet, the **keeper**, holds the mempool of the
node in memory: the one of haskoin-core, which is Bitcoin Core 32.1's on
Bitcoin and Bitcoin Cash Node 29.2.0's on Bitcoin Cash. Every
transaction is judged by it. The pool in Redis, which the API and every
store read, is its **view**: it is told what entered, and what left and
why. The cost: one store does the judging for the whole fleet, and a
transaction waits for a keeper while none is there.

The keeper also writes its mempool through to its own database, as
Bitcoin Core keeps `mempool.dat`. So the pool survives what Redis does
not: a new empty Redis, a `FLUSHALL`, a snapshot of Redis that is
minutes old, a store killed, a machine that crashes.

## Words used here

The shared words (store, node, fleet, the pool, the tip, view) are in
[README.md](README.md). This page adds:

| Word | What it means here |
| --- | --- |
| **the mempool** | The value of haskoin-core that the keeper holds: the node's own mempool, with its rules. |
| **keeper** | The store that holds the key `fleet:keeper` in Redis, a lease of ten seconds. |
| **the view** | The pool in Redis, made to say what the mempool holds. |
| **judge** | Give a transaction to the mempool, which takes it or refuses it as the node does (`acceptToMemoryPool`). |
| **departure** | A transaction that left the mempool, with the reason of the node: block, conflict, replaced, expiry, sizelimit, reorg. |
| **owed** | A change to the view that a decision of the pool could not write yet. |
| **load** | What a new keeper does first: judge again every transaction of the view and of its records. |
| **records** | The keeper's mempool in its own database: each transaction with the time it entered (`Haskoin.Store.Fleet.Records`). |

## Where the mempool lives, and why there

1. **In memory, in one store.** The mempool of haskoin-core is a value:
   its clusters, its order of mining, its minimum fee. It cannot be kept
   in Redis piece by piece and stay the node's. Two stores that each
   kept one would each take one of two conflicting transactions.
2. **In the store that keeps the lease.** Every store of the fleet can be
   the keeper: each validates, each has the chain in its own database.
   At each second each store asks Redis for the key `fleet:keeper`, in
   one call (`holdLease`): it takes it if nobody has it, and renews it if
   it has it. A store that stops for ten seconds loses it, and the next
   store to ask takes it.
3. **On top of the fleet tip.** The view lives on top of the tip
   ([tip-first.md](tip-first.md)), so the mempool does too. It must see
   every block that the tip goes through, in order, and every block that
   it leaves (below).

### What the other stores see

A store that does not keep the pool reads the view, as before: every
answer of the API comes from Redis at the tip. It still fetches the
transactions that its own node names, and those that a client submits
to it. It judges none of them: it sends each to the keeper, through the
**inbox**, and gives the keeper's verdict as its own (`forward`):

1. it asks Redis who keeps the pool. If nobody does, it answers at once:
   the path into the pool is told to ask again, and a client gets 503
   with `no-keeper`, "no store of the fleet keeps the mempool now";
2. it puts the transaction at the end of the list `fleet:inbox`, with a
   number of its own, and waits up to ten seconds on the list
   `fleet:answer:<number>`;
3. the keeper takes up to a hundred requests at a time from the inbox
   (`drainInbox`), judges each as if a peer or a client had given it to
   the keeper itself, and answers each in its list, which expires after
   half a minute;
4. with no answer in ten seconds, the path asks again, and a client gets
   503, "the store that keeps the mempool did not answer in time".

The inbox keeps the newest 100,000 requests. A request that nobody
answers in time is still judged when a keeper takes it; its answer
expires unread. Before the inbox, such a store judged alone: it ran the
relay rules and the scripts, and let a conflicting transaction replace
an older one whatever the fee.

### When the keeper restarts

Bitcoin Core writes its mempool to `mempool.dat` when it stops, and
judges it again when it starts. The keeper has two such files: the view,
which outlives any store, and its records, which outlive Redis. A store
that takes the keeping, at its start or from another, **loads** (`load`):

1. it reads its records, and every transaction of the view that the
   records lack, each with the time it entered;
2. it judges them all again, the oldest first, at the time each entered,
   as Bitcoin Core does with `mempool.dat`. A child that comes before its
   parent is judged again after it. What a block confirmed meanwhile,
   what conflicts with the chain, what the mempool has no room for, is
   refused;
3. it makes the records equal to the mempool, and then the view
   (`resync`): what the mempool refused leaves both.

What neither had, a node of the store names again when the path into
the pool reads its mempool ([mempool-ingestion.md](mempool-ingestion.md)).
So nothing is lost that the keeper or a source still has.

### When Redis loses its data

A store that serves often has no source of the mempool: peers of
Bitcoin Core refuse `mempool` to a store that they do not whitelist, and
a peer announces a transaction once. Before the records, a pool lost
with Redis came back only as its transactions were mined. On a main
network most of a mempool is hours old.

**Written through.** Each step of the mempool writes what entered, with
the time it entered, and what left, in one batch of RocksDB, under the
key `0x48` and the id of the transaction (`Haskoin.Store.Fleet.Records`):

| Step | What is written |
| --- | --- |
| a transaction judged, alone or with its parent as a package | what entered, and what it replaced or evicted |
| a block that the tip goes up through | what left: the block's transactions and what conflicts with them |
| a reorganisation | what left, and what came back |
| a load | the records made equal to the mempool |

The batch is written right after the mempool decided and before the view
is told. So the records never lack what the view was told by this store.

**Read back** whenever the keeper starts from the pool: when it takes the
keeping, when it finds its lease gone (Redis emptied, or started again
without its data), when the pool was started again, and when it could not
follow the tip. Each time, the load judges the records with the view.
Nothing is taken at its word: a record that a block confirmed since, that
conflicts with the chain, or that no longer fits, leaves. Only a refusal
deletes a record: one that the load could not judge, because the store
could not read what the chain says at the tip, waits for the next load.

**The invariant.** While a store keeps the pool, its records are its
mempool after the last step that the mempool took. Only the keeper
writes them, because only the keeper sees each change of the mempool:
the other stores read the view when they answer, and are told of no
change. A store that does not keep the pool has the records of the last
time it kept it, or none: they wait, unchanged, and its next load judges
them with the view and makes them equal to the mempool. A step that
fails after it wrote, because the tip moved under it, leaves the records
one step ahead of a mempool that will take that step again.

**What a crash loses.** The batches go through the write-ahead log of
RocksDB without `fsync`, as every write of the store does. A store killed
with `SIGKILL` loses nothing: the kernel has what it wrote. A copy of the
database taken while the store runs, as a server takes to upgrade a
store, holds the mempool of that moment. A crash of the whole machine
can lose what the kernel had not written to the disk yet, about the last
half a minute with the default settings of Linux (the kernel writes back
what is 30 seconds old; RocksDB is left at its default, and the store
sets nothing). That was chosen: an `fsync` for
each of the ten transactions of a second would cost a write to the disk
each, for transactions that the network still has (measured: 1.2 ms for
each `fdatasync`, 6 ms at the 99th percentile, about 2 % of the time of
a disk at 15 writes a second).

**What it costs**, measured on a desktop with the release build
(`haskoin-store-bench reload`, transactions of one or two inputs, P2WPKH
and P2PKH, real signatures, chains of up to three):

| What | Cost |
| --- | --- |
| writing one transaction, one batch | 12 microseconds |
| a block that takes 3,000 transactions out | 12 milliseconds, one batch (build of development) |
| 100,000 transactions on disk | 27 MB |
| reading 100,000 back, for a load | 1 second |
| judging 100,000 again, scripts checked | 22 seconds on Bitcoin, 11 on Bitcoin Cash |

The load judges what it read as it judges the view, and fetches from
Redis only what the records lack, so the records add a second to the
load. Every script is checked again: a record is taken at its word for
nothing. The records are never in memory but for the length of a load:
the mempool is the only copy that the keeper holds.

**During a load** the store serves from Redis as before, and `/health`
does not change: `synced` and `primed` come from the ingestion. The
keeper judges nothing else meanwhile: an offer waits for the load, the
events of the peers wait in the queue of the ingestion (20,000 deep;
past that, an event of a peer is dropped and the machine told, as at any
time), and the requests of the other stores time out after ten seconds
and are asked again. The log says when the load starts, with how many
transactions come from the records and how many from Redis only, then
every 10,000 judged, then when it ends.

**An older database** has no records, and needs no new version and no
migration: the keeper writes them from its next load on. The keys `0x07`
and `0x08` of the mempool of versions before 1.16 are not reused, since
such a database may still have them. A record that cannot be read is a
damaged database: the store stops with `CorruptRecord`, which names the
key, rather than lose a transaction without a word.

**Rejected:**

- **The persistence of Redis alone.** Its snapshots lag by minutes, and
  a new Valkey, or a deleted dump, has none.
- **A file written when the store stops**, as `mempool.dat`. A store that
  is killed, or a machine that crashes, writes nothing, and a copy of the
  database taken while the store runs would have an old file or none.
- **Every store records the pool.** A store that does not keep the pool
  would have to read the whole view again and again to follow it.

`/health` says nothing new. The records bring back a pool that is judged
again, which `synced`, `sourced` and `primed` already describe: a store
with no source says `synced` once it has a peer and the chain, whatever
the records brought back, as the owner decided.

A keeper that finds the key `fleet:keeper` gone, and takes it anew,
loads too (`holdLease` says that it was taken, not renewed). The key
goes when Redis loses its data, emptied or started again without it,
and when the lease runs out. Either way the view may no longer be the
keeper's mempool: after a loss it is empty, and the keeper that held its
mempool on would answer "already in the pool" to every transaction that
the path brings back, and write none of them. So it lets its mempool go
and loads the view at its next turn, as a new keeper does; the path into
the pool reads its nodes again after a loss, and brings back the rest.

## A transaction, from a peer or a client

| Comes from | Rules of the node | What the store answers |
| --- | --- | --- |
| a peer, through the path into the pool | `acceptToMemoryPool` | to the path: settled, an orphan with its missing parents, or refused with the class of the node, which says whether to hold it against the peer ([validation.md](validation.md)) |
| the node of `--node-rpc`, whose RPC gave its body (`FromNode`) | `acceptToMemoryPool` on the trusted path of haskoin-core: no script, no standard rule, no fee rule ([validation.md](validation.md#what-the-node-of-the-operator-sends)) | as for a peer |
| a client, `POST /transactions` | `sendrawtransaction` with its defaults: a fee of at most 0.1 BTC for 1,000 virtual bytes, or 0.1 BCH; a transaction in a block is not judged | 400 with the message of the node, such as `insufficient fee, rejecting replacement ...` on Bitcoin or `txn-mempool-conflict (code 18)` on Bitcoin Cash; 200 if a block has it; otherwise it enters the pool at once and is handed to the peers ([publishing.md](publishing.md)) |

A package, a child with its parents, is judged as `submitpackage` does
(`admitPackage`), on Bitcoin only: Bitcoin Cash Node takes none. Nothing
of the store sends a package to it yet: the path into the pool offers
one transaction at a time, and an orphan waits for its parent there. So
a parent that pays too little alone is refused, as by a node that is
sent it alone.

What the mempool took enters the view with the decision of the pool
that offers (`poolOffer`), naming what it replaced. What left for any
other reason (evicted from a full pool, expired) is withdrawn
(`poolWithdraw`). A decision that cannot write now, while a store moves
the tip, leaves the change owed, and the keeper writes it at its next
turn (`flush`). If the view answers in a way that shows it differs more
than that, the keeper compares all of it with the mempool (`resync`).

A transaction that the mempool took enters the script cache, as before.
The keeper, not Redis, expires what is too old: after
`--mempool-timeout` days, 14 by default, the two weeks of the nodes.

## Blocks

Any live store moves the tip. The move itself takes out of the view what
the blocks confirmed and what conflicts with them, and gives back what a
reorganisation abandoned ([tip-first.md](tip-first.md)). Before the
keeper judges anything, and at each of its turns, it brings the mempool
to the tip (`catchUp`), with the blocks between, read from its database:

1. **Up the chain.** `connect`: the transactions of the blocks leave the
   mempool, with what conflicts with them (`connectBlock` of Bitcoin
   Core, `removeForBlock` of Bitcoin Cash Node). The move already did the
   same to the view, so nothing is written.
2. **A reorganisation.** `reorganise`: the blocks taken off give their
   transactions back, the blocks of the new chain take theirs out, and
   the node judges again what came back, without the limits of fee
   (`maybeUpdateMempoolForReorg`, `updateMempoolForReorg`, which on
   Bitcoin Cash takes the whole mempool out and back in first). The
   mempool then holds less than the move gave back to the view, so the
   view is compared with it and follows (`resync`).
3. **Too far, or the pool was started again.** The keeper loads again
   from the view. So it does when the view of the database at its former
   tip is gone, which it would never see again, and after five turns that
   could not reach the tip. A load waits for a view of the tip: without
   one it would judge nothing and empty the view.

The blocks of a move are given to the mempool as one list on each side,
where the node gives them one block at a time. What leaves and what
comes back is the same set; the order of the set of disconnected
transactions, and so the order of re-judging, can differ.

## Orphans and requests: where the boundary is

The nodes keep orphans and track which peer to ask for what
(`TxOrphanage`, `TxRequestTracker`, and on Bitcoin Core `TxDownloadManager`).
haskoin-core has all of them as pure values. **The keeper uses none of
them.** The path into the pool, `Haskoin.Store.Ingest`, already owns
both jobs for the store: it tracks every id that a peer names, asks one
peer at a time, holds a child whose parent the pool lacks and seeks the
parent from every peer. haskoin-node is wiring the protocol machines of
haskoin-core to a tracker of its own (branch `node-next`); when the
store moves onto it, the tracker will be there, and the keeper still
judges only.

The boundary, then: **a transaction reaches the keeper only when it is
complete enough to judge.** The keeper answers "missing" with the
parents that neither the chain nor the mempool has, and the path does
the rest.

## Double-spend proofs, on Bitcoin Cash

Bitcoin Cash Node refuses the second spend of a coin (no replacement).
When it does, and the first spend has no proof yet, it makes a
double-spend proof of the two, checks it, and attaches it to the first.
The mempool of the keeper does the same, with the node's bytes and ids
(`madeProofs` of each judgement, `proofs` of the mempool). A proof lives
as long as its transaction is in the mempool, and goes back to the
orphan proofs when it leaves, as in the node. The keeper logs each proof.

The keeper writes the proofs of its mempool to Redis whenever they change,
whole, in one transaction of Redis (`writeProofs`): the hash
`fleet:dsproofs` from the id of each proof to its transaction and its
bytes, and the hash `fleet:dsproof-tx` from the transaction to the proof.
A proof is small and a mempool holds few, so writing the set whole costs
little and leaves no proof of a transaction that left. Every store of the
fleet reads them (`memberProofIds`, `memberProof`) for two routes that
follow the node's RPC with its default verbosity:

- `GET /dsproof`: the ids, as `getdsprooflist`.
- `GET /dsproof/{id}`: one proof, by its id or by the id of its
  transaction, with the fields of `getdsproof` (`proofValue`): the bytes
  in hexadecimal (verbosity 1), the id, the transaction and the coin (the
  default verbosity), and the two spenders (verbosity 3). The node also
  finds a proof by its coin, gives the path of an orphan proof and the
  descendants of the transaction, and writes the pushes of a spender as
  assembly; the store does none of these, since its pool keeps no orphan
  proofs and no descendants.

The store does not relay proofs to its peers (`dsproof-beta`), and takes
none from them.

## How it is known

| Claim | How it is known |
| --- | --- |
| The mempool judges as the node does | proved by nothing here: haskoin-core holds it to the nodes in Podman ([its documents](https://github.com/jprupp/haskoin-core/tree/master/doc/validation)) |
| The keeper's words for the node's answers (class, message, what left) | tested: `Haskoin.Store.KeeperSpec`, on both chains, without a node |
| A transaction of the node's RPC skips its scripts, one of a peer does not | tested: `Haskoin.Store.KeeperSpec`, on both chains, with a bad signature |
| The submit route answers with the mempool's words | tested: `Haskoin.Store.Web.PublishSpec` |
| A store with a keeper refuses and takes what its node does | tested against both nodes in Podman: `Haskoin.Store.KeeperNodeSpec` |
| The proofs in Redis are the node's | tested against Bitcoin Cash Node in Podman: `Haskoin.Store.KeeperNodeSpec`, by id and by transaction, field by field with `getdsproof` |
| One keeper at a time | by construction, for as long as clocks agree within a lease: the lease is set in one call. A keeper that stalls longer than ten seconds and goes on can write once more after another took over; the next load of the new keeper does not see it, the next resync does |
| The view equals the mempool | not proved: it follows by owed changes and comparisons, tested only |
| The records read back as written, fail loudly when they cannot be read, and are made equal to the mempool | sampled and tested: `Haskoin.Store.Fleet.RecordsSpec` |
| The pool of a store with no source comes back after a restart, a new empty Redis, a `FLUSHALL`, a crash with an older Redis, and in a copy of the database taken while it runs, without what a block confirmed meanwhile | tested against Bitcoin Core and Bitcoin Cash Node in Podman: `Haskoin.Store.PoolKeptSpec`; four of the five failed before the records |

## Weak points

- A store that is not the keeper waits for the keeper: ten seconds at
  most for each transaction, one at a time from its path into the pool.
- A transaction that the mempool refused is fetched again when a node
  names it again: the store keeps no filter of recent refusals, where
  the nodes do.
- The keeper's load judges the whole view in one go, half a minute or
  so for a full mempool, during which no other transaction is judged.
- Only the keeper records. A fleet that loses Redis and the database of
  its keeper at once gets back only what its next keeper recorded the
  last time it kept the pool.
- A store that kept the pool long ago judges its old records with the
  view when it takes the keeping again. On Bitcoin Cash, where the first
  seen of two spends wins, an old record can win over a transaction of
  the view that entered after it left, if it fits again.
- A machine that crashes can lose the last half a minute of records.
