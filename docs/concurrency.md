# Concurrency in haskoin-store

For anyone who changes the store: what runs at the same time in a store and across a fleet, who may change
what, and why no order of events breaks it. Read the part about a protocol before you change it, and keep this
page in step with the code.

## In short

A store is a few dozen threads, a database (a folder of flat files and a layer of recent blocks in memory) that one of
them writes, and a Redis that every store of a fleet (the stores that share one Redis) shares. In Redis are the tip,
the block that every store answers from, and the pool, the transactions not yet in a block. One store at a time, the
keeper, writes the pool and moves the tip.

Such a program breaks in two ways. Two parts change the same thing at once (store A and store B both add 1 to a
count of 5, and it ends at 6). Or one part acts on what another has just changed (A reads that nobody keeps the
pool, B takes the keeping, and A takes it too). The cure is the same: a change and what it read are checked and
carried out in one step, so A's change is refused when what it read is no longer true.

Whatever runs beside something else is decided in one of three ways: by a pure function, which only computes;
by a change to Redis carried out in one step; or by a short script that Redis runs alone. Every piece of shared
state has one owner, or changes in one step together with what the change depends on. A thread only carries out
what a rule says, so the rules are tested without threads.

## Words used here

The shared words (store, fleet, the pool, the tip, view, the cache, entry, turn, decision, script) are in
[README.md](README.md). This page adds these.

| Word | What it means here |
| --- | --- |
| **machine** | A pure function: from what it knew and what just happened, it says what to do. A thread carries that out. |
| **owner** | The one thread that may change a piece of state. |
| **question**, **answer** | A question is one command that reads Redis and changes nothing; the answer is what Redis said. |
| **write** | One command that changes Redis. A decision only lists its writes. |
| **the script** | `lua/atomic.lua`: it carries out the writes of a decision if every answer is still the same. |
| **refused** | A decision whose answers changed: nothing was written, and it is made again. |
| **the model of Redis** | The part of Redis that the fleet uses, as a plain Haskell value. Tests run decisions against it. |
| **the model of the fleet** | The rules of the fleet tip as pure functions, in `RedisSpec`. |
| **cell** | One smallest thing Redis holds: a field of a hash, a member of a set, the score of a member, or what a plain key holds. |
| **keeper**, **tenure**, **fence**, **lease**, **report**, **ballot**, **next block**, **unwell** | Defined in [keeper.md](keeper.md#words-used-here). The code calls the tenure the lease of the pool. |
| **put** | The keeper writes transactions of its node's mempool into the pool, with nothing judged. |
| **withdrawal** | Removing a transaction from the pool with all that spends from it. |
| **version of the pool** | A number that each write of the pool raises; a request reads the pool at one version. |
| **the keeper's block** | The keeper's own newest block, while its lease runs (`keeperTarget`, `keeperBlock`). The tip moves only there. |
| **move** | Taking the tip to the keeper's block, with the pool (`moveTip`). The store that does it is always the keeper. |
| **one write at a time** | The keeper makes its puts, withdrawals and moves under one lock (`memberWriting`). |
| **member** | The part of a store that takes its turns in the fleet (`Haskoin.Store.Fleet.Member`). |

Terms of the trade:

| Term | In plain words |
| --- | --- |
| **STM**, **TVar** | Software transactional memory: threads share variables (TVars); a block of reads and writes runs as one whole, and runs again if another thread changed a variable it read. A thread can wait in STM until a variable changes. |
| **MVar** | A box that holds a value or is empty; a thread that takes it while empty waits. Used as a lock. |
| **IORef** | A plain mutable variable; `atomicModifyIORef'` changes it in one step. |
| **property** | A statement that QuickCheck checks on many random cases. |
| **Lua script** | A small program that Redis runs from start to end without running any other command meanwhile. |
| **native transaction of Redis** | `WATCH`, then `MULTI` and `EXEC`: Redis runs a batch only if no watched key changed since `WATCH`. |
| **Valkey** | A free copy of Redis, which the tests run in a container. |
| **invariant** | A statement that is true in every state the system can reach. |
| **pin** | A request fixes the version of the pool at its first read, and every later read of it names that version. |
| **fold** | A running total over many transactions (such as what the pool holds at one busy address), kept so that it need not be added up again. |
| **bracket** | A function that runs a clean-up however the code between ends. |

## The rule

Whatever runs at the same time as something else is one of three things:

1. A **machine**, in a module of its own, tested with QuickCheck on random sequences of events.
2. A **decision** about what Redis holds.
3. A short **Lua script** that Redis runs alone, tested against a model of it.

The threads keep the state and carry out what these say. Within one store, threads share state by the first,
second and fourth ways below; across the fleet, Redis is changed by the third.

A race is ruled out in one of four ways. Each piece of state below names its way.

| Way | What it means |
| --- | --- |
| **A single owner** | One thread changes the state. Others at most read it. |
| **One STM transaction per change** | The state is read, the change worked out and the new state written in one STM transaction. |
| **One step in Redis** | A change to Redis and what it depends on are one step. |
| **The order of one queue** | Events that must keep their order go through one queue that one thread reads. |

One step in Redis takes one of two forms. A Lua script reads again what it depends on (the tip, the keeper's
block) and answers `raced` if that changed: like a refused decision, it then changes nothing. For the pool and
the keeping, the step is a decision ("Decisions in one step").

## The parts of a store

A store has two halves, each started by a module of its own (`Manager.Fleet`, `Manager.Node`), and
`Haskoin.Store.Manager` puts them together.

- **The fleet** is the database with the reader of the node's block files, the member
  of the fleet in Redis, and the events of the fleet.
- **The node** (given, found or the store's own, which a store requires) is the link to the node, the follower
  that takes the node's chain in, the watch of the node's block files, and the mirror of the node's mempool in
  the pool ([node.md](node.md), [mempool-mirror.md](mempool-mirror.md)). The store does no peer-to-peer
  networking and validates nothing: the node does both.

The rest of the store reads the node's half through one record of functions, `HealthReads`
(`Haskoin.Store.NodeHealth`), built in `Manager.Node` and nowhere else: the **seam**. Only `/health` reads it.
It gives how the store stands with its node (the `node` check: the RPC, the subscription, the sync of the
node), why the follower stopped, how the mempool stands with the node's, and how many transactions the mirror
still waits for. A request reads nothing of the node's half: what it knows of the chain is its view of the
database at the fleet tip (`chainOf` of `Haskoin.Store.Common`, [one-fleet.md](one-fleet.md)).

Each field reads state that its owner keeps (the follower, the link, the mirror), in `IO` or in one STM
transaction, and changes nothing, except `asked`, which only asks the link to look at the node, without waiting.
So the record adds no shared state and no rule beyond the link's below.

## The follower

One thread, the follower's, walks the node's chain each time that it is woken
([node.md](node.md#what-makes-the-store-ask-the-node)). It alone puts blocks on the database, through the importer
(`Haskoin.Store.BlockStore.Import`). A thread of the folder, the settler, folds the oldest steps into the files and
joins them when the folder says that one is due.

| State | Who writes it | Rule |
| --- | --- | --- |
| whether something woke the follower (`wake`) | the link's session and `/health` set it; the follower clears it | one `TVar` (1) |
| the node's best block as last heard (`nodeBest`) | the follower | single writer |
| why the follower stopped (`stopped`) | the follower, and the link's session | one `TVar`, written whole |
| whether the RPC and the subscription are up (`rpcUp`, `zmqUp`) | the link | one `TVar` each (2) |
| whether a check of the store's chain is due (`recheck`), and how far one has gone (`checking`) | the link's session sets `recheck`; the follower moves it to `checking` and clears both | one STM transaction each way (4) |
| whether `/health` asked for a look at the node (`asked`) | `/health` sets it; the thread of the probes clears it | one `TVar` (3) |
| the highest height of the store's tip since it started (`highest`) | the follower, at each walk | single writer (5) |

1. Wakes that come while the follower walks become one, and the walk that follows asks the node anew.
2. A call of the RPC that answers sets the RPC up. One that fails or runs out of time sets it down, which ends
   the session. A reader may see one of the two a moment late; nothing decides on both at once.
3. Requests that come while a probe runs become one: a request sets it only when it is not set.
4. `/health` reads `recheck` and `checking` in one transaction (`followerChecking`), and the walk moves a due
   check from the one to the other in one, and back if the check fails, so that no reader sees the store follow
   its node between the end of a session and the end of the check that it owes. Tested: `nodeRestarts` of
   `MempoolSpec`.
5. How deep a reorganisation goes is counted from it, not from the tip when a walk began, so two walks that each
   take back sixty blocks count a hundred and twenty. The walk takes back no tip whose fork is more than `keep`
   blocks (100) below it (`Haskoin.Store.Follow.tooDeep`, a pure function of the two heights and `keep`): it
   ends refused (`TooDeep`). The follower then writes the marker `rebuild` in the folder of the network and syncs
   it, says why in the log and as `stop` of the check `node`, and throws `RebuildNeeded`. The store unwinds as at
   any stop: the mirror lets its lease go, the member stops with it, and the program exits with status 75. The next
   start builds the database again from nothing ([bootstrap.md](bootstrap.md)), its `/health` answering 503
   with the check `preparation`. To its fleet that is a store that stopped, then one that joins. Tested: the tables
   and the model of `FollowSpec`, the markers in `PrepareSpec`.

`/health`, the mirror and the member's turn read `nodeBest`. `/health` reports `stopped` as `stop` of its check
`node`. The member's turn asks the node nothing on a clock: it reads `nodeBest` with `rpcUp` and `zmqUp` in one
transaction, and gives no block while either is down, so a store whose node is down does not vote. The height and
work of a block, which its hash fixes, it keeps for the last few blocks asked (`remembering` of
`Haskoin.Store.Manager.Fleet`), answers only, never that the node lacked a block.

## The database and the block files

The block files are the node's; nothing in the store writes them.

| State | Machine | Rule |
| --- | --- | --- |
| the recent layer of the database, with the places of each block in the node's files | the importer, one step for each block; the settler takes the oldest at a fold | single owner: the follower's thread. It waits in STM, with no lock held, while the layer holds 232 steps |
| the files of the database and their manifest | the settler thread, at each fold or join (`maintain`) | single owner: the settler. It is woken by each push, and a new manifest is one rename |
| the open files of the reader of the node's files | `Haskoin.Store.BlockFiles`, one `IORef` | one `atomicModifyIORef'` per change |

Any thread may open a block file. Two threads that open one at once keep one open file between them, and the
other is closed.

A reader of the database never sees half a block: a step is one push on the layer, and the web server reads through
a view that the follower's thread takes right after the push (`noteBest`). A view holds the files of one manifest
and one value of the layer, both immutable, so a fold or a later block changes nothing it reads.

The importer waits for the settler, and the settler never waits for the importer: with a full layer a fold is due
or running, and the push that filled the layer woke the settler. Taking a block back waits for no fold, so a
reorganisation makes room by itself. The settler's thread is linked to the main one: when a fold fails, or finds a
damaged file, the store stops, which ends the wait of the importer.

A reader of the block files takes no lock. It reads at a place that the database gave it, and the node may
write other bytes there after a crash, so a block leaves the reader only if its header has the hash asked for
([block-files.md, "Reading"](block-files.md#reading)). Readers share files that are open for reading, with
`pread`, which reads at an offset without moving anything that another reader uses.

## The mirror of the node's mempool

The follower does not handle the node's transactions. One thread, the machine's
(`machineThread` of `Haskoin.Store.Mirror.Run`), owns one pure machine, `Haskoin.Store.Mirror`. A worker thread
makes its calls to the node, one at a time and in the order of the requests (A2 of
[mempool-mirror.md](mempool-mirror.md)). A fetch goes in four parts at once, on four connections, and the
worker answers it whole.

The machine's thread takes one event at a time, waiting for them in one STM wait that prefers them in this
order: the subscription of the link made or gone; the end of a lease; a turn of the member; an answer of the
node; a move of the fleet tip; a refill of the pool; a message of the node. The machine decides; the runner
carries out.

Only the keeper runs the machine: a store that does not keep hears nothing of the node's mempool, and reads the
pool in Redis when it answers. [mempool-mirror.md](mempool-mirror.md) says what the machine guarantees.

| State | Who writes it | Rule |
| --- | --- | --- |
| the machine: what it remembers of the node and the pool, ids only | the machine's thread | single owner; every change is `step` |
| the queue of what the node published (`heard`) | the thread that reads the node's messages; the machine's thread reads it | one bounded queue (1) |
| the requests (`jobs`) and the answers (`answers`) | the machine's thread writes requests, reads answers; the worker the reverse | the order of two queues, one call at a time |
| whether this store keeps (`keeping`) | the machine's thread | one `TVar`, written alone |
| what `/health` reads of the mempool (`health`) | the machine's thread, after each step | one STM transaction per write |

1. The queue is kept only while the store keeps the pool. A writer that finds it full waits. So the link
   waits, and the node drops what it cannot send, which the counter of its topic shows to the machine.

The thread that reads the node's messages reads `keeping`. Since the node answers in the order asked, the
answers come back in the order of the requests.

## The fleet

Every store is a member of a fleet, alone or not. The fleet keeps in Redis the tip, the pool, the leases and
reports and the events. All of it is written only in single steps, and each step reads again what it depends on.

The decisions of `Haskoin.Store.Fleet.Pool.Decide` write the pool, its events and the move of the tip with the
pool; its `turn` decision writes the reports, the ballots and the keeping.

The model of the fleet is at the top of `RedisSpec` (which block the stores agree on, from
`Haskoin.Store.Fleet`, and leases). `RedisSpec` runs the reports and the move of the tip in Redis against it,
step by step.

### Decisions in one step

**The problem.** A change to the pool depends on what Redis holds, and another store may change that at any
moment. So the change and what it depends on must be one step. A Lua script that Redis runs alone is one step,
but it has two faults:

- **Redis undoes nothing.** A script that fails after its first write keeps what it wrote.
- **The rules are kept twice**, in Lua to run and in Haskell to test against.

**What is done.** A change is a decision (`Haskoin.Store.Fleet.Atomic`):

1. The decision runs in Haskell. It can only ask Redis questions and add to a list of writes. It runs in any
   monad, so its type says that it does nothing else. Every question is kept with its answer.
2. The script (`lua/atomic.lua`) is given the questions with their answers, and the writes. It asks every
   question again.
3. If one answer differs, the script writes nothing and says so. The decision is refused, and is made again.
4. If all are the same, the script carries out the writes.

For example, a put asks "is the tenure in Redis still the keeper's?" and "does the pool spend this coin
already?", and lists the writes. If another store takes the keeping before the script runs, the first answer
differs: nothing is written, and the put is decided again, to find that the store no longer keeps.

**Why that is one step.** Redis runs the script alone, so the answers are all true at one moment, that of the
script, and the writes are what the decision would have written had it run inside Redis then. The script
compares every answer before its first write, then runs plain commands with nothing to decide between them. A
fault in a decision is an exception in Haskell, before Redis is told anything.

**What it rests on** (the specs are listed in [testing.md](testing.md)):

| Part | Held by |
| --- | --- |
| A decision does nothing but ask and write | its type: `forall m. Monad m => Atomic m a` |
| The script compares before it writes, and decides nothing | no rule of the fleet is in it |
| A decision sees its own writes as the model of Redis says them (`replay`) | `CellsSpec` (1) |
| A decision whose answers changed writes nothing; no change is lost when many decide at once; a decision of any size is carried out | the specs of `Haskoin.Store.Fleet.Atomic`, against a Valkey |
| A decision has one clock, that of Redis when it was first asked | the model of Redis (see "One clock") |
| The writes that are sent do what all the writes do | sampled and tested (2) |
| An emptying deletes every key of the pool, and walks no key space | the pool lies in a few keys of fixed names, deleted by name (`held` of `Haskoin.Store.Fleet.Pool.Decide`) |
| No write fails in Redis for the kind of its key | types (3) |

1. What a write does to one cell is written once, in `Haskoin.Store.Fleet.Atomic.Cells`; both the model and the
   decision use it.
2. Writes that a later delete undoes are not sent (`tidy`); the rest become commands with many members. Both
   are checked against the model of Redis and tested against a Valkey, on all short lists of the kinds of
   write, and sampled on random lists.
3. A key has its kind in its type (`Haskoin.Store.Fleet.Atomic.Keys`), and each write takes keys of one kind: a
   hash written to a set does not compile. The decisions of the pool import that module, and not the writes
   without kinds.

**What it costs.** Two calls to Redis where one script would make one: a decision runs more than once, to
learn what it asks, so Redis is asked in a few calls. The longest change, a move of the tip, makes new
transactions wait meanwhile.

**One clock.** A decision judges time by one clock, read at its start. Were the clock read again at each call, a
move that took ten seconds to decide would judge the ten-second lease of its own store ten seconds late, find no
store live and give up at every turn. An early clock is safe for what stays true: a lease that had run out has
run out.

**Two fleets on one Redis.** The keys of a fleet start with `hs3:NETWORK:` (`cachePrefix` of
`Haskoin.Store.Manager.Fleet`). Stores whose keys start otherwise are another fleet on the same Redis.

### The move of the tip

The move of the tip is the longest decision. Only the keeper moves the tip and writes the pool, one write at a
time, so nothing but a lease changes what the move reads. A store renews its lease at every turn. The move asks
which leases still run, and not when each runs out (`HAbove`), so a renewal gives the same answer.

**The tip and the pool change together.** A move first writes, ahead of the readers, what leaves the pool. Then,
in the step that moves the tip, it publishes the version at which those transactions have left: what its blocks
confirmed or made invalid, with all that spends from what they made invalid ([fleet-mempool.md](fleet-mempool.md),
"In one step"). So there is no moment at which the tip is at a block and the published pool still has what the
block took out, and a request reads the pool at the version published with its tip. A move over abandoned
blocks is one step like any other.

**The cost grows with the block, not with its square:** a question about one cell goes only through the writes to
that cell (`writesTo` of `Haskoin.Store.Fleet.Atomic`).

The specs that hold the move:

| Claim | Where |
| --- | --- |
| The fleet only moves forward | [one-fleet.md](one-fleet.md#the-fleet-only-moves-forward) |
| One store writes at a time; no run of the stores is stuck, or changes the keeping for ever; a stuck or forked keeper is replaced | `Haskoin.Store.Fleet.KeepingSpec` and `RedisSpec` ([keeper.md](keeper.md#what-was-checked-and-how-far)) |
| A request at a tip whose block its store has not imported waits for the import | `Haskoin.Store.Fleet.CacheSpec` |
| A store answers from each new block while its node never stops taking transactions | `Haskoin.Store.MempoolSpec`, against Bitcoin Core in Podman |

Not held: that a move always wins within a bound when the keeper's own report changes while the move is
decided, as when its store takes blocks back over a reorganisation. That changes the keeper's block, and so,
rightly, has the move decided again.

### What the fleet relies on

Each of these invariants is true in every state that the fleet reaches.

| | Invariant |
| --- | --- |
| I1 | The tip and the pool change only together: one decision, `advance`, carried out in one step. |
| I2 | The pool holds no transaction that a node would refuse for its inputs. |
| I3 | The tip moves only to the keeper's newest block, while its lease runs; a store that lacks that block holds its requests until it has imported it. |
| I4 | Only the keeper moves the tip. |
| I5 | A store keeps a view of the tip while it is live. |

- **I2**: each input of a transaction of the pool spends an output of the pool, or one unspent at the tip; an
  output has one spender; every unconfirmed parent of a transaction of the pool is in the pool. The keeper's
  node checked the transaction, and the keeper puts it only once it found each output that it spends in its view
  at the tip or in the pool. No move comes between that read and the put: the keeper makes one write at a time,
  and the batch of the put is fenced by the tip that it was planned at. A put of a transaction that spends what
  another spends withdraws that one in the same step.
- **I3**: `advance` reads the keeper's block and lease in the step of the move (`keeperBlock`). A request at a
  tip whose block its store lacks waits (`memberAwaitTip`).
- **I4**: `advance` asks for the keeper's tenure in the step of its writes (`fenced`). A store takes or keeps
  the keeping only in its turn step (`turn` of `Haskoin.Store.Fleet.Pool.Decide`). A keeper that lacks the old
  tip's block moves over a way that it does not know, and the pool starts again (`wayBetween`).
- **I5**: `prune` decides what to keep in the STM transaction that lets views go, and a block joins the recent
  ones before its view is taken.

### The cache of xpubs: trees that never change

A request answers from one block (its pin). The cache of xpubs follows the same rule: the tree of a key is a
function of the key, the gaps and the block. A page or a node is named by its bytes and written once (`HSETNX`);
the version of a block is a field that names its root, and a root is a function of its block. Every store that
makes a tree makes the same bytes and the same names, so a second writer changes nothing and no lock is needed.
The put runs alone, as one script, so it sees its own checks and its writes together. A reader reads the root of
its own block, which is there or not, and builds the tree in memory itself when something is gone. So no order
of blocks, writes, evictions and reads gives a request balances of another block
([xpub-indexing.md](xpub-indexing.md), "What it does not do").

### The member's own state

| State | Who changes it | Rule |
| --- | --- | --- |
| `views`, with `recent`, `reported`, `tip` | the member and the follower, which both let old views go | one STM transaction per change (`keepViews`) |
| `healthy`, `owed`, `newBest`: what wakes the member | set by the web server's health check (`setHealthy`) and the importer (`noteBest`); cleared by the member | read and cleared in one STM transaction (1) |
| `synced`: whether the follower has been in sync with its node since the store started | set once by the follower at the end of a walk at its node's best block (`noteSynced`); never cleared | read with the others (1, 2) |
| `started`, the start of the time of the pool after a block (`BlockStart`) | the importer starts it (`noteBest`), the keeper's move marks it (`moveTip`), the machine's thread ends or drops it | one STM transaction per change, with what it depends on. Only observation: no decision reads it |

1. `memberLoop` reads them, and clears what its turn sees to, in one STM transaction, so a signal that comes
   during a turn wakes the next. A member starts unwell and owing a turn, and is fit for turns only once the web
   server says so.
2. A member takes no turn, so no report, no vote and no keeping, before its follower's first walk that ends in sync
   (`InSync`) since the store started. A store that starts again after a crash may be behind what it last reported,
   and replays the blocks above what it kept; meanwhile it may be within the lag allowed and 50 blocks of its
   node (fit), and a lone store that took the keeping then would move the fleet tip back. This is not enough
   alone, since the node may have lost its newest blocks too: a store in sync with such a node is kept from the
   keeping by the work of the last keeper's next block ([keeper.md](keeper.md#the-rules), rule 6). Once in sync it
   stays so for its life: falling behind later is for `memberWell` to judge. Until then a request that finds the
   store without the tip's block does not wait, and gets 503 (`memberAwaitTip`): no turn would say that the store
   is far behind.

When the member takes a turn is a pure function, `Haskoin.Store.Fleet.turn`: none while the store is not fit for
turns or before it was first in sync; one at a new block; one every two seconds; one as soon as the store is fit
again, or in sync for the first time.

A store is **fit for turns** when (`Haskoin.Store.Fleet.memberWell`):

1. it has heard its node's best block since it started;
2. its blocks are within the lag allowed of that block;
3. it is no more than `farthest` blocks (50) behind it, whatever lag is allowed. Further behind, a turn alone at
   the tip would make the fleet start its pool again.

Being fit is not being well: a store that fails the check `fleet` (unwell) still takes its turns. `FleetSpec`
replays any sequence of blocks, health changes, timers and the first sync through `turn`: none before the sync, and
one as soon as the member is both fit and in sync. A turn puts no transaction. The mirror
does, in batches (`memberPut`).

### The keeper of the pool

One store of the fleet holds the keeping of the pool and writes the mirror of its node's mempool into it
([mempool-mirror.md](mempool-mirror.md)). What the keeping, the tenure, the fence, the ballots and the lease are
is in [keeper.md](keeper.md). Here is what runs at once, and the rule that makes each safe.

| State | Who writes it | Rule |
| --- | --- | --- |
| `fleet:tenure`, `fleet:tenure-ends`: the keeping | the store that takes, renews or gives it up | one decision, `hold`, in the turn step; it reads the ballots and recent blocks in the same step |
| `keeping`: the keeping as the store sees it | the machine's thread | one `TVar`; a timer of the lease's length lets it go if no turn renews it; a store that stops gives it up (`releaseLease`) |
| the pool in Redis | the keeper alone, one write at a time | each batch of `Haskoin.Store.Fleet.Pool.Write` is a native transaction that watches the tenure and the counter of versions (and the tip, for a batch that writes it); the move's own step names the tenure (`fenced`) |
| `pool:memo`: the folds that readers keep | any request, after its answer | kept only under the last change of its address ([fleet-mempool.md](fleet-mempool.md), "Folds kept for each change") |
| the version of the pool that a request reads | the request | pinned at its first read, inside the script that reads (`pool.pin`); reads of one request that run at once wait for the first, under one `MVar` |
| `fleet:says`: the keeper's status for `/health` | the keeper, under its tenure | one fenced decision, `say` |
| `fleet:reorganisations`, `fleet:restored`, `fleet:refilled` | the move of the tip; the keeper, under its tenure | counted in the move's decision; restored by one fenced decision that never lowers them ([mempool-mirror.md](mempool-mirror.md#after-a-reorganisation)) |
| `fleet:next`: the keeper's next block | the keeper, under its tenure | one fenced decision, `propose`, in the turn step |
| `fleet:votes`: each store's ballot | each store, its own field | in its turn step, with its report and the keeping |
| `awaiting`: requests that wait for the tip's block | each such request | counted while it waits, let go in a `bracket` |
| `fleet:dsproofs`, `fleet:dsproof-tx`: the double-spend proofs (Bitcoin Cash Node) | the keeper alone | both keys replaced in one fenced decision, `prove` ([mempool-mirror.md](mempool-mirror.md#double-spend-proofs)) |

**Two keepers at once cannot write.** A keeper can stall past its lease and go on, and may try to write once
more before its timer ends the keeping. Each write names the keeper's tenure, and the decision asks Redis which
tenure there is in the same step as its writes (`fenced`). The old keeper's puts come back `False`, its
withdrawals and its status come back refused, and it hears at its next turn that it no longer keeps. A store
that takes the keeping again draws a new random word, so even its own old tenure cannot write. The fence asks
which tenure there is, not the clock: a tenure that ran out and that no store took yet still writes, which is
harmless, since no other keeper writes meanwhile. A Redis that lost its keys holds no tenure, and the next store
to ask takes a new one.

## The web server

The web server answers each request in the thread of its connection, or in a thread apart if it is long
([congestion-control.md](congestion-control.md#which-thread-answers)), and other threads help with a long list. What
those threads share:

| Protocol | Machine | Rule |
| --- | --- | --- |
| Admission: slots, turns and their lines | `Haskoin.Store.Web.Admission` | one STM transaction per change, masked |
| Events: the log and each client's place | `Haskoin.Store.Web.Events` | append-only log; a client's start is taken before its filter (which needs `functions`, `tweak` and `flags`) |
| The health check that the web server runs by itself (`healthCheckLoop`) | `rerunOn` | runs again when what it reads changes (1) |
| When the newest transaction entered the pool (`newestTx`) | `feedEvents` | single writer (2) |
| The last answer of `/health` (`HealthKept`), and the store's own best block (`best`) | the requests of `/health`, and the health check | one `IORef` each, written whole (4) |
| Background loops | `supervised` | a loop that fails is logged and started again |
| The threads at work on lists (`Fan`) | `shared` of `Haskoin.Store.Cores` | a request counts itself and the helpers that it takes in one `atomicModifyIORef'`, and gives them back however it ends (3) |
| The headers that the answers of one second share (`OfSecond`) | `ofSecond` of `Haskoin.Store.Web.Finish` | one write of a value that never changes; two answers that both make it, at the start of a second, make the same |
| The answers of `/block/best` and the best block, as they were made last (`BestBlock`) | `ofTip` of `Haskoin.Store.Web.State` | one write of a value that never changes, checked against the tip of each request (5) |

1. Before each check, `rerunOn` reads, in one STM transaction, what health depends on, except the clock: the
   count of best blocks published, the node's state, its best block, and whether the mirror says the mempool is in
   sync. After the check it waits for any of these to differ, or for the
   moment at which the best block's age passes its limit (`ageDeadline`; [block-gaps.md](block-gaps.md)). A
   change during a check runs it again; nothing else wakes it. `/health` reads what its answer is made of
   when asked, in memory, in one STM transaction (`healthInputs`), and works its answer out only if any of that
   is not as it was for the last answer, which it keeps with it (`healthAnswer`; 4).
2. The reader of the fleet's events writes it, at the time Redis gave the event. `/health` reads it for `age`
   of its check `mempool`.
3. A request that reads a list shares it with the cores that no other list is using.
4. The answer kept and what it was made of are one value, compared whole, so requests that write it at once cannot
   mix two: each keeps a right one, and the next request compares again. What it is made of holds the second of the
   clock, so no answer is kept longer than that. The store's own best block (`best`) is kept the same way, with its
   hash, and is read from the database again when the newest step of the folder is of another block. An input that
   `/health` came to read outside `HealthInputs` would make an answer stale: `reportOf` is given nothing else.
   Tested: `HealthSpec` changes every input alone.
5. A request takes the kept answer, or the kept block, only if the hash with it is the one of the block that the
   request answers from. Otherwise it reads the block, encodes it for an answer, and keeps that. The best block of a
   tip and its JSON are the same for every request, so two that write at once may only make a third do it again.

### Lists read on several cores

A request for a list of transactions by their ids, for their raw bytes, for the balances of a list of addresses, for
the unspent outputs or the transactions of several addresses, or for several extended keys that the cache does not
have reads its items in the node's files or in the
folder, one after another. With one client the other cores would idle meanwhile. With a client for each core, more
threads would only make the requests wait for each other. So a list is read with helpers only when there are cores
for them (`shared` in `Haskoin.Store.Cores`):

- **Who helps is decided once, in one step.** One count for the database (`Fan`) says how many threads work on lists.
  A request adds itself and takes as many helpers as the count leaves under the number of cores, and no more than it
  has chunks of work. With none left, or a short list, it reads the list by itself as one chunk, which costs two
  changes of the count or nothing.
- **Small chunks come from one queue.** The request's own thread and its helpers each take the next chunk when they
  are done with the last. A helper that starts late takes fewer, and nothing waits for it to start. Each chunk is
  found, read, decoded and encoded by the thread that took it, and the results are put together in the order of the
  list. A list of fewer than eight transactions is not shared. The transactions
  that a client names come in pages of four, so they are never shared here: the web server reads and
  encodes several of those pages at once.
- **The request's thread yields once** after it made its helpers: a new thread is on the core of the thread that
  made it, and an idle core gets it only when the scheduler runs. A helper yields after each chunk, so that a request
  that waits for its core gets it.
- **No helper outlives its call.** Each is made with `withAsync`, so an end of the request (a client that left, an
  exception) ends the helpers first, and the call returns only after the last of them. The call is inside
  `withChain`, so the view of the database is open for as long as a helper reads it.
- **An error is the one that a single thread would have met.** When a chunk fails no other is begun, and the request
  gets the error of the first chunk that failed, in the order of the list.

The count is of threads that work on lists, and not of busy cores: requests of other kinds are not in it. What keeps
those from waiting is that a helper has a few items at a time.

The import does not use it. It splits its work over all cores with a thread bound to each (`onAllCores`,
[block-import.md](block-import.md)).

## What still waits on a clock

Every other wait of a store is for an event: a block, a transaction, a change of state in STM, a message of Redis
or of the node. The rule is events, not timers: what remains on a clock is either Bitcoin Core's own timing, or
the bound of something that sends no signal.

| Wait | Where | Period | Why a clock |
| --- | --- | --- | --- |
| A call of the node's RPC | `rpcBatch`, `sendNode` | 30 s at most | Bitcoin Core's `-rpcservertimeout` |
| A node that is starting or down | `keepLinked`; `untilAnswered` (`Start`, `Prepare`, `Manager.Files`, `Manager.Node`) | 1 s between tries | as `bitcoin-cli -rpcwait`: a refused connection or a warm-up says nothing when it ends |
| The member's turn | `memberLoop` | 2 s, and at each new block | the lease: a store that stops reporting is left behind |
| The keeping of the pool, as the store sees it | `leaseTurn` | at each turn; ends after a lease | the same lease |
| GHC's figures for StatsD | `Runtime` | 1 s, only with StatsD | the period at which the client flushes |
| The web server's gauges | `admissionLoop` | at most one report a second, on a change | the same |
| Prices | `price` | 90 s (`tickerRefresh`) | the ticker sends nothing |
| A loop of the web server that failed | `supervised` | 1 s after a failure | how soon to try again |
| One call of Redis | `memberTip`, startup | 2 to 6 s | a bound on one call, never a period |

The read of the fleet's events (`memberEvents`) and the subscriber of Redis's announcements wait in Redis
without end. What ends them when Redis is gone is the end of their connection: a Unix socket closes, and a TCP
peer that vanished is found by TCP keepalive, which hedis, the Redis client library, turns on for each of its
connections, at the system's timing (`fleetEventsAfter` of `Haskoin.Store.Fleet.Redis`). The end of either ends
the store: Redis is a hard dependency, and no loop of the store waits for it to come back.

## Known limits

- **Redis that fails over to a replica that lags** while the store's connections hold: the stores do not
  notice, and what was put since is gone from the pool. The pool gets what the node announces from then on, and
  what it lacks stays missing until the keeper next reads its node's mempool: at the next block on Bitcoin Cash
  Node, and on Bitcoin Core at the next reason for a reading ([mempool-mirror.md](mempool-mirror.md)). Run Redis
  without replicas that can be promoted behind.
- **The stream of events keeps 10,000 entries.** A listener further behind loses what was trimmed, without an
  error.
- **Transactions wait after a block**, while the move writes what leaves ahead and then cleans up. A move over a
  way that the keeper cannot read, or longer than 50 blocks, empties the pool
  ([fleet-mempool.md](fleet-mempool.md#when-nobody-can-say-what-the-blocks-did)), and transactions wait until
  the keeper has read its node's mempool again.
- **The tip follows the keeper's node.** A keeper whose node is late holds the fleet back until every other
  store is two blocks past it, with at least as much work (rule 4 of
  [keeper.md, "The rules"](keeper.md#the-rules)); in a fleet of one, the tip is as late as its node.

## Checking a change

- **A change to a machine changes its spec.** Add the property that the change keeps.
- **A new piece of shared state** names its owner and its rule in the tables above.
- **A change to a Lua script** is tested against Redis (the `Haskoin.Store.Fleet.*` specs), and the model of the
  fleet changes with it.
- **A change to a decision of the pool** is tested against the model of the fleet (`RedisSpec`).
- **A new key of the pool** goes in `Haskoin.Store.Fleet.Pool.Layout`, in `held` of
  `Haskoin.Store.Fleet.Pool.Decide` (so that an emptying deletes it), and in the clean-up (`cleanUp` of
  `Haskoin.Store.Fleet.Pool.Write`). A write of it adds and overwrites nothing that a published version can see.
- **A new key** is named in its record of keys, with its kind. A decision imports
  `Haskoin.Store.Fleet.Atomic.Keys`, never the writes of `Haskoin.Store.Fleet.Atomic`.
