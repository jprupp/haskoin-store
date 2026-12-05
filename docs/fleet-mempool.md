# The mempool: one pool in Redis

How the stores of a fleet keep one mempool in Redis, and why the design
holds. The design around it is in [one-fleet.md](one-fleet.md). This page
describes the code; it is not part of the package.

## In short

Stores that answer from the same block must also answer from the same
mempool. So the fleet keeps one mempool in Redis, the pool, and every
answer reads it. The pool is the mempool of the node, mirrored: one
store, the keeper, follows what its node says of its mempool and writes
it to the pool, and judges nothing, since the node did
([mempool-mirror.md](mempool-mirror.md)). The keeper also writes each
transaction to its own database, the records, so that the pool comes back
when Redis loses it. No store answers from the records. The pool is always
valid on top of the tip, and the two change together: each change is a
decision, applied in one step or not at all ([concurrency.md](concurrency.md),
"Decisions in one step"). The cost: a store without Redis knows nothing of
the mempool, and is unhealthy. The tests hold the decisions to a pure
model, and to the Lua script that they replaced. The [weak
points](#weak-points) are near the end.

## Words used here

The shared words (store, fleet, the pool, the tip, view, decision, turn and
others) are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **keeper** | The one store of the fleet that holds the lease ([mempool-mirror.md](mempool-mirror.md)), and so writes the pool. |
| **offer** | The keeper hands one transaction of its node's mempool to the pool, with what it read of the chain. |
| **flag** | Sent with an offer, one for each input: is the output that it spends unspent at the tip? |
| **taken**, **known** | Answers to an offer: the pool put the transaction in, or had it already. |
| **late** | Answer to an offer: not now. The tip moved, or the pool is busy with a move. The keeper offers again. |
| **conflict** | The transaction spends an output that a transaction of the pool already spends. |
| **rival** | A transaction of the pool that spends an output that another one also spends: one being offered, or one of a block. |
| **orphan** | A transaction that spends an output that is neither unspent at the tip nor made in the pool. A parent is missing. |
| **replaced** | Lost its output to another transaction: one offered in its place (by fee), or one of a block. |
| **withdraw** | Remove a transaction from the pool unconfirmed, with everything that spends from it. |
| **marked** | Still in the pool after a move of the tip, but listed as leaving (`pool:leaving`). |
| **take out** | Remove a marked transaction from the pool and from all that mentions it (`takeOut`). |
| **live** | A store whose report of its blocks was accepted in the last ten seconds. |
| **the floor** | The right of one store to change the pool alone while it moves the tip ([concurrency.md](concurrency.md), "The floor"). |
| **abandoned block** | A block that a reorganisation dropped from the chain. |
| **restart** | The pool is emptied and the tip moved, when no store can say what the blocks did. |
| **the epoch** | A random number in Redis (`fleet:epoch`). Gone or changed, it says that Redis lost its data. |

## What Redis holds

- **The tip** (`fleet:tip`): the block that every store answers from.
- **The pool**: the transactions, with what each spends, what spends each
  output, the children of each transaction, its body, the time it first
  entered a mempool, and, for every address, its transactions, its outputs
  and their sums.
- **The tokens of the pool** (CashTokens, on Bitcoin Cash): for each
  category, its transactions and the outputs that hold it, and for each
  address and category, the sums of a token balance. The store reads the
  tokens of each output and sends them with the transaction, so nothing in
  Redis reads a token prefix ([cashtokens.md](cashtokens.md)).
- **Two counters** next to the tip: how many times the tip moved
  (`fleet:moves`), and how many times the pool was restarted
  (`fleet:restarts`).
- **A stream of events** (`fleet:events`): what entered, what left, which
  blocks the tip went through.
- **The lease** (`fleet:keeper`) of the keeper, the keeper's status for
  `/health`, and the double-spend proofs of Bitcoin Cash Node
  ([mempool-mirror.md](mempool-mirror.md)).

Only the decisions of the pool (`Haskoin.Store.Fleet.Pool.Decide`) write
the pool and the tip. Each is applied in one step: the two change together
or not at all, and a decision that fails has written nothing. While a store
moves the tip it has the floor: the offers of the others are late, and are
made again a moment after.

## Getting in: the offer

How a transaction gets from the node to an offer is a machine of its own,
`Haskoin.Store.Mirror`, with a document of its own
([mempool-mirror.md](mempool-mirror.md)). In brief: the keeper hears from
its node that a transaction entered its mempool, fetches it from the node,
and offers it at once (`memberOffer`). A store that does not keep the pool
offers nothing. An offer is of one transaction, and it comes after the
offers of the transactions that this one spends from: the node lists its
mempool parents first, and the mirror fetches in that order.

The offer, in order:

1. The store takes the tip, and opens its own view of its database at that
   block. A store without that view offers nothing (**late**).
2. If that view has the transaction confirmed, there is nothing to offer
   (`InBlock`): the node told of it after the store took the block. A
   coinbase that no block of the view has is not offered either
   (`Coinbase`): a node tells of the coinbase of a block that it takes
   back, and no mempool holds one.
3. It reads each output that the transaction spends, from that view or from
   the pool. If one is in neither, the transaction is an orphan, and
   nothing is sent.
4. It sends one flag for each input: whether the output is unspent at the
   tip, in that view.
5. The decision (`offer`) answers **late** if the tip is no longer the one
   that the store read, if a store has the floor, or if a transaction is
   marked.
6. It answers **known** if the pool has the transaction.
7. It answers **conflict** if an input spends an output that a transaction
   of the pool already spends, unless the store names that rival as
   replaced.
8. It answers **orphan** if an input spends an output that is neither
   unspent at the tip (by the flag) nor made by a transaction of the pool.
9. Otherwise the transaction is **taken**. It goes in with the time at
   which the keeper took it, and an event says it entered.

The store judges nothing: no script, no fee, no rule of relay. The node
took the transaction, and that is all the pool needs to hold it. What
the pool checks is its own: that the transaction is valid on top of the
tip and conflicts with nothing in it.

What the keeper does with each answer:

| Answer | What the keeper does |
| --- | --- |
| Taken, or known | Records the transaction in its database, and goes on. |
| Orphan | Keeps the id, and offers it again when the pool has taken another transaction, or when the tip moves. |
| Conflict | Offers it again at once, naming the rivals as replaced: the node took it in their place. If that offer is not decided either, as when a new rival came, it offers it again later. |
| Late | Stops, and offers it again at the new tip. |

**Replacement by fee** works through the conflict rule. For example, X is
in the pool and spends output A:0. The node replaces X by Y, which also
spends A:0. On Bitcoin Core the node says that X left, and the keeper
withdraws it before it offers Y. On Bitcoin Cash Node the node says
nothing of X, and the keeper offers Y first, and is told of a conflict
with X. It offers Y again, naming X as replaced. The decision withdraws X,
then puts Y in.

**A store ahead of the tip** may have transactions that spend outputs of
its newer blocks. Their flags say "not unspent at the tip". So they come
back as orphans, and wait until the tip catches up.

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

A store whose turn finds that all live stores have a newer block in common
moves the tip there (`moveTip`).

1. **It reads what the blocks did** between the old tip and the new one,
   from its views of its database:
   - the transactions that they confirmed, which leave quietly, with no
     event;
   - the outputs that they spent, whose rivals in the pool leave with
     everything that spends from them;
   - across a reorganisation, the transactions of the abandoned blocks,
     read from the view at the old tip. They come back into the pool.
     Coinbases cannot, and what spends from those leaves. A store without a
     view of the old tip does not move the tip: another store may have it.
2. **It hands all of it to one decision** (`advance`), in one call, with
   the xpub entries ([xpub-indexing.md](xpub-indexing.md)).
3. **The decision checks** that the tip is still the one that the store
   read, and that the new block is still the one that the live stores agree
   on. Then it changes the pool, moves the tip, counts the move, and tells
   the blocks as events.

Two stores that try at once move the tip once: the second finds the tip
changed.

For example, P is in the pool and spends output A:0. A block confirms Q,
which also spends A:0. P is a rival of Q and can never be confirmed. It
leaves, with everything that spends from it.

### The tip first, and the pool lets go after it

Nearly every move is over new blocks alone. Such a move takes nothing out
of the pool. It only marks what has to leave, and the tip is at the new
block. [tip-first.md](tip-first.md) walks through it, with the reasons, the
costs and the tests. In summary:

- **What is marked** (`pool:leaving`, one field for each transaction): a
  transaction that a block confirmed, with nothing in its field; and a
  rival of a transaction of a block, with everything that spends from it,
  each with the transaction that replaced it and the height.
- **Taking out** comes afterwards, a few at a time (`takeOut`, two hundred
  to a decision). Each transaction leaves as it left when the move did
  everything. The store that moved the tip does it, and so does any store
  at its next turn, for a store that stops in between.
- **Why.** Taking a full block's transactions out in the move made the tip
  wait: the tip of a server was five to fifteen seconds behind its node at
  every full block, and once, on a machine short of memory, Redis answered
  nobody for twenty-three seconds. Marking is one write for each
  transaction, decided in a tenth of the time whatever the number of cached
  xpubs, and no step of the taking out is long.

What makes it right is that nobody sees a marked transaction:

1. **Writers wait** (`leavingHeld`). While a transaction is marked, an
   offer is late, a withdrawal takes nothing, no entry of the cache is
   built, dropped or evicted, and the next move waits. The same things wait
   while a store has the floor.
2. **Readers help.** A read that would go by a marked transaction takes it
   out first ([Reading](#reading)). So every answer is that of a pool that
   has let go of everything.
3. **Anyone may take out, in any order.** A transaction that is no longer
   marked is left alone. So two stores, or a store and a request, take
   nothing out twice.

A move that undoes a block still takes everything out in its own step, as
all moves once did. A transaction that comes back to the pool has to find
what the new blocks did already done.

### What the blocks replaced

The pool also keeps what the blocks replaced, so that every store answers
410 alike for a transaction that lost to one of a block.

- **A transaction of the pool** leaves when it, or one that it spends from,
  spent an output that the new blocks spend. The pool keeps it with the
  transaction of the block that spent that output, and the height of its
  block. The store that moves the tip gives both with each output that the
  blocks spent (`pool:rep`, with `pool:repby:` by the transaction that
  replaced it and `pool:repat` by height).
- **A payment of an abandoned block** that a new block replaced is not in
  the pool, and the store no longer has it: it has imported the new blocks
  and deleted it. It is not kept: the pool would keep it (`pool:lost`,
  until a move confirms the transaction that replaced it) if the store
  that moves the tip named it, but the database keeps no record of what
  a block replaced, so the store names none (the field `lost` of
  `PoolChange` is always empty) and such a payment answers 404.
- **A transaction that the mirror took out** of the pool, because the node
  no longer had it (`withdrawGone`, `Haskoin.Store.Fleet.Pool.Decide`), is
  kept as gone, by the outputs that it spent, with the height of the
  fleet tip when it left (`pool:gone`, `pool:goneout` by output,
  `pool:goneat` by height). A later block that spends one of those
  outputs replaced it: it is kept as above, with the transaction of the
  block and its height, and answered 410. A block that confirms the
  transaction itself only forgets it, and so does its return to the pool.
  This covers what the node dropped because something else spent the
  same: replaced by fee on Bitcoin Core, a spend of a coinbase that a
  reorganisation made immature again, a double spend that a block
  carried. A spender that is only in the pool does not make it replaced
  yet: the 410 names the block that replaced it, and comes with that
  block.
- **It is forgotten** in these cases: the transaction that replaced it
  comes back from an abandoned block; the tip is 2,016 blocks past its
  height; the pool is restarted. What is gone is forgotten 2,016 blocks
  after it left, the two weeks for which both nodes keep a transaction in
  their mempool (`-mempoolexpiry`, 336 hours), and a hundred thousand at
  most are kept, the oldest forgotten first (`goneMost`).

Not kept: a transaction that the node let go and that no block replaced.
That answers 404.

## When nobody can say what the blocks did

A store goes through 50 blocks at most. Two cases are past that:

- **It does not have the old tip** at all. It may then restart the pool and
  move the tip, but only when it is the one store that is live: another
  might know. A store whose report was refused is not live, and moves no
  tip at all. A reorganisation from a tip that it has but cannot read is
  not this case: it waits.
- **The way is longer than 50 blocks.** That is true for every store, so
  any of them may restart the pool and move the tip.

Either way the decision also empties the xpub cache, whose pool layer is
gone, and counts the restart (`fleet:restarts`). Each store sees the count
change at its turn (`noteRestarts`), and fills the pool again as after a
loss of Redis, below.

A store reads the count after it reads the tip, and counts the refill
before it notes that tip: the store that restarted the pool in the same
turn, any other at its next. Whoever reads the tip and then the count
never sees the store at the new tip without the emptying. That is what
keeps the keeper from saying that its mempool is `synced` in the moment
between having its blocks and the restart: the mirror hears the refill
(`PoolLost`) as soon as the member counts it.

## When Redis loses its data

Redis keeps the epoch (`fleet:epoch`, set if missing). A store that finds
it gone or changed at its turn (`noteEpoch`) forgets its tip, and is
unhealthy until the fleet has a tip again. The first turn sets one, since
every live store reports. Then the store fills the pool again.

The keeper finds the key of its lease gone too (`TakenAnew`), and starts
from the pool again: its mirror reads the node's mempool and its own
records, which are the copy of that mempool in its own database
([mempool-mirror.md](mempool-mirror.md), "The store's pool, as the machine
sees it"). A restart of the pool, and a loss of Redis that the member
counts as a refill, feed the machine `PoolLost`, and it does the same. So
the pool comes back from the node within a few seconds, and what the
node no longer has leaves with the records. The records are what keeps a
Redis put back to an older snapshot from deleting what the store holds:
the reading takes the union of the pool and the records.

This is tested against both nodes: a store whose Valkey is emptied
while it runs says so once, and has the mempool of its node again
within fifteen seconds, without being started again (`valkeyFlush` in
`Haskoin.Store.MempoolSpec`).

## Filling the pool again

The keeper reads the whole mempool of its node when it has a reason to,
and on no clock ([mempool-mirror.md](mempool-mirror.md) has the rules and
the proof that every loss is repaired). It reads it:

- when its subscription to the node is made, since what the node
  published before is lost;
- when a message of the node was lost, which the counter of its topic
  shows;
- when the pool lost what it had, after a loss of Redis or a restart;
- when the store takes a block back, since a node does not announce again
  the transactions that it puts back in its mempool;
- on Bitcoin Cash Node, at each block, since it says nothing of the
  transactions that it lets go.

A reading asks the node for its ids, and the pool for what it has, and
fetches only what the pool lacks. So reading a mempool that the pool
already has costs the list of its ids and no more. A store that does not
keep the pool does none of this: it reads the pool in Redis when it
answers, and takes the keeper's word for how the mirror stands
(`/health`, `mempool`).

## Reading

A request takes the tip, opens the store's own view of its database at that
block, and lays the pool on top (`Haskoin.Store.Database.Query.Pooled`).
Every read of the pool names the tip, and `read.lua` refuses it if the tip
moved. The request is then answered again from the new tip. So no answer
mixes a block with a pool that belongs to another block.

**One block, but not one moment of the pool.** A transaction can enter
between two reads of the same request, and a balance and a list can differ
by it. Reads of an xpub are exact: they see one version of its entry, and
the request is answered again if the entry changes.

**Marked transactions are never read.** After a move, the chain at the tip
has the transactions that the blocks confirmed, and the pool still has
those that are marked. A read that would go by one of them says so, names
them, and reads nothing. The store takes those out and reads again
(`poolRead`, and the reads of the cache).

Which those are is known without reading every marked transaction:

- What the pool keeps for an address is written by the transactions at that
  address and by no other. The same holds for a category of tokens.
- An entry of the cache lists every transaction at its addresses.
- A transaction and an output are read with what spends them.

A read that goes by no marked transaction reads the pool as it will be once
they are all out. The list of the whole pool is read without them.

## What a fleet reads of a store's database

RocksDB holds the chain alone. A fleet reads:

- **The blocks between two tips** (`moveTip`): the blocks, and the records
  of the transactions that they confirmed, with their inputs. Across a
  reorganisation it also reads the transactions of the abandoned blocks,
  from the view at the old tip, since a reverted block's transactions leave
  the database.
- **The chain at the tip**, through a view of the database at that block,
  for the offer and for every request.

The block store imports a block [in stages](block-import.md), and takes a
mined block to be valid without checking it. That changes nothing here: for
a block that could be mined, the import leaves the chain's column families
as they always were.

## Why it holds

These hold after every decision:

- **Valid at the tip.** Each input of each transaction of the pool spends
  an output made by another transaction of the pool, or an output that is
  unspent at the tip. An offer checks it. A move of the tip removes what
  the new blocks confirmed or spent, and what depended on what they
  abandoned.
- **No double spends.** At most one transaction of the pool spends each
  output. The decision that puts a transaction in checks the spender of
  each input in the same step.
- **Closed under parents.** Removing a transaction removes everything that
  spends from it, except when it was confirmed.
- **Tip and pool together.** Only a decision of the pool changes either, in
  one step, after checking the tip that it was given. Reads check the tip
  too.
- **What a block took out is out, or marked.** After a move, each
  transaction that the blocks confirmed or replaced is out of the pool or
  marked, in the same step as the tip. Nothing but the taking out changes
  the pool while one is marked, and no read goes by one. So the first three
  rules hold of the pool without the marked transactions, which is the pool
  that every request sees.

The flags are worked out in the store, outside Redis. That is safe: they
are about the chain at one block, which never changes, and the decision
refuses the offer if the tip is no longer that block.

## Weak points

**1. Redis losing data.** The epoch tells the stores (see above). The
keeper reads its node's mempool again, so the pool comes back whole, and
xpub entries are built again on demand. Its records matter only for what
the node lacks: a keeper whose database is lost with Redis, or a new
keeper whose records are old, has nothing to give the node back.

**2. Redis eviction would corrupt the pool.** With a memory limit and a
policy that evicts keys, Redis can drop one key of the pool and keep the
others: a spender without its transaction, sums that do not add up. The
pool has to live in a Redis with `maxmemory-policy noeviction`. The store
does not check it.

**3. A restart is abrupt for clients.** When the pool is restarted, the
events do not say that its transactions left. Only the new block is told,
not the ones skipped. A client of `/events` should read again what it
follows when it sees a block that it cannot connect. The emptying walks
no key space: the script keeps an index of the keys of the pool and of
the cache, and deletes those (`docs/concurrency.md`, "The index of an
area"). A Redis that other programs share sees a pause as long as the
keys of the pool take to delete, and no more.

**4. The store trusts its node.** It checks no script and no rule of
relay. A transaction that the node took is in the pool, and every store
shows it until the node lets it go, a block confirms it or a block
conflicts with it. That is no risk when the node is the one you run,
which is the only case the store is made for.

**5. The pool follows the node's mempool, with a delay on Bitcoin Cash
Node.** That node never says that a transaction left. A transaction that
it evicted for a low fee, or let expire, stays in the pool until the
reading that the store's next block causes
([mempool-mirror.md](mempool-mirror.md), "How far Bitcoin Cash Node can
differ").

**6. "First seen" is the node's, not the pool's.** Of two transactions in
conflict, the pool keeps the one that the node kept: the keeper offers
the winner naming the loser as replaced. Miners may confirm the other. The
pool then corrects itself when that block comes.

**7. Small ones.**
- The pool's part of a move of the tip that undoes a block is one long
  call, which holds Redis while it runs: such a move takes everything
  out in its own step. A move over new blocks only marks, and is short
  ([tip-first.md](tip-first.md)). The cache's part is written in pieces
  before it.
- Pool times are the clock of the keeper that offered. Skewed clocks of
  two keepers, one after the other, skew the order of the mempool list by
  as much.

## How it is tested

Random histories are **sampled**, particular cases are **tested**, one
row is **checked**: every case of its small worlds, and one is
**proved** ([README.md](README.md), "How sure we are").

| Where | What is held to what | How sure |
| --- | --- | --- |
| `Haskoin.Store.Fleet.Pool.OrderSpec` | The pool as a pure value: taking one transaction out and then another leaves the same pool as the other way round, and so does any order of a few. | sampled: 100 random pools for each property |
| `Haskoin.Store.Fleet.LeavingSpec`, and `scripts/check-pool.sh` | The pool after a move of the tip: every pool, block and order of taking out of four small worlds, with the decisions themselves. Writers wait, every read is exact, and any order ends as the move in one step ([tip-first.md](tip-first.md)). | checked: 7,168 pools and blocks, 22,866 states |
| `Haskoin.Store.Fleet.PoolSpec` | The rules as a pure model. The pool stays valid on top of the chain, whatever is offered, mined and unwound. | sampled: 3,000 histories |
| `Haskoin.Store.Fleet.RedisSpec` | The pool in a real Redis, step by step against the model, the tokens included. | sampled: 300 histories |
| The same | The rules for emptying the pool, and the events. | tested |
| `Haskoin.Store.Fleet.DecideSpec` | The decisions against the script that they replaced, in a real Redis. A move that marks, with the marked taken out afterwards in an order and in pieces that change from step to step, leaves Redis as the script that took everything out in one step did. Nothing is offered or withdrawn meanwhile. | sampled: 300 histories |
| The same | The same in the model of Redis. Offers, withdrawals, expiries and changes to the cache are tried between two takings out, and change nothing. | sampled: 3,000 histories at each run, 10,000 when it was written |
| The same | Every kind of read, of every address, transaction and output of a history, from a pool that has only been marked: it is the read of the same pool with everything out. It fails with the guard of one kind of read taken away. | sampled: 300 histories |
| `Haskoin.Store.Fleet.CacheSpec`: two stores on one chain, and a real Redis | Histories of payments, blocks, reorganisations and builds, with each cached entry held to the queries at the tip and the pool. | sampled: ten histories |
| The same | A reorganisation that keeps the cache. The pool filling again after Redis lost its data. An orphan that names the transaction it waits for and is taken after it, and a transaction that left the pool and is offered again. The queries of the token endpoints on Bitcoin Cash, with tokens moved twice in the pool and then confirmed. | tested |
| The same | A store that stops right after it moved the tip. Its cached xpub is then read without what the block confirmed: the read takes it out. It fails when the cache is made not to look for marks. | tested |
| The same | The same with a transaction that the block made invalid, by confirming another that spends the same coin and that the pool never had. The chain says nothing of that one; only the mark does. The xpub is read without what it paid. It fails when the cache is made not to look for marks, and when the move is made not to mark the rivals of a block. | tested |
| `IntegrationSpec`, the fleet test | Two stores against a real node and Redis answer alike, with a payment in the pool and after its block. | tested |

The two ends of a move that marks differ in one thing, which nobody reads.
A count that two transactions leaving together both change can end as a
zero where it would have ended as nothing, and every read takes the two for
the same. The model found that; three hundred histories against Redis had
not.

Not tested: Redis evicting keys, more than two stores, and a pool of real
size.

## Where the code is

| Part | Code |
| --- | --- |
| The rules, as pure functions | `src/Haskoin/Store/Fleet/Pool.hs`, `src/Haskoin/Store/Fleet.hs` |
| Offer, withdraw, move the tip | `src/Haskoin/Store/Fleet/Pool/Decide.hs` |
| Decisions carried out in one step | `src/Haskoin/Store/Fleet/Atomic.hs`, `Atomic/Redis.hs`, `lua/atomic.lua` |
| Reads that check the tip | `src/Haskoin/Store/Fleet/lua/read.lua` |
| Calling them | `src/Haskoin/Store/Fleet/Redis.hs` |
| The script that the decisions replace, for the tests | `test/Haskoin/Store/Fleet/pool.lua`, `Oracle.hs` |
| Offering, moving, restarting | `src/Haskoin/Store/Fleet/Member.hs` |
| The records of the keeper, in its database | `src/Haskoin/Store/Fleet/Records.hs` |
| The lease of the keeper, and the double-spend proofs in Redis | `src/Haskoin/Store/Fleet/Lease.hs`, `src/Haskoin/Store/Fleet/Proofs.hs` |
| The mirror of a node's mempool | `src/Haskoin/Store/Mirror.hs`, `src/Haskoin/Store/Mirror/Run.hs` |
| Answering from view and pool | `src/Haskoin/Store/Database/Query/Pooled.hs` |
