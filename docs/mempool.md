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
| **load** | What a new keeper does first: judge again every transaction of the view. |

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
judges it again when it starts. The view is that file for the fleet: it
outlives any store. A store that takes the keeping, at its start or from
another, **loads** (`load`):

1. it reads every transaction of the view, with the time each entered;
2. it judges them again, the oldest first, at the time each entered, as
   Bitcoin Core does with `mempool.dat`. A child that comes before its
   parent is judged again after it;
3. it makes the view equal to the mempool (`resync`): what the mempool
   refused leaves the view.

What the view never had, a node of the store names again when the path
into the pool reads its mempool ([mempool-ingestion.md](mempool-ingestion.md)).
So nothing is lost that a node still has.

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

## Weak points

- A store that is not the keeper waits for the keeper: ten seconds at
  most for each transaction, one at a time from its path into the pool.
- A transaction that the mempool refused is fetched again when a node
  names it again: the store keeps no filter of recent refusals, where
  the nodes do.
- The keeper's load judges the whole view in one go, a minute or more
  for a full mempool, during which no transaction is judged.
