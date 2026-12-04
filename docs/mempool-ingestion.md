# How transactions reach the shared mempool: what must be true

What the path from a node's mempool to the pool in Redis has to
guarantee, what it may assume, and how each guarantee is known to hold.
[fleet-mempool.md](fleet-mempool.md) has the pool itself.

## In short

A node tells a peer about a new transaction once, and never again. So a
store that misses one announcement lacks that transaction until a block
confirms it. The store therefore asks a node for its whole mempool when
it connects. After that the node tells it of every transaction that it
takes, so the store asks again only when it may have missed something:
when it let a transaction go, or when a block was taken back. Every
decision on the way is made by one pure function (`step` in
`Haskoin.Store.Ingest`), so that it can be checked and tested. The
promise: once the node's mempool stops changing, the pool comes to hold
all of it, whatever state the store was in. The cost: what the store
let go comes back up to ten minutes late from a peer of the network.

## Words used here

The shared words (store, node, peer, fleet, the pool, the tip) and the
five words for how sure we are (by construction, proved, checked,
sampled, tested) are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **name**, **announce** | A node names a transaction when it sends its id (`inv`). It announces one when it names it unasked, as it takes it. |
| **source** | A node that gives its whole mempool when asked, again and again: a peer that answers `mempool`, or the node's RPC (`--node-rpc`). |
| **reading** | Asking a source for its whole mempool, once. The code calls it a sweep (`Sweep`, `sweep`). |
| **owed** | What a node may have and the store may lack is owed. A source that owes a reading is read again. |
| **the machine** | The pure function that makes every decision of the path, with what it remembers (`step` and `Ingest` in `Haskoin.Store.Ingest`). |
| **the runner** | The thread that tells the machine what happened and does what it says (`Haskoin.Store.Ingest.Run`). It decides nothing. |
| **the ledger** | The map from each transaction id to its place, with the only five functions that change it (`Haskoin.Store.Ingest.Ledger`). |
| **place** | Where an id is: **wanted** of the peers that named it, **asked** of one peer, or held. |
| **held** | The store has the transaction itself in memory, and the pool has not decided on it. |
| **offer** | To give a held transaction to the pool. Until the pool answers, the transaction is **offering**. |
| **verdict** | The pool's answer to an offer: settled, an orphan, or "ask again". |
| **settled** | The pool has decided on the transaction, or a block of the store's database confirms it. |
| **orphan** | A held transaction (the **child**) that spends from one that the pool lacks (its **parent**). |
| **seek** | To ask every peer for a parent that the pool lacks (`seek`). |
| **given up** | Let go by the machine before it is settled, with a reason. |
| **node of the operator** | A node that the person who runs the store also runs: the peers given with `--peer`, and the node whose RPC the store has. |
| **stranger** | Any other peer: one found by discovery, or a peer of `--peer` when the store was told that those are not its operator's (`--foreign-peers`). |
| **vouched for** | A transaction that a node of the operator named or sent, or that such a transaction spends from. |
| **forged** | A transaction that no node can have taken: a signature of a coin locked to one key does not verify, it spends more than it has, or its tokens come from nowhere. |
| **doubted** | Held until a node of the operator names it: the store cannot verify it, and only strangers named it. |
| **locked by a script** | Said of a coin that is spent by running a small program of Bitcoin, which only a full node does: a multisig wallet, a channel. Not the Lua scripts of Redis. A coin **locked to one key** needs no program: the store verifies its signature. |
| **dirty** | Something was given up that a node may still have, and no source was read since. |
| **room** | The most ids that the machine keeps a place for, and the most transactions that it holds. |
| **window** | The most requests that the store has out to one peer at once. |
| **world** | A tiny imaginary network that the model checker goes through in every order of events. |
| **planted bug** | Code broken on purpose, which a check has to catch. |

Which peers are sources: Bitcoin Core answers `mempool` to a peer that it
whitelists with that permission, or when it serves Bloom filters. Bitcoin
Cash Node serves them by default.

## Why

The contents of the pool have a model and invariants
([concurrency.md](concurrency.md), I1 to I6). The path into the pool had
neither.

It was five stages joined by IO code: an announcement, a request, a wait,
a transaction held, an offer. Each stage could lose a transaction in a
way of its own: a queue that was full, a request forgotten after 20
seconds, a store not in sync for a moment, a cap. Each loss was excused
by "a peer announces again". That is false: a node announces a
transaction to a peer once (A1 below). So any loss lasted until a block.

On 21 November 2026 the btc store of a server fell 17,000 transactions
behind its node, and three fixes in two hours each broke something else.
Each stage passed its own tests. Every bug was in how the stages fit
together, or in whether a transaction arrives at all. Nothing said what
had to hold from end to end, so nothing could be proved.

## What is assumed

These are the axioms: what the proofs take from the world. Each rule of
the nodes comes from the nodes' source, as the protocol notes of
haskoin-core translate it (`doc/protocol/bitcoin-core.md`,
`bitcoin-cash-node.md`). A1, A2, A3, A5, A7, A8, A11 and F1 have a test
against both nodes in Podman (`Haskoin.Store.NodeAxiomsSpec`), so that a
release of a node that changes one of them is noticed.

| | Assumption |
| --- | --- |
| A1 | A node announces a transaction to a peer **at most once**, and never one that it took before the peer connected. |
| A2 | A source, asked for its mempool, names **every** transaction in it at that moment, in messages of at most 50,000 names. A node that is no source closes the connection of a peer that asks. |
| A3 | Asked for a transaction that it announced, or that an answer to `mempool` named, a node sends it, or says `notfound` if it no longer has it. It reads at most 50,000 requests in a message. |
| A4 | A node sends in order, and stops sending to a peer that stops reading. It never asks again by itself. |
| A5 | Within one answer, a node names a transaction after the transactions that it spends from. Across answers and across peers there is no order. |
| A6 | A node drops transactions from its mempool without saying so: confirmed, replaced, evicted, expired. |
| A7 | A node that has a transaction has those that it spends from, unless a block has confirmed them. Asked for one of them that it never named to the peer, Bitcoin Core sends it, and Bitcoin Cash Node says `notfound`, though it has it. Neither drops the peer for asking. |
| A8 | A node names transactions to a peer no faster than it chooses to. Bitcoin Core 32 names about five hundred at once and then seventy every five seconds, fourteen a second, even to a peer that it whitelists. Bitcoin Cash Node 29 names 800 at once to a peer that it whitelists. Asked for its mempool, a node names all of it at once (A2). |
| A9 | A node of the operator ran every script of what it names or sends: the store takes its word. A stranger may name and send anything, a forged transaction too. |
| A10 | A peer that is asked for its mempool names it within the time that it is given: twenty seconds by default, `--mempool-wait`. Nothing in the protocol says that it has named all of it: it names it in as many messages as it takes, and in none when it has nothing. |
| A11 | A node announces to a peer that asked for transactions **every** transaction that it takes from when the peer connected on, but those below the fee filter of the peer. It announces none that a block taken back puts in its mempool again. |
| F1 | The RPC of a node is a source as a peer is one. `getrawmempool` gives the id of **every** transaction in the mempool, each after those that it spends from, all at once: the reading is whole when the call returns. `getrawtransaction` gives a transaction, or the error -5 for one that the node does not have. Any other answer, or none, says nothing of what the node has. |
| F2 | A node publishes over ZeroMQ the id of each transaction that it takes, as it takes it, and again when a block that has it becomes the tip; and the hash of that block. Each topic has a counter that goes up by one with each message. The socket only publishes: a subscriber that is late or slow misses messages, and can tell from the counter that it did, not which. |
| R1 | A Redis script runs alone, start to end. |
| R2 | Redis may lose all its data, and the store finds out (the epoch). It may be away for any time. |
| U1 | The runner gives every connection a name of its own, never used again. In haskoin-node a connection is a peer of its own. |
| U2 | The runner gives the machine its inputs one at a time, and those of one peer in the order in which they came. |

**An example of A1.** A node takes a transaction at noon. A store
connects to it a second later. The node never announces that transaction
to the store. Only a reading finds it.

**Where A11 comes from.** Bitcoin Core 32.1 queues each transaction
that it takes for every peer that relays transactions, from the first
pass after the handshake on, and sends the queue at each trickle, less
what is under the peer's fee filter and what the peer knows
(`doc/protocol/bitcoin-core.md` of haskoin-core, "The trickle").
Bitcoin Cash Node 29.2.0 does the same at its trickle
(`bitcoin-cash-node.md`, "Announcing transactions"). Both announce
only from the code that takes a transaction from a peer or from the
RPC. A block taken back puts its transactions back in the mempool in
the code of validation, which announces nothing. What is below the fee
filter is meant: the store sets that filter itself. A test shows the
first part against both nodes: every one of 800 transactions is named
to a peer, at the pace of the node (`namesAtItsPace` of
`Haskoin.Store.NodeAxiomsSpec`). The second, a block taken back, is not
tested.

**When a peer has connected**, for A1, is when the node has read its
`verack`, not when the peer has the node's: the nodes announce nothing to
a peer before. On a busy machine the two are apart, and a transaction
taken in between is announced to nobody. A test peer waits for the
answer to a `ping` after its `verack` (`withProbe` of
`Haskoin.Store.NodeAxiomsSpec`). A store reads the RPC of a node again
when a peer that is no source connects; a reading that comes before the
node has read the `verack` misses what the node takes in that gap, and
the next reading of the RPC by the clock, a minute at most later, has
it.

**What A5 is needed for.** The machine fetches and offers a chain in any
order of arrival. So with room to spare, the order of the names does not
matter. At the bound it does: the ids that are named first get the room.
Take a store with room for one id, and a node that holds a parent and
its child. A source that named the child first would give the room to
the child, which cannot be offered without its parent. A store with less
room than its node's mempool has transactions would go round for ever.
The model checker has a world that shows this, and that world must fail.

## What must be true

1. **T1, nothing is lost in silence.** Every transaction id that the
   store learns of is in exactly one place until it leaves. It leaves in
   one of two ways only: **settled**, or **given up for a counted
   reason**. The reasons are a closed list (`Reason`):
   - the node says that it no longer has it;
   - a request got no answer;
   - there was no room;
   - the peers that named it are gone;
   - what it spends from did not come;
   - the pool could not say whether it had it.

   A transaction given up while a node may still have it makes the store
   **dirty**. An id that a peer names, and that the store has no place
   for, is asked of the pool at once. So it is never only in the store's
   hands.
2. **T2, everything is bounded.** Three things each have a bound: the
   ids that the store holds, the requests that it has out to each peer,
   and the transactions that it holds in memory. So has every index that
   the store keeps of them, whether the clock ticks or not. At a bound
   the store gives up with the reason "no room" and is dirty. It never
   blocks the reading of its peers.
3. **T3, the pool converges.** Take a store with a source, in sync, with
   Redis answering. If its node's mempool and chain stop changing, then
   after a bounded number of steps the pool holds every transaction of
   the node's mempool that is valid at the tip, and it keeps them. This
   holds **from any state that the store can reach**: after a loss of
   Redis, a peer dropped, a full queue, a restart. A dirty store reads
   its source again. It holds with any room, down to one id and one
   transaction held: a store with less room than its node's mempool has
   transactions takes it in rounds.
4. **T4, the store keeps its node.** It asks a peer only for what that
   peer named, or for a parent: what a transaction that the store holds
   spends from and the pool lacks (A7). It never asks for more at once
   than the peer's window, which follows what the peer delivers. It
   sends nothing that the model of the node (`Haskoin.Node.judgeMessage`)
   says gets it dropped.
5. **T5, what the store says is true.** The count of pending
   transactions in `/health` is the number of requests out.
6. **T6, a transaction does not wait for what can be asked for.** When
   the pool says that it lacks a parent of a held transaction, the store
   asks its peers for it at once, if it has a peer and room. It does not
   wait for the parent to come by itself.
7. **T7, the pool takes what the node has.** Whether a transaction that
   a node names is settled is whether the pool has it, and nothing else:
   not whether the fleet saw it before. A store never turns away a
   transaction that its own node holds for something that it remembers.

8. **T8, a stranger is not taken at its word.** What a node of the
   operator named or sent is taken as that node took it. What only
   strangers named is looked at first, once the outputs that it spends
   are there. If it is forged it is given up, with all that spends from
   it. If the store cannot verify it, because it spends a coin locked by
   a script, it is not taken: it is held until a node of the operator
   names it, or for twenty minutes. If the store verifies every
   signature of it, it is taken.

9. **T9, a store does not say that its mempool is in sync before it
   is.** A store says in `/health` whether its mempool is synced, in a
   boolean, `mempool.synced`. Here the store "says `synced`" when it is
   true, and "says `syncing`" when it is false. There is no third value:
   it never says that it cannot tell. What `synced` means depends on
   whether the store has a source:

   | The store has | `synced` means |
   | --- | --- |
   | at least one source | It read every source and the pool decided on all that they named, with the rules below |
   | no source | It has a peer, the blocks of its nodes, and the fleet tip is at its best block |

   With a source, it says `syncing` from its start, again when the last
   source came after none, when the pool lost what it had, and when the
   chain moved by more than two blocks at once. It goes on saying it
   until the store has the blocks of its nodes, the fleet tip is at the
   store's best block, every source was asked for its mempool and
   answered, the store has not since missed anything that a source may
   have, and the pool has decided on all that the nodes of the operator
   named. The RPC of a node answered when it says so (F1); a peer when
   it had the time to (A10).

   `synced` is complete only as far as the sources allow. With no
   source, the pool holds what peers announced since they connected. A
   transaction that a node took before is not in it (A1). With the RPC
   of a node, it is that node's view, and no node can know that it has
   the whole mempool of the network either.

   Beside it, `/health` says in two more booleans whether a source is
   connected now (`sourced`), and whether the mempool has been synced at
   least once since the store started (`primed`). Each is named by one
   word that says what true means. `primed` is the word for a pump that
   was filled once and may need filling again: a store that lost its
   source, or whose Redis lost its data, is primed and not synced. This
   is something that the
   store says, and nothing that it does depends on it: its health least
   of all.

## What is not promised

- **The RPC as the only source, and no peer connected to that node.** A
  transaction that the node takes is in the pool at the next reading of
  the RPC, every minute, and not before. The RPC announces nothing,
  and no peer is there to be told. With a peer connected, T3 holds: the
  peer is told of what the node takes, and what the node took before the
  peer connected is read from the RPC when the peer connects.
- **No source.** T3 does not hold, and cannot: by A1 a transaction that
  the store missed is not announced again. A store whose peers are all
  strangers on Bitcoin, and that was not given the RPC of a node, has no
  source. T1 and T2 still hold. What the pool had before Redis lost it
  is not this path's to bring back: the keeper judges again the copy of
  its mempool in its database ([mempool.md](mempool.md), "When Redis
  loses its data"), tested with such a store in
  `Haskoin.Store.PoolKeptSpec`. The store says that it has no source in
  its log, for each peer that is none, and in `/health` (`mempool`). A
  test shows it: such a store lacks what its node took before it
  connected, and has it once it is given the RPC.
- **The pool may hold what the node dropped** (A6). A transaction
  evicted or expired at the node stays in the pool until a block
  conflicts with it, or the pool's own limit of age takes it out. Each
  store of a fleet has a node of its own, so the pool is the union of
  what they hold. No single node can say that a transaction is gone.
- **Nodes that disagree.** Two stores of a fleet whose nodes hold
  transactions in conflict cannot both have theirs in the pool. It holds
  one, the one offered last, and each store offers its own again at its
  next reading. The fleet used to remember what its pool had let go, and
  did not fetch it again (`fleet:seen`). That kept a store from taking
  back what its own node held, which is worse, so the set is no longer
  kept (T7). A fleet with one node for each network, as most are, has no
  such conflict.
- **A transaction with no children that the store lost** without knowing
  it is back at the next reading of the source for another reason, or
  when a block confirms it. Nothing spends from it, so nothing asks for
  it (T6). A peer of the network is read by no clock (A11), and the RPC
  of a node every minute. The store knows of every loss of its own
  making (T1). One that it does not know of is what the pool takes out
  by its own limit of age while the node still holds it.
- **What the store let go comes back late from a peer of the network.**
  A loss that the store knows of makes it read each source again, the
  RPC of a node ten seconds after its last reading and a peer of the
  network ten minutes after (`recoverGap`). So a transaction given up
  for want of room, or because the peers that named it went, is in the
  pool up to ten minutes late. That is the price of not reading a
  whole mempool of every peer every minute: eight peers of a network
  where nothing happened were asked 472 times in an hour. Before it
  gives an id up, the store asks the other peers that named it, and it
  asks every peer for what a held transaction spends from (`seek`):
  those need no reading. When the pool cannot say whether it has an
  id, the peer that named it is asked for it all the same, and the
  offer asks the pool again. If the id has a place already, for another
  peer that named it, it is wanted of this one too.
- **A transaction that a block taken back put in its node's mempool**
  is in the pool after the next reading, which the store makes as
  soon as it has the blocks (A11).
- **What only strangers have and the store cannot verify.** A store
  runs no scripts. A spend of a coin locked by a script, such as a
  multisig wallet or a channel, is a normal transaction, and the store
  cannot tell a good one from a forged one. From a stranger it is not
  taken, nor is anything that spends from it. A store whose only peers
  are strangers shows such a transaction when a block confirms it, and
  not before. A store with a node of its operator misses nothing: that
  node names it too.
- **A stranger that answers first with a bad copy.** With SegWit, the id
  of a transaction does not cover its signatures. A stranger can send a
  real transaction with a signature that does not verify, and the store
  gives it up as forged. It is back when a peer names it again, at the
  next reading at the latest. A node of the operator that names it
  vouches for it, and then nothing is looked at.
- **A peer that takes longer than it is given to name its mempool**,
  twenty seconds by default (`--mempool-wait`). The store then says that
  its mempool is full before that node has answered (A10). What the node names afterwards is taken in as always:
  only what the store said was early.
- **Time.** T3 bounds steps, not seconds. A node or a Redis that answers
  slowly makes the store slow, never wrong. A store is as far behind a
  peer of the network as the node is slow to name what it takes (A8):
  Bitcoin Core names fourteen a second after a first batch, so a burst
  of 2,500 transactions reaches the store in two minutes and a half,
  where a reading every thirty seconds had them in half a minute. The
  node of the operator through its RPC and its ZeroMQ socket names what
  it takes at once, and is the way to a store that is not behind. The
  RPC alone is read every thirty seconds while transactions come.

## The design that makes this provable

**One map from transaction id to its place.** A place is wanted, asked
of a peer, or held, with what it waits for. An id has one value in a
map, so "in exactly one place" needs no proof. An id leaves the map
through one function, which says why. Every index beside the map is
exact: it is what the map says and nothing else, with no entry left to
clean later.

**A place only for what the pool has not decided on.** What a peer names
is asked of the pool first. It gets a place when the pool says that it
is not settled. What is settled never takes room.

**The last room for a transaction held is for one that can be offered.**
A transaction that has to wait for another never takes it.

**The sources are read again when something may be missing.** This is
what makes every loss temporary, and T3 true from any state. A node
announces to a peer every transaction that it takes after the peer
connected (A11). So a reading of a peer names something that it did not
announce only in three cases, and a source is read in those:

1. when it connects, once: what its node took before (A1);
2. when the chain moved far or a block was taken back (`Moved`,
   `Reverted`), once, as soon as the store has the blocks: the node put
   back in its mempool what the blocks had, and announced none of it;
3. when the store is dirty: it gave up something that a node may have.
   The RPC of a node is read ten seconds after its last reading at the
   soonest (`sweepGap`), and a peer of the network ten minutes after
   (`recoverGap`). When the pool lost what it had, every source is read
   after the ten seconds: only readings fill it again.

The RPC of a node is read by the clock too. It announces nothing, and
its node names nothing by itself without ZeroMQ. It is read thirty
seconds after a reading if a peer named a transaction that the pool
lacked since, and after twice the last wait if none did, up to a minute.
It is not asked again while a reading has no answer.

A peer of the network was read by the same clock, every thirty seconds
to a minute. On a server, a store of Bitcoin Cash testnet4 with eight
peers found by discovery asked them 472 times in an hour, on a network
where almost nothing happened. Each reading named a whole mempool, all
of which the node had announced already. Before that clock, the period
was ten minutes whatever happened, which left a store thousands of
transactions behind whenever its node took more than fourteen a second
(A8). That is now the case of a peer of the network again, by choice:
the node names what it takes at its own pace, and the store hears it at
that pace. The node through its RPC and ZeroMQ is the way not to wait.

A peer that does not answer `mempool` costs little. A node that would
refuse closes the connection (A2), and its model says so before the
store asks (`judgeMessage`): such a peer is no source and is never
asked. Bitcoin Core ignores the request of a peer that it does not ban
for anything (`noban`) and did not grant `mempool`: the store cannot
tell that silence from an empty mempool, and asks such a peer once on
its connection, and again only in the three cases above.

**A source that is no peer is a peer to the machine.** The RPC of the
node (`Haskoin.Store.NodeRpc`) comes as a peer that is a source. It is
asked for its mempool and for transactions by the same outputs, within
the same window, and it answers with the same inputs. A call that fails
is a peer that went, and a call tried again is a new peer (U1). What the
store asks a node at once over RPC follows what the node delivers, with
no number written down for it. One thing is particular to the RPC: it
announces nothing. What its node takes is announced to a peer, on
another connection, which begins at another time. The model has this
since a test lost transactions to it.

**A peer that connects owes what its node took before.** A node names to
a peer nothing that it took before the peer connected (A1). So a peer
that is a source is asked for its mempool when it connects. When a peer
that is no source connects, the RPC of a node owes a reading: it may be
the RPC of that node, read a moment before. A source that is a peer of
the network owes nothing for it: its node announced all that it took
since that source connected (A11). With discovery, peers come and go all
day, and each one made every source be read again.

**No room is a reason, not a wait.** An announcement is an id of 32
bytes, cheap to drop when the source is read again. Blocking a peer's
reader instead would stop its blocks too.

**Nothing is taken in before the store has its blocks.** A store that
starts with no chain, or far behind, hears of new transactions all the
while that it takes its blocks. It cannot place one: the pool decides
on a transaction from the outputs that it spends, and those are in
blocks that the store has not yet. And most of what is named is in a
block by the time that the store has them.

So until the store first has the blocks of its nodes, the machine keeps
nothing that a peer names or sends, and asks for nothing. When it has
them, it reads its sources, which name all that their nodes have then.
Nothing is lost: no source had been read yet.

"Has the blocks" means two things together, the first time: the store
awaits headers from none of its peers, and its database is at the last
header. The headers come two thousand at a time, and the database
catches up with the last one that the store has again and again while
they come. It does not mean that the last block is recent: a network
where no block was found for hours has a tip all the same.

A store that had its blocks and is one block behind for a moment is
another matter. It keeps what is named, and asks for nothing until it
has the block, as before.

Before this rule, a store that took 160,000 blocks in half an hour
fetched what its node named meanwhile, held thousands of transactions,
and gave them up for seven minutes after it had its blocks.

**A window for each peer.** It grows while the peer answers and shrinks
when it does not, in place of a fixed number.

**A node that publishes is a peer.** The RPC of a node names nothing by
itself, and a node names to a peer at its own pace (A8). With the RPC
and the address of the node's ZeroMQ socket (`--node-rpc`,
`--node-zmq`) the store has the node as one more peer, which announces
what the node publishes as the node takes it (F2) and answers from the
RPC ([node-peer.md](node-peer.md)). Nothing of the machine changes: to
it this is a peer that is a source and a node of the operator, as a
peer that the node whitelists already is.

With the RPC alone the node is that peer too. Nothing publishes then,
so the peer asks the node for its mempool every five seconds, while no
other node of the operator is a peer of the store, and names what is
new. To the machine this is a peer that names transactions at a pace
of its own, which every peer does (A8): no rule of the machine speaks
of it, and none changed.

What may not have been heard, when the subscription is made or a
counter skips, is named again with the whole mempool of the node. So
ZeroMQ makes the store faster and never the only way that it hears.

The ids come in runs, a thousand at most, since a block that becomes
the tip publishes every transaction that it has at once. The pool has
nearly all of those, and says so in one question.

**A stranger is not taken at its word.** The store verifies no
transaction that a peer sends. It takes what its node took, since the
node ran every script. That is right of a node of the operator, and it
was done of every peer. A peer found by discovery is anybody: it could
send a spend of somebody's coins with a signature that does not verify,
and the store showed it, as a payment to a wallet that was never made
or as coins spent that were not.

So the machine knows which peers are nodes of the operator (`Own`), and
which transactions those vouch for.

A transaction with a witness that comes on a network without SegWit is
dropped by the runner before the machine hears of it: its id is not the
one that a node of that network gives its bytes
([validation.md](validation.md)).

**Witness ids.** A peer that negotiated `wtxidrelay` (BIP 339), as
Bitcoin Core does with the node of the store, names transactions by
their witness ids, which differ from their ids for a transaction with a
witness. The machine is not changed: it keeps one id for each
transaction. The runner (`Witnessed` in `Haskoin.Store.Ingest.Run`)
gives it the id of a transaction whose witness id it has seen, and a
witness id it has not seen as it is; it asks for that one by witness id
(`MSG_WTX`) of a peer that names by witness id, and gives the transaction
that comes for it under that witness id. Every other id, and every id
asked of a peer that does not name by witness id, is asked for by id,
with the witness on a network with SegWit, as Bitcoin Core asks for the
parents of an orphan. A transaction without a witness has one id for
both: the node through its RPC names it too, and asked by witness id,
which BIP 339 does not allow to a peer that did not negotiate it, it
answered nothing, and the store waited twenty seconds for it.
So a transaction can be known to the machine under both of its names for
a while, once from each kind of peer; the pool takes it once, and the
second offer is settled. Bitcoin Cash Node has no witness, and names by
id. Tested against Bitcoin Core: a transaction with a witness that the
node names by witness id reaches the pool (`Haskoin.Store.KeeperNodeSpec`).
Not in the model of the machine.

**A store validates every transaction before it offers it**, whoever
named it ([validation.md](validation.md)): the relay rules of the node
and the script of every input (`memberOfferJudged`). The machine is not
changed by this. It is told `Forged` for a transaction that validation
refuses, and never `Unverified`, since the store now runs the scripts
that it could not. The runner logs the reject string of the node, and on
Bitcoin Cash disconnects a stranger whose transaction breaks a rule of
the chain. So the table below is what a member without validation does,
which is now only a member of the tests of the pool alone: with
validation the first row has every transaction that passes, the second
every one that does not, and the third is empty.

A refusal that only says "too early" is no verdict while the fleet tip
is below the best header: a lock time, a relative lock time or a young
coinbase that the next block of a later tip takes (`prematureRefusal`).
The machine is told `Again`, and the transaction is offered again
until the fleet tip is the best header, where the refusal stands
(`deferPremature`). A wallet sets the lock time of a payment to the
height of its node's tip. Its node announces the payment while the
store is still connecting that block, and a store that gave it up as
forged lacked it until the next reading, ten minutes later for a peer
of the network. Tested: `deferPremature` in
`Haskoin.Store.ValidationSpec`, and the end-to-end test on Bitcoin
Cash, which lost two payments to it.

One exception, in the runner and not in the machine: a body that the RPC
of the node of the operator gave (the node that is a peer, or a feed) is
offered as trusted (`memberOfferFromNode`), and the keeper takes it with
no script ([validation.md](validation.md#what-the-node-of-the-operator-sends)).
The runner tells it from the others by its witness id, which it keeps
with who sent the body last (`Sender`).

Without validation, the runner looks at any other
transaction before it offers it (`judgeRelayed` of haskoin-core, in
`memberOfferTimed`), when the outputs that it spends are there:

| What the store finds | What becomes of it |
| --- | --- |
| Every signature verifies | Offered, as any transaction |
| It is forged | Given up, with all that waits for it (`Forged`) |
| It spends a coin locked by a script | Held until a node of the operator names it, twenty minutes at most (`Unverified`, `Doubted`) |

Only what no node can take is called forged, whatever the policy of a
node: a rule of relay, such as the smallest output, is the node's own,
and a transaction that some node relays is not refused for it.

Three things follow from "a node that took a transaction took what it
spends from":

- What a vouched transaction waits for is vouched for too, to the end
  of the chain.
- An id that gets a place while a vouched transaction waits for it is
  vouched for.
- What waits for a forged or a doubted transaction is given up with it,
  for the same reason. Given up later for having waited too long, it
  would have the sources read again, and they would name the same
  transactions again, for ever.

A doubted transaction makes the RPC of a node of the operator owe a
reading, and so does a stranger that names it again. A node whose RPC
is all that the store has of it names nothing by itself, and the
transaction would wait for the clock. A node of the operator that is a
peer of the network is not read for it: it named the transaction
already if it has it (A1, A11), and that vouched for it.

A transaction that is given up as forged, or for want of a voucher,
does not make the store dirty: no reading of a stranger would bring
anything else.

**The store knows when it has caught up.** After a start, or after
Redis lost its data, a store has blocks at once and its mempool a
minute later, on Bitcoin. It is healthy all that time: it answers
rightly from what it has. But somebody who gives it traffic, or looks
at it, wants to know that it shows fewer transactions than its node. So
the machine notes when it caught up (`standing`), and `/health` says
it in a boolean (`mempool.synced`).

The pool is measured against the sources: the nodes of the operator
that give their mempools, the strangers that answer `mempool`, and the
RPC of a node. A store whose peers are all strangers has nothing else to
measure it against. A stranger may name what no honest node took, and
keep quiet about what every node has. So what a stranger names is
looked at before it is taken (T8), and only what a node of the operator
vouched for must be settled before the store says `synced`.

With no source at all, the store says `synced` as long as it has a peer,
has the blocks of its nodes, and the fleet tip is at its best block.
That is all a store without a source can do: what a peer announces from
now on comes, and what it took before does not (A1). The same holds of a
store whose only link is the RPC of its node, while that RPC is away. A
pool that lost what it had stays `synced` then: no source can give it
back, and `dirty` says that the store may have missed something.

It used to say `unknown` in that case, and `syncing` while the node
that its options named was away (`operated`). A store that runs as a
full node, with no `--node-rpc` and no `--peer`, said `unknown` for as
long as it ran. A client could not tell a store that
was as full as its peers allow from one that was not.

With a source, it has caught up, and says `synced`, when all of this is
true at once:

1. the store has the blocks of its nodes;
2. each source answered for its mempool, counted from the first reading
   since the store last may have missed something of it: its RPC said
   that it named all of it, or a peer was asked at least as long ago as
   it is given, twenty seconds by default;
3. nothing was given up that a node may still have;
4. no question to the pool is on its way, and nothing that a node of
   the operator vouched for has a place;
5. the fleet tip is the store's best block (`AtTip`).

A store that loses its last source has not caught up when one is back:
what that source took meanwhile is not known. Until then it follows the
rule of no source.

The wait is because nothing in the protocol says when a peer has
finished naming its mempool (A10). So a store whose nodes are peers
says `syncing` for twenty seconds at least, or what `--mempool-wait`
says.

A store that gives something up before it first caught up says
`syncing` until it read each source again: ten minutes after the last
reading for a peer of the network (`recoverGap`). Never for ever: the
reading comes, and a store that keeps giving up while it fills says
`syncing` for as long, which is true. Once it caught up, a loss does
not make it say `syncing` again, as before: only the pool emptied, a
long move, and a source that comes after none do.

The RPC of a node has an end to its answer: `getrawmempool` returns all
of it (F1). The store reaches the RPC as a peer
(`Haskoin.Store.NodePeer`), a thread that answers one message after the
other, by construction. So the store sends it a ping after `mempool`, and
the pong comes after the whole answer: the machine is told that this
source has answered (`SourceUp`, `Answered`). Bitcoin Core answers a ping
before a `mempool` that came first, so this is done for the RPC only. A
store with the RPC of its node says `synced` as soon as the pool has
what the node named: about a second after a start on a regtest, where it
was twenty. An answer counts only for a reading asked since the store
last may have missed something of the node: the readings are answered in
the order asked, and those asked before a miss are counted out
(`stale`).

A long move of the chain also makes the store say `syncing`, at once
(`Moved`): when the store has to take back and take in more than two
blocks to reach the best header of its node. The blocks that it does
not have yet confirm transactions that the pool still has, or put back
in the mempool of the node those of the blocks that it left, which a
node does not announce. Before, a store said `synced` all through such a
move, and its health said that it was behind only once it was more than
`--max-lagging-blocks` behind and its next check ran: a client that
asked in between took it for ready. The sources are read again as soon
as the store has the blocks, without the gap after the last reading.

The fifth is for a long move. The pool is the mempool at the fleet tip,
and the member of the store moves the tip a moment after the store has
the blocks. Past 50 blocks (`farthest` in `Haskoin.Store.Fleet.Member`)
it does not go through them: it starts the pool again at the new tip.
Before, the store had its blocks, read its node and said `synced`; a
second later the member emptied the pool, and the store said `syncing`
for ten seconds more. A client that waited for `synced` acted in that
second, and then saw fewer transactions than its node had. Now the
store does not catch up before the tip is there. The runner tells the
machine that the pool was emptied before it tells it that the tip is
there (`Haskoin.Store.Ingest.Run.FleetPool`), and the member counts the
emptying before it notes the new tip, so the store never sees the tip
at its block without the emptying that took it there. A tip a block
behind, once the store caught up, changes nothing: a move of a block or
two empties nothing, and a longer one is a long move, above. In a fleet
of several stores, the tip is the newest block that every live store
has: a store that comes back says `syncing` until the slowest live store
has its blocks too.

How it is known. That the machine does not catch up before the tip is
there is checked, in every order of events of a world where the chain
moves farther than the tip goes, whether the pool starts again or not.
With no source, the word is checked in every state of every world
where no source is connected: `synced` exactly while a peer, the blocks
and the tip are there, in a world whose peers are no sources and go,
and in the worlds whose only source goes.
That the runner tells the emptying first is by construction: it reads
both in one pass, the emptying first. That the member counts the
emptying before it notes the tip is tested against a Valkey (`farTest`
in `Haskoin.Store.Fleet.CacheSpec`). That `primed` stays true when
the source goes is tested, by an example of `Haskoin.Store.IngestSpec`:
the runner keeps it, and the machine does not, so that the model
checker does not go through each state twice.

Five earlier versions of this rule were wrong, and each is a reason
for a line above:

| What the rule said | What was wrong | How it was found |
| --- | --- | --- |
| A source has answered when it names something | A node that announces a transaction while it is asked was taken to have answered | The model, at once |
| Nothing at all has a place, with every source counted | A transaction that only strangers named and that the store cannot verify keeps its place for twenty minutes. A store among strangers said that it was filling for ever | A store with only strangers, in service. No world of the model had a stranger's transaction held while the store settled |
| Twenty seconds since the last reading | A node that is read again for a stranger's transaction to be vouched for started the count again | An example of the spec, before it shipped |
| Caught up once the store has the blocks, whatever the fleet tip | After a move of more than 50 blocks the store said `synced` for a second, and then emptied its pool | The regtests of haskoin-wallet, in 2.1.0 |
| `unknown` without a node of the operator that gives its mempool | A store with only strangers, or with no source, said `unknown` for as long as it ran, and a client could not tell whether its mempool was as full as its peers allow | Stores that run as full nodes, in 3.0.0 |

It was a boolean, `filling`, for a few hours. With only strangers
neither value is true, which is why it is a word now.

**A transaction held for a parent is found by that parent.** It is tried
when the parent settles, in place of every held transaction at every
turn.

**A held transaction is not offered while its parents are on their
way.** A held transaction also has a time at which it is offered whether
its parents came or not: two seconds after it was held, then four,
eight, and so on. That time is for a parent that was given up, since
nothing else would wake the child. While every parent that it waits for
still has a place, the offer cannot succeed: the pool lacks the parent
and says so. So at its time such a transaction is put off, and not
offered.

It used to be offered all the same. That cost nothing while a few
transactions came at a time. When a whole mempool comes at once, after
Redis lost its data or when a store starts on a new pool, most
transactions wait for another one, and the path offers one transaction
at a time. The machine, given 65,000 transactions in chains of 24 at
once, made 103,862 offers that the pool could only refuse, beside the
65,000 that it took.

**What the runner does after every event costs the same whatever the
mempool.** The runner says the state of the machine after each event:
how many ids it knows, how many requests are out, how many
transactions it holds. It counted the ids by making a set of them all.
That is nothing for a hundred ids, and 0.8 milliseconds for 65,000, on
a desktop, after each transaction that comes: time that grows with the
square of a mempool. It is the size of a map now.

This, and not the offers above, was why a store of Bitcoin took four
minutes to have a whole mempool again. With requests out to its node
all the time, it took in 380 transactions a second with a core busy,
and its Redis was idle. It takes in 2,300 a second since. The futile
offers were found first, by reasoning from the shape of the curve, and
taking them out changed nothing that could be measured on the server:
233 and 259 seconds. What found the cause was the store saying where
its time went.

**A busy path says where its time goes.** Every ten seconds in which
the runner was busy for five or more, it says in its log how many
events, offers and questions to the pool it went through, and the
milliseconds spent in the machine, in offers, in questions, in sending
requests, in saying its state and in waiting. An offer is split into
what it reads before the pool decides: whether a block has the
transaction, the outputs that it spends from the database, those from
the pool, which are unspent, and the decision. From outside the store
all of these look the same: a store that is busy.

**A parent that the pool lacks is asked for** (`seek`), of every peer,
when the pool says so. The pool has just said that it lacks the parent,
so the parent gets a place without the pool being asked. The store used
to wait for the parent to come by itself, and to try the child again
after two seconds, four, eight, up to twenty minutes. But a node names a
transaction to a peer once (A1): a parent that the store had lost was
never named again, and everything that spent from it stayed out with it.

**A pure step function and a runner.** Every decision is in
`step :: Input -> Ingest -> (Ingest, [Output])`. The runner reads an
input, calls `step`, and carries out the outputs. It decides nothing.

## How each claim is established

There are five levels of evidence, from strongest to weakest: the five
words of [README.md](README.md). Each part
below says which claim has which today. "Tested" is never called proved,
and what is not done yet is said.

### By construction: the types leave no other possibility

- An id is in one place (T1): the places are the values of one map.
- The machine cannot change that map. It is inside an abstract type,
  `Ledger`, of a module of its own (`Haskoin.Store.Ingest.Ledger`),
  which gives the machine five functions and nothing else to change it
  with.

### By construction, and sampled

[coverage.md](coverage.md) lists every invariant of the store and what
holds it.

- **Nothing leaves in silence (T1).** The ledger is an abstract type:
  the machine can change it only through its five functions. Four keep
  every id in its place. The fifth, `leave`, takes one id away and puts
  the output that says so at the head of the outputs, in the same call.
  By construction, and sampled by a property of
  `Haskoin.Store.Ingest.LedgerSpec` over random calls of all five.
- **The two bounds on memory (T2).** A ledger never has more ids than
  its room, and never counts more transactions held than its room for
  those; the count of transactions held is the number of places that
  hold one. `put` is the one function that adds, and it refuses when
  there is no room. Sampled by a property of the same spec.
- **`step` handles every input and ends.** Every function of the
  machine covers every case, which GHC checks (`-Wall`, and the package
  has no warning). No function of the machine calls itself: its loops
  are folds over a snapshot of finite maps and lists. The first version
  had three loops that would have spun for ever with a wrong index.

**Resting on the level below, the checks:** that the other indexes say
what the map says; the windows (T4); and convergence (T3), which is a
property of the machine in a world and not of a function.

### Checked for every order of events, in small worlds

A model checker in the test suite (`Haskoin.Store.Ingest.Model`) runs
`step` itself in worlds of one to three transactions and one or two
peers, with nodes that follow A1 to A7 and A9, through every order of
events: 37 worlds, about 5,330,000 states.
[the-19-worlds.md](the-19-worlds.md) says in plain terms what a world
is and how it is gone through.

- **In every state:**
  - nothing leaves in silence, and what a peer names has a place or is
    asked of the pool (T1);
  - the invariant, with the bounds and the exact indexes (T2);
  - a peer is asked only for what it named or for what a transaction
    spends from, and a source only for its mempool (T4);
  - the count of requests out (T5);
  - a parent that the pool lacks has a place, to be asked for, when
    there is a peer and room (T6);
  - at its time, a held transaction is not offered while every parent
    that it waits for has a place, and waits no longer when one of them
    has none;
  - when the machine starts to say that the pool is in sync, no request
    for a mempool is on its way to a node of the operator, and the pool
    has decided on all that each such node named when it was last asked
    and has had since; it says that it cannot tell exactly when no node
    of the operator that gives its mempool is connected; and a pool
    that lost what it had, or whose chain moved far, is not in sync
    (T9). The worlds in which requests get no answer in time break A10
    on purpose, and are not held to the first;
  - until the store first has its blocks, nothing that a peer names or
    sends gets a place, and nothing is asked for it;
  - a peer of the network is asked for its mempool again on one
    connection only after something was given up that a node may have,
    messages were dropped, the pool lost what it had, or the chain moved
    far or took a block back (A11). The RPC of a node is not held to
    it;
  - a forged transaction is never offered as vouched for, and is given
    up; one that cannot be verified is held for a node of the operator
    and never ready meanwhile; and once such a node names or sends it,
    it is held for that no longer (T8). The invariant has the rest: no
    transaction is both vouched for and doubted, and a vouched
    transaction waits for none that has a place and is not vouched for.
- **From every state, with nothing more going wrong:** every run ends,
  and ends with the mempool of every connected source in the pool (T3).
- **Five planted bugs** in `step`, one for each kind of check, are each
  found. A check that has never failed is not known to work. The fifth
  is a machine that does not ask for what the pool lacks: it fails in
  every world that has a chain.
- **Parents.** The nodes of these worlds send what they have when asked,
  named or not (A7 as Bitcoin Core does it). That a Bitcoin Cash Node
  says `notfound` for what it did not name is not in them. The store
  then waits for the next reading, as it did before it asked for
  parents, and the worlds passed without that rule.
- **The RPC's word.** Two more worlds have the same with the node one
  of the operator, as the RPC that a store is given always is, so that
  T9 is checked of it: the RPC says when it has named its whole mempool
  (F1), and the store does not wait for it. Two worlds have long moves
  of the chain, one with a node that is a peer and one with the RPC.
- **The RPC.** Two worlds have one node with its RPC and a peer that is
  no source, one mempool between them, the RPC announcing nothing. In
  them, a machine that does not read its sources when a peer connects
  comes to rest without what the node took between the reading of the
  RPC and the connection of the peer, in seven steps. That is the sixth
  planted bug, and the one that was in the store.
- **The time of a held transaction.** Two more planted bugs, one each
  way. A machine that offers a held transaction at every time of its
  own, as the store did, fails in 2 worlds. One that never offers it at
  its time, and so leaves it waiting for a parent that was given up,
  fails in 13.
- **Strangers.** Seven worlds have a stranger, with or without a node
  of the operator beside it: a transaction that the store cannot
  verify, alone and with one that spends from it, and a stranger that
  has forged transactions. In them the store must end with all that a
  node of the operator has, and of a stranger only what it can verify.
  Five more planted bugs: a machine that lets any peer vouch offers a
  forged transaction as vouched for; one that does not wake a doubted
  transaction when a node of the operator names it leaves it held; one
  that keeps a forged transaction; one that gives up a doubted
  transaction without what waits for it goes round for ever; and one
  whose doubted transaction asks no reading comes to rest without what
  a node of the operator has. The first version of the rule had two of
  these faults, and the worlds found them.
- **Before the blocks.** Two planted bugs, each found: a machine that
  keeps what a peer names before the store has its blocks, and one that
  never notes that the store has them. A third is **not** found: a
  machine that keeps what a peer sends unasked before the blocks. No
  node of the worlds sends what it was not asked for, so the checker
  cannot see it. That half of the rule is tested, by an example of the
  spec.
- **In sync.** Four more planted bugs, each found: a machine that does
  not wait for a node to answer; one that stays in sync when the pool
  lost what it had; one that does not look at what is on its way; and
  one that does not start the count again when it may have missed
  something. A fifth, one that measured the pool against strangers, is
  the rule since 3.0.0: a stranger that gives its mempool is a source.
  The check that a source has answered asks that each source read a
  request for its mempool on its connection, and no longer that none is
  on its way: a source that answered may be read again, for a node of
  the operator to vouch for what a stranger named, and that reading does
  not start the count again. What the pool has of what a node of the
  operator named is checked as before.
- **With no source.** Two planted bugs, each found: a machine that says
  `synced` with no peer, and one that says it before the fleet tip is
  at its best block. These
  checks say that the store does not say `synced` too soon. Two more,
  each found: a machine that takes the RPC's answer to a reading asked
  before it may have missed something, in the world of the RPC with long
  moves of the chain; and one that does not read its sources again after
  a long move, in the world of a node of the operator with long moves.
  That it
  does come to say it is **not checked** by the model: it is tested, in
  examples of the spec, and against both nodes with transactions
  coming without a pause (`underTraffic`).
- **Readings.** Two worlds take blocks back: a block that confirmed a
  transaction is undone, the transaction is in the mempool of the node
  again, and no node announces it (A11). Three planted bugs, each
  found: a machine that does nothing when a block is taken back comes to
  rest without that transaction; one that reads every source when a
  peer that is no source connects, as the store did, asks a peer of the
  network again with nothing lost; and one that reads a node of the
  operator that is a peer of the network for a transaction that waits
  for it to vouch, does too. That a peer of the network is read for a
  loss ten minutes after its last reading and not sooner
  (`recoverGap`), and that the RPC of a node is not asked again while a
  reading has no answer, are tested by examples of the spec, not
  checked: the worlds count time in a few seconds.
- **A world that must fail.** It breaks an assumption: a source that
  names a child first, with room for one id (A5). The search finds the
  store going round for ever there. The program of
  `scripts/check-ingest.sh` ends with a failure if that world passes, or
  if any other fails.

### Sampled, which is weaker

2,000 runs of a larger world (two chains of three, three peers, every
disturbance) keep the same rules and converge.

They found what no world had then. Two sources named a transaction,
the pool answered the check of what one named and not that of the
other, and the first source's node dropped the transaction. The store
had forgotten the second source, which still had it, and gave the
transaction up as one that no node has: it came to rest without it,
once in some thousands of runs. No world had two sources and a pool
that fails. One now has (one transaction, two sources, a pool that
fails), and finds that machine in every order of events; the run is
kept as an example of the spec (`lostNamer`). After the fix, 20 seeds
of 40,000 runs each found nothing more. That is weak evidence: the same
search, 4 seeds of 40,000 runs, found nothing in the machine before the
fix either. A draw finds such an order of events seldom, and a world
that has the right ingredients finds it always.

### Tested at the size of a full mempool

The worlds above are small, and a cost that grows with a mempool does
not show in them. So one test gives the machine 65,000 transactions at
once, in chains of 24, from one source, with an empty pool
(`refill` in `Haskoin.Store.IngestSpec`). It stands in for the runner,
the node and the pool, and counts a millisecond for each offer. The
pool must take every transaction, and refuse no offer for lack of a
parent. It runs in three seconds, and fails for the machine that
offered a held transaction at every time of its own: 103,862 refused
offers, and 169 seconds where 65 are enough.

### Tested against the real programs

The real programs are Bitcoin Core and Bitcoin Cash Node, in Podman.

**The store end to end** (`Haskoin.Store.MempoolSpec`). In ten
situations, on each node. In the first nine a store must end with
exactly the mempool of its node:

1. it starts from nothing;
2. it starts at the tip with an empty pool and a large mempool;
3. it was away while transactions came, without a block;
4. the same, with a block;
5. its Valkey is stopped and started again under it (R2);
6. its Valkey is emptied under it, as by `FLUSHALL` (R2);
7. its node takes chains while it finds blocks;
8. its pool lost transactions that its node then takes children of (T6);
9. its pool let go of transactions that its node still has (T7).

In the tenth its node never stops taking transactions while blocks come,
and the store must answer from each new block within seconds of it.

The sixth has a limit of fifteen seconds, and only the store noticing
the loss can meet it: a peer of the network is read by no clock. The
fifth allows two minutes.

The eighth and the ninth fail without their rule. On Bitcoin Core there are four
more:

- The only peer of the store is a node of somebody else
  (`--foreign-peers`). The wallet of the node pays an output, with the
  signatures of its keys, and a transaction spends that output by a
  script. The store has the first within seconds, never has the second,
  and says in `/health` that it holds one transaction. Told that the
  peer is a node of its operator, the same store has both (T8).

- The store has the node as a peer twice, over the peer-to-peer
  protocol and through its RPC and its ZeroMQ socket. The node takes
  800 transactions in a few seconds, twice. The store has them all
  within five seconds of the last, with no reading of the mempool: a
  reading may fall in one burst and cannot fall in both. With the
  peer-to-peer protocol alone it is late, and the test fails (F2).
- The node replaces transactions by ones that pay more. The store has
  the replacements and nothing of what they replaced.
- The node takes 2,500 transactions in a few seconds. The store has them
  within four minutes, at the pace at which the node names them: two
  minutes and a half. It had them in 31 seconds when it read its peers
  every thirty seconds, which it no longer does (A11).

Three of these tests fail on the version that fell behind on the server,
so they can see that failure. One failed one run in three on the path
before this one: a race. The tests do not decide the order of events, so
they cannot find a race by themselves. That is what the model checker is
for.

**A store whose only source is the RPC** (the same spec), on a Bitcoin
Core that whitelists nobody:

- The store was away while transactions came, with and without a block.
  It has them when it is back. Without the RPC the same test fails, on
  what the node took before the store connected.
- The node closes its connections, takes transactions, and takes
  connections again. The store has them once it is connected, by reading
  the RPC again. This one fails without the rule that a peer that
  connects makes the RPC owe a reading. It then ends as the server's
  stores did: at rest, without what its node has, and not knowing it.

**The assumptions** (`Haskoin.Store.NodeAxiomsSpec`), with a peer of the
tests' own that keeps what a node sends:

- A1: a node names a transaction to a peer once, and never one that it
  took before the peer connected.
- A2, A3, A5: asked for its mempool by a peer that it allows, a node
  names all of it, each transaction after those it spends from. It sends
  one that is asked for, and says `notfound` for one that it never had.
- A2: asked by a peer with no permission, Bitcoin Core closes the
  connection. Bitcoin Cash Node, which serves Bloom filters, answers.
- A7: asked for a parent that it never named, of a transaction that it
  did name, Bitcoin Core sends it and Bitcoin Cash Node says `notfound`.
- F1: over its RPC, a node gives the id of every transaction of its
  mempool, each after those it spends from, the transactions asked for,
  and its word for one that it never had. A node that nobody listens
  for, or that does not know the account, is an exception and never an
  empty mempool.
- A8: given 800 transactions at once, Bitcoin Core has not named them
  all to a peer that it whitelists ten seconds on, and has within
  forty-five. Bitcoin Cash Node has at once.

**Not tested:** that a node stops sending to a peer that stops reading
(A4), and that it says nothing of what it drops (A6), which is an
absence. The limit of 50,000 names to a message is not reached by a
test.

## What the checks have found

Before any of this ran on a server, these were found in the machine as
first written: the first three by going through every order of events,
the others as each says. Each is a failure of the kind that the stores
had, and none showed in an example.

1. **Indexes that grew for ever.** The queues of a peer were cleaned
   when the clock ticked. With no tick they had no bound: the smallest
   world had no end. They are exact now (T2).
2. **A mempool larger than the room was never taken.** Each reading
   named the settled transactions first. They took the room, and the
   store went round for ever. An id now gets a place only once the pool
   says that it is not settled (T3).
3. **An answer of the pool, about what a peer named, that came after the
   peer had gone**, put the peer back among those to ask (T4).
4. **With two sources, reading one cleared what the other owed.** Found
   by reading the code, before the checker ran. Each source owes its own
   reading now.
5. **A call of the RPC that failed was an empty mempool**, in the loop
   that read the RPC before it was a source of this path. And a
   transaction that the node did not send was no different from one that
   it does not have. Found by reading the code. The two are now an
   exception and the node's word (F1).
6. **The program of the model checker ended as a success after a world
   had failed**, though it printed the failure. Found by breaking A5 on
   purpose.

Two more were found on a server, by comparing the mempool of the node
with that of the store, id by id, and neither by a check here:

7. **A transaction that the fleet remembered and the pool did not have
   was never fetched again.** A server lacked one that its node held for
   hours, through every reading: the pool had let it go once, and
   "settled" meant "in the pool, or seen before". The model took the
   pool's word for what is settled, and the store asked something else.
   It asks the pool alone now (T7).
8. **Transactions waited twenty minutes for a parent that nobody was
   fetching.** A test ended with 84 held behind four that the store had
   lost. The parent is asked for now (T6).
9. **What a node took between the reading of its RPC and the connection
   of the store as its peer was in neither.** That is how the four of
   finding 8 were lost, in one run of about forty. The model had the RPC
   as a peer that announces, so it could not show it. With a source that
   does not announce it does, in seven steps. A peer that connects now
   makes the sources owe a reading.

The same search showed where the first model of the world was wrong: it
used the name of a peer again for a later connection, which haskoin-node
never does (U1).

## What stays outside the proofs

- The axioms.
- The runner (`Haskoin.Store.Ingest.Run`). It decides nothing: it turns
  messages into inputs and carries out outputs. It drops events of peers
  past a bound, and tells the machine so.
- The calls of the RPC of a node as a feed (`ingestFeed`, `nodeFeed`,
  tested against both nodes). The store itself no longer starts one:
  with the RPC it has the node as a peer.
- The node as a peer through its RPC and its ZeroMQ socket
  (`Haskoin.Store.NodePeer`, `Haskoin.Store.NodeZmq`), tested against
  both nodes ([node-peer.md](node-peer.md) has the tests).
- The two functions of the member that ask the pool and offer to it
  (`memberSettled`, `memberOffer`). What an offer finds of a
  transaction that is not vouched for is tested against a real pool,
  with real signatures (`strangerTest` in
  `Haskoin.Store.Fleet.CacheSpec`): a forged one and one that spends by
  a script are not taken, one signed by the key of its coin is, and
  all three are taken when vouched for.
- What haskoin-core says of a signature (`judgeInputs`, tested there),
  and which peers are nodes of the operator: those of `--peer`, known
  by their address. A name that resolves to another address when a
  peer connects makes that node a stranger, so that what the store
  cannot verify of it comes late; nothing is taken that should not be.
- That a node of the operator is honest (A9). In a fleet, what the
  node of one store vouches for is in the pool of all.
- The pool itself. [concurrency.md](concurrency.md), "Decisions in one
  step", says how its changes are made one step and how that is checked.
- What the keeper brings back of its records after a loss of Redis
  ([mempool.md](mempool.md)): no world of the model loses Redis, and
  the machine sees the pool fill again as if the path had offered it.
  Tested against Bitcoin Core in `Haskoin.Store.PoolKeptSpec`.
- GHC's runtime.
