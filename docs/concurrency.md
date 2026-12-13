# Concurrency in haskoin-store

What runs at the same time in a store and across a fleet, who may change
what, and why no order of events breaks it. It ends with the known
limits and what to check when you change something.

Read the part about a protocol before you change it, and keep this page
in step with the code.

## In short

A store is a few dozen threads, a RocksDB database that one of them
writes, and a Redis that every store of a fleet (the stores that share
one Redis) shares. In Redis are the tip, the block that every store
answers from, and the pool, the transactions not yet in a block. One
store at a time, the keeper, writes the pool and moves the tip; its job
is called the keeping.

Such a program breaks in two ways. Two parts change the same thing at
once: store A and store B both add 1 to a count of 5, and the count ends
at 6. Or one part acts on what another has just changed: store A reads
that nobody keeps the pool, store B takes the keeping, and A takes it
too. Both are cured below by the same means: a change and what it read
are checked and carried out in one step, so that A's change is refused
when what it read is no longer true.

So whatever runs beside something else is decided in one of three ways:

- by a pure function, which only computes and changes nothing itself;
- by a change to Redis that is carried out in one step;
- by a short script that Redis runs alone.

Every piece of shared state has one owner, or changes in one step
together with what the change depends on. A thread only carries out what
a rule says, so the rules are tested without threads.

It has a cost. A change to Redis takes two calls where a single Lua
script would take one. And the longest change, a move of the tip, makes new
transactions wait meanwhile.

## Words used here

The shared words (store, fleet, the pool, the tip, view, the cache,
entry, turn, decision, script) are in [README.md](README.md). This page
adds the words of the project below, and then the words of the trade that
it uses.

| Word | What it means here |
| --- | --- |
| **machine** | A pure function: from what it knew and what just happened, it says what to do. A thread carries that out. |
| **owner** | The one thread that may change a piece of state. |
| **mailbox** | A queue of messages that one thread reads, in order. |
| **question** | One command that reads Redis and changes nothing. |
| **answer** | What Redis said to a question. |
| **write** | One command that changes Redis. A decision only lists its writes. |
| **the script** | `lua/atomic.lua`: it carries out the writes of a decision if every answer is still the same. Any other Lua script is named as such. |
| **refused** | A decision whose answers changed: nothing was written, and it is made again. |
| **pass** | One run through the code of a decision, from its start. |
| **the model of Redis** | The part of Redis that the fleet uses, written as a plain Haskell value. Tests run decisions against it. |
| **the model of the fleet** | The rules of the fleet tip as pure functions, in `RedisSpec`. |
| **cell** | One smallest thing Redis holds: a field of a hash, a member of a set, the score of a member, or what a plain key holds. |
| **area** | A set of keys that is emptied all at once. |
| **index of an area** | A set in Redis that names every key of an area that exists, so that emptying needs no search. |
| **keeper**, **tenure**, **fence**, **lease**, **report**, **ballot**, **next block** | The words of the keeping, defined in [keeper.md](keeper.md#words-used-here). The code calls the tenure the lease of the pool. |
| **put** | The keeper writes transactions of its node's mempool into the pool, with nothing judged. |
| **withdrawal** | Removing a transaction from the pool with all that spends from it. |
| **unwell** | A store that fails the check `fleet` of `/health` ([keeper.md](keeper.md#words-used-here)). |
| **version of the pool** | A number that each write of the pool raises; a request reads the pool at one version. |
| **the keeper's block** | The keeper's own newest block, while its lease runs (`keeperTarget`, `keeperBlock`). The tip moves only there. |
| **move** | Taking the tip to the keeper's block, with the pool (`moveTip`). The store that does it is always the keeper. |
| **one write at a time** | The keeper makes its puts, withdrawals and moves of the tip one after the other, under one lock (`memberWriting` of `Haskoin.Store.Fleet.Member`). |
| **member** | The part of a store that takes its turns in the fleet (`Haskoin.Store.Fleet.Member`). |
| **fit for turns** | A store whose own blocks are healthy enough for it to take turns at all (`memberWell`, below). |

### Words of the trade

These are terms of Haskell, of Redis or of testing. The page uses each in
the sense below.

| Term | In plain words |
| --- | --- |
| **STM** | Software transactional memory: a way for threads of one program to share variables. A block of reads and writes of such variables runs as one whole; if another thread changed a variable that it read, it runs again. A thread can also wait in STM until a variable changes, with no polling. |
| **TVar** | A variable that STM reads and writes. |
| **MVar** | A box that holds a value or is empty. A thread that takes it while it is empty waits; used as a lock. |
| **IORef** | A plain mutable variable; `atomicModifyIORef'` changes it in one indivisible step. |
| **QuickCheck**, **property** | A property is a statement that a test checks on hundreds or thousands of random cases; QuickCheck is the tool that draws them. |
| **Lua script** | A small program that Redis runs from start to end without running any other command meanwhile. |
| **native transaction of Redis** | `WATCH`, then `MULTI` and `EXEC`: Redis carries out a batch of commands only if none of the watched keys changed since `WATCH`. |
| **Valkey** | A free copy of Redis, which the tests run in a container. |
| **invariant** | A statement that is true in every state the system can reach. |
| **pin** | A request fixes the version of the pool that it reads at its first read, and every later read of the request names that version. |
| **fold** | A running total worked out over many transactions, such as what the pool holds at one busy address, kept so that it need not be added up again. |
| **bracket** | A Haskell function that runs a clean-up however the code between ends, by an error too. |

## The rule

Whatever runs at the same time as something else is one of three things:

1. A **machine**, in a module of its own, tested with QuickCheck on
   random sequences of events.
2. A **decision** about what Redis holds.
3. A short **Lua script** that Redis runs alone, tested against a model
   of it.

The threads keep the state and carry out what these say. Within one
store, the threads share state by the first, second and fourth ways
below; across the fleet, Redis is changed by the third.

A race is ruled out in one of four ways. Each piece of state below names
its way.

| Way | What it means |
| --- | --- |
| **A single owner** | One thread changes the state. Others at most read it. |
| **One STM transaction per change** | The state is read, the change worked out and the new state written in one STM transaction. |
| **One step in Redis** | A change to Redis and what it depends on are one step (see below). |
| **The order of one queue** | Events that must keep their order go through one mailbox that one thread reads. |

One step in Redis takes one of two forms. A Lua script reads again
what it depends on (the tip, the keeper's block),
and answers `raced` if that changed: like a refused decision, it then
changes nothing. For the pool and the keeping, the step is a
decision ("Decisions in one step", below).

## The parts of a store

A store has two halves, each started by a module of its own, and
`Haskoin.Store.Manager` puts them together.

| Half | Module |
| --- | --- |
| The fleet | `Manager.Fleet` |
| The node | `Manager.Node` |

- **The fleet** is the database with the reader of the node's block
  files, the watch on its stalls, the member of the fleet in Redis, and
  the events of the fleet.
- **The node** (given, found or the store's own, which a store requires)
  is the link to the node, the follower that takes the node's chain in,
  the watch of the node's block files, and the mirror of the node's
  mempool in the pool ([node.md](node.md),
  [mempool-mirror.md](mempool-mirror.md)). The store does no peer-to-peer
  networking and validates nothing: the node does both.

The rest of the store reads the node's half through one record of
functions, built in `Manager.Node` and nowhere else. It is the
**seam**: all that the rest of the store knows of that half.

| Record | Who reads it |
| --- | --- |
| `HealthReads` | `/health` |

A request reads nothing of the node's half: what it knows of the chain
is its view of the database at the fleet tip (`chainOf` of
`Haskoin.Store.Common`, [one-fleet.md](one-fleet.md)).

- **`HealthReads`** (`Haskoin.Store.NodeHealth`) gives how the store
  stands with its node (the `node` check of `/health`: the RPC, the
  subscription, the sync of the node), why the follower stopped, how the
  mempool stands with the node's, and how many transactions the mirror
  still waits for.

Each field reads state that its owner keeps: the follower, the link, the
mirror. A field is a read, in `IO` or in one STM transaction, and
changes nothing, with one exception: `asked`, which a request of
`/health` calls, and which only asks the link to look at the node,
without waiting. So the record adds no shared state and no rule to this
page beyond the link's below.

## The follower

One thread, the follower's, walks the node's chain each time that it is
woken ([node.md](node.md#what-makes-the-store-ask-the-node)). The
database is written by it alone, through the importer
(`Haskoin.Store.BlockStore.Import`).

| State | Who writes it | Rule |
| --- | --- | --- |
| whether something woke the follower (`wake`) | the link's session and `/health` set it; the follower clears it | one `TVar` (1) |
| the node's best block as last heard (`nodeBest`) | the follower | single writer |
| why the follower stopped (`stopped`) | the follower, and the link's session | one `TVar`, written whole |
| whether the RPC and the subscription are up (`rpcUp`, `zmqUp`) | the link | one `TVar` each (2) |
| whether a check of the store's chain is due (`recheck`), and how far one has gone (`checking`) | the link's session sets `recheck` when it ends and when the next begins; the follower moves it to `checking` and clears both | one STM transaction each way (4) |
| whether `/health` asked for a look at the node (`asked`) | `/health` sets it; the thread of the probes clears it | one `TVar` (3) |

1. Wakes that come while the follower walks become one, and the walk
   that follows asks the node anew.
2. A call of the RPC that answers sets the RPC up. One that fails or runs
   out of time sets it down, which ends the session. A reader may see
   one of the two a moment late; nothing decides on both at once.
3. Requests that come while a probe runs become one.
4. `/health` reads `recheck` and `checking` in one transaction
   (`followerChecking`), and the walk moves a due check from the one to
   the other in one, and back if the check fails, so that no reader sees
   the store follow its node between the end of a session and the end of
   the check that it owes. Tested: `nodeRestarts` of `MempoolSpec`.

`/health` and the mirror read `nodeBest`. `/health` reports the reason
in `stopped` as `stop` of its check `node`. The link's session writes
`stopped` when the node cannot be followed.

## The database and the block files

The follower's thread writes the chain into the database through the
importer (`Haskoin.Store.BlockStore.Import`). The block files are the
node's, and nothing in the store writes them. The state:

| State | Machine | Rule |
| --- | --- | --- |
| the chain in the database, with the places of each block in the node's files | the importer, one RocksDB batch per block | single owner: the follower's thread |
| the open files of the reader of the node's files | `Haskoin.Store.BlockFiles`, one `IORef` | one `atomicModifyIORef'` per change |

Any thread may open a block file. Two threads that open one at once keep
one open file between them, and the other is closed.

A reader of the database never sees half a block: a batch is one write,
and the web server reads through a snapshot that the follower's thread
takes right after the write (`noteBest`).

A reader of the block files takes no lock. It reads at a place that the
database gave it, and the node may write other bytes there after a
crash, so a block leaves the reader only if its header has the hash
asked for ([block-files.md, "Reading"](block-files.md#reading)). Readers
share files that are open for reading, with `pread`, which reads at an
offset without moving anything that another reader uses. Tested:
`BlockFilesSpec` reads a folder of many files with eight threads at once,
checking every byte.

## The mirror of the node's mempool

The follower has nothing to do with the transactions of the node. One
thread, the machine's (`machineThread` of `Haskoin.Store.Mirror.Run`),
owns one pure machine, `Haskoin.Store.Mirror`. A worker thread makes its
calls to the node, one at a time and in the order of the requests (A2 of
[mempool-mirror.md](mempool-mirror.md)). A fetch goes in four parts at
once, on four connections, and the worker answers it whole.

The machine's thread takes one event at a time. It waits for them in one
STM wait, which prefers them in this order:

1. the subscription of the link made or gone;
2. the end of a lease;
3. a turn of the member;
4. an answer of the node;
5. a move of the fleet tip;
6. a refill of the pool;
7. a message of the node.

The machine decides. The runner carries out.

Only the keeper runs the machine: a store that does not keep hears
nothing of the node's mempool, and reads the pool in Redis when it
answers. [mempool-mirror.md](mempool-mirror.md) says what the machine
guarantees, and how each guarantee is known.

| State | Who writes it | Rule |
| --- | --- | --- |
| the machine: what it remembers of the node and the pool, ids only | the machine's thread | single owner; every change is `step` |
| the queue of what the node published (`heard`) | the thread that reads the node's messages; the machine's thread reads it | one bounded queue (1) |
| the requests (`jobs`) and the answers (`answers`) | the machine's thread writes requests, reads answers; the worker the reverse | the order of two queues, one call at a time |
| whether this store keeps (`keeping`) | the machine's thread | one `TVar`, written alone |
| what `/health` reads of the mempool (`health`) | the machine's thread, after each step | one STM transaction per write |

1. The queue is kept only while the store keeps the pool. A writer that
   finds it full waits. So the link waits, and the node drops what it
   cannot send, which the counter of its topic shows to the machine.

The thread that reads the node's messages reads `keeping`. Since the node
answers in the order asked, the answers come back in the order of the
requests.

## The fleet

Every store is a member of a fleet, alone or not. The fleet keeps in
Redis the tip, the pool, the leases and reports and the
events. All of it is written only in single steps, and each step reads
again what it depends on.

| What is written | By what |
| --- | --- |
| the pool, its events, and the move of the tip with the pool | the decisions of `Haskoin.Store.Fleet.Pool.Decide` |
| the reports, the ballots and the keeping | the turn step, a decision of `Haskoin.Store.Fleet.Pool.Decide` (`turn`) |

The model of the fleet is at the top of `RedisSpec` (which block the
stores agree on, from `Haskoin.Store.Fleet`, and leases). `RedisSpec`
runs the reports and the move of the tip in Redis against it, step by
step.

### Decisions in one step

**The problem.** A change to the pool depends on what
Redis holds, and another store may change that at any moment. So the
change and what it depends on must be one step. A Lua script that Redis
runs alone is one step, but it has two faults:

- **Redis undoes nothing.** A script that fails after its first write
  keeps what it wrote. A field that is not there, or a number that
  Redis does not take, leaves the pool half changed.
- **The rules are kept twice**, in Lua to run and in Haskell to test
  against, joined only by tests on random sequences.

**What is done.** A change is a decision
(`Haskoin.Store.Fleet.Atomic`):

1. The decision runs in Haskell. It can only ask Redis questions and add
   to a list of writes. It runs in any monad, so its type says that it
   does nothing else. Every question is kept with its answer.
2. The script (`lua/atomic.lua`) is given the questions with their
   answers, and the writes. It asks every question again.
3. If one answer differs, the script writes nothing and says so. The
   decision is refused, and is made again.
4. If all are the same, the script carries out the writes.

For example, the put of a transaction asks "is the tenure in Redis still
the keeper's?" and "does the pool spend this coin already?", and lists
the writes that put the transaction in. If another store takes the
keeping before the script runs, the first answer differs: nothing is
written, and the put is decided again, to find that the store no longer
keeps.

**Why that is one step.** Redis runs the script alone: no other command
runs until it ends. So the answers are all true at one moment, that of
the script. The decision depends on its answers and on nothing else. So
the writes are what the decision would have written, had it run inside
Redis at that moment.

**Why it cannot fail half way.** The script compares every answer before
its first write, and then runs plain commands with nothing to decide
between them. A fault in a decision is an exception in Haskell, before
Redis is told anything.

**What it rests on**, and how each part is known (the specs are listed in
[testing.md](testing.md)):

| Part | How it is known |
| --- | --- |
| A decision does nothing but ask and write | by its type: it is run as `forall m. Monad m => Atomic m a` |
| The script compares before it writes, and decides nothing | by reading it: no rule of the fleet is in it |
| A decision sees its own writes as the model of Redis says them (`replay`) | `CellsSpec`, against the model (1) |
| The model of Redis says what Redis says; a decision whose answers changed writes nothing; no change is lost when many decide at once; a decision of any size is carried out | the specs of `Haskoin.Store.Fleet.Atomic`, against a Valkey |
| A decision has one clock, that of Redis when it was first asked | tested in the model of Redis (see "One clock") |
| The writes that are sent do what all the writes do | sampled and tested (5) |
| An emptying deletes every key of the pool, and walks no key space | by construction, and tested: see "The index of an area" |
| No write fails in Redis for the kind of its key | by type (6) |

1. What a write does to one cell is written once, in
   `Haskoin.Store.Fleet.Atomic.Cells`, and both the model and the
   decision use it.
5. Writes that a later delete undoes are not sent (`tidy`): checked in
   the model of Redis on every list of up to three of 26 writes (each kind
   of write on each kind of key, at the edges of its values, and a wipe of
   each area), on an empty and a full Redis, and sampled on ten random
   lists. The rest become commands with many members: tested against a
   Valkey after each write and each two writes of one key, and on ten
   random lists of writes.
6. A key has its kind in its type (`Haskoin.Store.Fleet.Atomic.Keys`),
   and each write takes keys of one kind: a hash written to a set does
   not compile. The decisions of the pool import that module, and not the
   writes without kinds.

No row is proved: each is by type, by reading, sampled or tested. So a
fault can only be in a pure function, where it is an exception before
any write, never in the middle of a script.

**What it costs.** Two calls to Redis where one script would make one. A
decision takes more than one pass, to learn what it asks, so Redis is
asked in a few calls and not once for each question.

**One clock.** A decision judges time by one clock, read at its start.
Were the clock read again at each call, a move that took ten seconds to
decide would judge the ten-second lease of its own store ten seconds
late, find no store live and give up at every turn. An early clock is
safe for what stays true: a lease that had run out has run out.

**Two fleets on one Redis.** The keys of a fleet start with
`hs3:NETWORK:` (`cachePrefix` of `Haskoin.Store.Manager.Fleet`). Stores
whose keys start otherwise are another fleet on the same Redis.

### The index of an area: emptying without a walk

**The problem.** An emptying of a set of keys that a decision does not
know by name, such as one key for each entry of a cache, must delete every
key of it. It must not ask Redis for them with `KEYS`, which goes through
every key of the server, inside the script, with every client of that
Redis waiting. The Redis may be one that other programs use.

**The index.** Each such set of keys is an *area* (`Area` of
`Haskoin.Store.Fleet.Atomic`). It has
an *index*: a set, under `hs3:NETWORK:areas:`, of the names of the
keys of the area that exist. The script keeps it, and nothing else reads
it. No key of the fleet is in an area now: the cache of xpubs is one
key for each xpub, made and dropped by a script of its own
([xpub-indexing.md](xpub-indexing.md)), and the pool needs none: it lies in a few keys of fixed names
([fleet-mempool.md](fleet-mempool.md), "What Redis holds"), which the
emptying deletes by name (`held` of the keys of
`Haskoin.Store.Fleet.Pool.Decide`).

1. A key is named with its area, where it is named (`inArea`), and every
   write to it carries the area (`writeIn`). The name of a key is made
   from the start of its area. A key written to in two areas, or in one
   and in none, stops the decision.
2. The encoder (`commands`) puts `!ADD` and the index in front of a
   command that can make its key (`SET`, `INCRBY`, `HSET`, `HINCRBY`,
   `SADD`, `ZADD`, `XADD`), and `!KEEP` and the index in front of one
   that can take it out (`DEL`, `HDEL`, `SREM`, `ZREM`). One function of
   the write says which (`indexing`), with no default, so a new kind of
   write does not compile until it is put in one.
3. After an `!ADD` the script puts the key in the index (`SADD`). After a
   `!KEEP` it takes the key out of the index if it no longer exists
   (`EXISTS`, then `SREM`). So the index is exactly the keys of the area
   that exist, and does not grow with those that are gone.
4. `!WIPE` and an index deletes the keys of the index, a thousand at a
   time, and then the index.

**Why it is safe in a script.**

- The script decides nothing. Which of the two a write is comes from the
  caller, and the script does only what it is told, after the command,
  to the key that the command names.
- Redis runs it alone, so no other client ever sees a key without its
  place in the index, or the reverse.
- It gives the same result whatever the order: the keys and the index
  after a call are a function of the writes and of what was there. The
  order in which `SSCAN` lists the index changes nothing, as the keys are
  all deleted.
- The model of Redis never sees the index: no key of the model is one.
  So `Wipe` still means that every key of the area is gone, and
  `replay`, `Cells` and `runPure` keep their meaning.

The index is complete *by construction* for what the decisions write: a
write of a key of an area has no way not to carry it. It is *tested*
that it stays so: every property of `AtomicSpec` against a Valkey
compares each index with the keys of the model.

**What it costs.** For each command of a merged list of writes to a key
of an area: one call more (`SADD`, or `EXISTS`) and, for a key that is
gone, one more (`SREM`). The commands to one key that follow each other
are one command, so the extra calls are one for each key and kind of
write, not for each field. A wipe costs one `SSCAN` and one `DEL` for each
thousand keys of the area, and one `DEL` of the index: its cost depends
on the keys of the area and on nothing else in Redis. An index holds the
name of each key of its area, so it adds about the size of the names of
the keys to the memory of Redis.

### The move of the tip

The move of the tip is the longest decision. Only the keeper moves the tip
and writes the pool, one write at a time, so nothing but a lease changes
what the move reads. A store renews its lease at every turn. The move asks
which leases still run, and not when each runs out (`HAbove`), so a
renewal gives the same answer.

**The tip and the pool change together.** A move first writes, ahead of
the readers, what leaves the pool. Then, in the step that moves the tip,
it publishes the version at which those transactions have left: what its
blocks confirmed or made invalid, with all that spends from what they
made invalid ([fleet-mempool.md](fleet-mempool.md), "In one step"). So
there is no moment at which the tip is at a block and the published pool
still has what the block took out, and a request reads the pool at the
version published with its tip. A move over abandoned blocks is one step
like any other: what spends from their transactions is written ahead and
published with the tip.

**The cost grows with the block, not with its square.** A decision sees
its own writes. For a question about one cell it goes only through the
writes to that cell (`writesTo` of `Haskoin.Store.Fleet.Atomic`).

How this is known:

| Claim | Where it is checked |
| --- | --- |
| The fleet only moves forward | [one-fleet.md](one-fleet.md#the-fleet-only-moves-forward) |
| One store writes at a time; no run of the stores is stuck, or changes the keeping for ever; a stuck or forked keeper is replaced | `Haskoin.Store.Fleet.KeepingSpec` and `RedisSpec` ([keeper.md](keeper.md#what-was-checked-and-how-far)) |
| A request at a tip whose block its store has not imported waits for the import | `Haskoin.Store.Fleet.CacheSpec` |
| A store answers from each new block while its node never stops taking transactions | `Haskoin.Store.MempoolSpec`, against Bitcoin Core in Podman |

Not known: that a move always wins within a bound when the keeper's own
report changes while the move is decided, as when its store takes blocks
back over a reorganisation. That changes the keeper's block, and so,
rightly, has the move decided again.

### What the fleet relies on

Each of these invariants is true in every state that the fleet reaches.

| | Invariant | Why it holds, in short |
| --- | --- | --- |
| I1 | The tip and the pool change only together | one decision, `advance`, carried out in one step |
| I2 | The pool holds no transaction that a node would refuse for its inputs | see below |
| I3 | The tip moves only to the keeper's newest block, while its lease runs; a store that lacks that block holds its requests until it has imported it | `advance` reads both in its step; see below |
| I4 | Only the keeper moves the tip | the fence, in the step of the move; see below |
| I5 | A store keeps a view of the tip while it is live | see below |

- **I2** in full: each input of a transaction of the pool spends an
  output of the pool, or one unspent at the tip; an output has one
  spender; every unconfirmed parent of a transaction of the pool is in
  the pool. Why: the keeper's node checked the transaction, and the
  keeper puts it only once it found each output that it spends in its
  view at the tip or in the pool. No move comes between that read and the
  put: the keeper makes one write at a time, and the batch of the put is
  fenced by the tip that it was planned at. A put of a transaction that
  spends what another spends withdraws that one in the same step.
- **I3**: `advance` reads the keeper's block and lease in the step of the
  move (`keeperBlock`). A request at a tip whose block its store lacks
  waits (`memberAwaitTip`).
- **I4**: `advance` asks for the keeper's tenure in the step of its
  writes (`fenced`). A store takes or keeps the keeping only in its turn
  step (`turn` of `Haskoin.Store.Fleet.Pool.Decide`). A keeper that lacks
  the old tip's block moves over a way that it does not know, and the
  pool starts again (`wayBetween`).
- **I5**: `prune` decides what to keep in the STM transaction that lets
  views go, and a block joins the recent ones before its view is taken.

### The cache of xpubs: entries that never change

A request answers from one block (its pin). The cache of xpubs follows the
same rule: an entry is a function of the key, the gaps and the block; it
is written once (`HSETNX`, inside one script), so a second writer changes
nothing; a reader reads the field of its own block, which is there or not,
and makes the entry itself when it is not. So no order of blocks, writes,
evictions and reads gives a request balances of another block. The rules
X1 to X7 (the delta from an earlier block, what a block touched, the
heads, the bound) are in [xpub-indexing.md](xpub-indexing.md).

### The member's own state

| State | Who changes it | Rule |
| --- | --- | --- |
| `views`, with `recent`, `reported`, `tip` | the member and the follower, which both let old views go | one STM transaction per change (`keepViews`) |
| `healthy`, `owed`, `newBest`: what wakes the member | set by the web server's health check (`setHealthy`) and the importer (`noteBest`); cleared by the member | read and cleared in one STM transaction (1) |
| `started`, the start of the time of the pool after a block (`BlockStart`) | the importer starts it (`noteBest`), the keeper's move marks it (`moveTip`), the machine's thread ends or drops it | one STM transaction per change, with what it depends on: the keeping, the tip, the judgement of `blockTimed`. Only observation: no decision reads it |

1. `memberLoop` reads them, and clears what its turn sees to, in one STM
   transaction, so a signal that comes during a turn wakes the next. A
   member starts unwell and owing a turn, and is fit for turns only once
   the web server says so.

When the member takes a turn is a pure function,
`Haskoin.Store.Fleet.turn`:

- none while the store is not fit for turns;
- one at a new block;
- one every two seconds;
- one as soon as the store is fit again.

A store is **fit for turns** when three things hold
(`Haskoin.Store.Fleet.memberWell`):

1. it has heard its node's best block since it started;
2. its blocks are within the lag allowed of that block;
3. it is no more than `farthest` blocks (50) behind it, whatever lag is
   allowed. Further behind, a turn alone at the tip would make the fleet
   start its pool again.

A member is not fit until the web server's first check says otherwise.
Being fit is not the same as being well in the fleet: a store that fails
the check `fleet` (unwell) still takes its turns. `FleetSpec` replays any
sequence of blocks, health changes and timers through `turn`, and holds
that a fit store leaves nothing waiting. A turn puts no transaction. The
mirror does, as the node announces them, in batches (`memberPut`).

### The keeper of the pool

One store of the fleet holds the keeping of the pool and writes the
mirror of its node's mempool into it ([mempool-mirror.md](mempool-mirror.md)).
What the keeping is, the tenure that names each write, the fence that
checks it, the ballots and the lease are in [keeper.md](keeper.md). Here
is what runs at once, and the rule that makes each safe.

| State | Who writes it | Rule |
| --- | --- | --- |
| `fleet:tenure`, `fleet:tenure-ends`: the keeping | the store that takes, renews or gives it up | one decision, `hold`, in the turn step; it reads the ballots and recent blocks in the same step |
| `keeping`: the keeping as the store sees it | the machine's thread | one `TVar`; a timer of the lease's length lets it go if no turn renews it; a store that stops gives it up (`releaseLease`) |
| the pool in Redis | the keeper alone, one write at a time | each batch of `Haskoin.Store.Fleet.Pool.Write` is a native transaction of Redis that watches the tenure and the counter of versions (and the tip, for a batch that writes it); the move's own step names the tenure (`fenced`) |
| `pool:memo`: the folds that readers keep | any request, after its answer | kept only under the last change of its address ([fleet-mempool.md](fleet-mempool.md), "Folds kept for each change") |
| the version of the pool that a request reads | the request | pinned at its first read, inside the script that reads (`pool.pin`); reads of one request that run at once wait for the first, under one `MVar` |
| `fleet:says`: the keeper's status for `/health` | the keeper, under its tenure | one fenced decision, `say`, named by the tenure, so the status of a tenure that ran out is not read |
| `fleet:reorganisations`, `fleet:restored`, `fleet:refilled` | the move of the tip; the keeper, under its tenure | counted in the move's decision; restored by one fenced decision that never lowers them ([mempool-mirror.md](mempool-mirror.md#after-a-reorganisation)) |
| `fleet:next`: the keeper's next block | the keeper, under its tenure | one fenced decision, `propose`, in the turn step |
| `fleet:votes`: each store's ballot | each store, its own field | written in its turn step, in the same step as its report and the keeping |
| `awaiting`: requests that wait for the tip's block | each such request | counted while it waits, let go in a `bracket`, so an interrupted request lets it go too |
| `fleet:dsproofs`, `fleet:dsproof-tx`: the double-spend proofs (Bitcoin Cash Node) | the keeper alone | both keys replaced in one fenced decision, `prove` ([mempool-mirror.md](mempool-mirror.md#double-spend-proofs)) |

**Two keepers at once cannot write.** A keeper can stall past its lease
and go on, and may try to write once more before its timer ends the
keeping. Each write names the keeper's tenure, and the decision asks
Redis which tenure there is in the same step as its writes (`fenced`).
The old keeper's puts come back `False`, its withdrawals and its status
come back refused, and it hears at its next turn that it no longer keeps.
A store that takes the keeping again draws a new random word, so even its
own old tenure cannot write. The fence asks which tenure there is, not the
clock: a tenure that ran out and that no store took yet still writes,
which is harmless, since no other keeper writes meanwhile. A Redis that
lost its keys holds no tenure, and the next store to ask takes a new one.

## The web server

The web server answers each request in a thread of its own. What those
threads share:

| Protocol | Machine | Rule |
| --- | --- | --- |
| Admission: slots and line | `Haskoin.Store.Web.Admission` | one STM transaction per change, masked |
| Events: the log and each client's place | `Haskoin.Store.Web.Events` | append-only log; a client's start is taken before its filters |
| The health check that the web server runs by itself (`healthCheckLoop`) | `rerunOn` | runs again when what it reads changes (1) |
| When the newest transaction entered the pool (`newestTx`) | `feedEvents` | single writer (2) |
| Background loops | `supervised` | a loop that fails is logged and started again |

1. Before each check, `rerunOn` reads, in one STM transaction, what
   health depends on, except the clock: the count of best blocks
   published, the node's state, its best block, whether the mirror says
   the mempool is in sync, and whether the database takes writes. After
   the check it waits for any of these to differ, or for the moment at
   which the best block's age passes its limit (`ageDeadline`;
   [block-gaps.md](block-gaps.md) says what the limit is).
   A change during a check runs it again, none is lost, and nothing else
   wakes it. `/health` itself works out its answer when asked, from the
   store's own best block in RocksDB and then everything else that it
   reads, all in memory, in one STM transaction (`gatherHealth`).
2. The reader of the fleet's events writes it, at the time Redis gave the
   event. `/health` reads it for `age` of its check `mempool`.

## What still waits on a clock

Every other wait of a store is for an event: a block, a transaction, a
change of state in STM, a message of Redis or of the node. The owner's
rule is events, not timers: a wait that the program can replace by a
signal is one, and what remains on a clock is either Bitcoin Core's own
timing, with its values, or the bound of something that sends no signal.

| Wait | Where | Period | Why a clock |
| --- | --- | --- | --- |
| A call of the node's RPC | `rpcBatch`, `sendNode` | 30 s at most | Bitcoin Core's `-rpcservertimeout` |
| A node that is starting | `keepLinked`, `Start`, `Manager.Files`, `Manager.Node` | 1 s between tries | as `bitcoin-cli -rpcwait` |
| The member's turn | `memberLoop` | 2 s, and at each new block | the lease: a store that stops reporting is left behind |
| The keeping of the pool, as the store sees it | `leaseTurn` | at each turn; ends after a lease | the same lease |
| RocksDB's stalls | `Database.Stalls` | 5 s | RocksDB has no signal for them |
| GHC's figures for StatsD | `Runtime` | 1 s, only with StatsD | the period at which the client flushes |
| Prices | `price` | 90 s (`tickerRefresh`) | the ticker sends nothing |
| A loop of the web server that failed | `supervised` | 1 s after a failure | how soon to try again |
| One call of Redis | `memberTip`, startup | 2 to 6 s | a bound on one call, never a period |

The read of the fleet's events (`memberEvents`) and the subscriber of
Redis's announcements wait in Redis without end. What ends them when
Redis is gone is the end of their connection. A Redis that dies closes a
Unix socket, or a TCP connection whose machine lives. A peer that
vanished is found by TCP keepalive, which hedis, the Redis client
library, turns on for each of its connections, at the system's timing
("Haskoin.Store.Fleet.Redis", `fleetEventsAfter`). The end of either ends
the store: Redis is a hard dependency, and no loop of the store waits for
it to come back.

## Known limits, left as they are

- **Redis that fails over to a replica that lags** while the store's
  connections hold: the stores do not notice, and what was put since is
  gone from the pool. The pool gets what the node announces from then
  on, and what it lacks stays missing until the keeper next reads its
  node's mempool: at the next block on Bitcoin Cash Node, and on Bitcoin
  Core at the next reason for a reading
  ([mempool-mirror.md](mempool-mirror.md)). Run Redis without replicas
  that can be promoted behind.
- **The stream of events keeps 10,000 entries.** A listener further
  behind loses what was trimmed, without an error.
- **Transactions wait after a block**, while the move writes what leaves
  ahead and then cleans up. A move over a way that the keeper
  cannot read, or longer than 50 blocks, empties the pool (see
  [fleet-mempool.md](fleet-mempool.md#when-nobody-can-say-what-the-blocks-did),
  "When nobody can say what the blocks did"), and transactions wait
  until the keeper has read its node's mempool again.
- **The tip follows the keeper's node.** A keeper whose node is late
  holds the fleet back until every other store is two blocks past it,
  with at least as much work (rule 4 of
  [keeper.md, "The rules"](keeper.md#the-rules)); in a fleet of one, the
  tip is as late as its node.

## Checking a change

- **A change to a machine changes its spec.** Add the property that the
  change keeps.
- **A new piece of shared state** names its owner and its rule in the
  tables above.
- **A change to a Lua script** is tested against Redis (the
  `Haskoin.Store.Fleet.*` specs), and the model of the fleet changes
  with it.
- **A change to a decision of the pool** is tested against the model of
  the fleet (`RedisSpec`).
- **A new key of the pool** goes in `Haskoin.Store.Fleet.Pool.Layout`,
  in `held` of the keys of `Haskoin.Store.Fleet.Pool.Decide`, so that an
  emptying deletes it, and in the clean-up (`cleanUp` of
  `Haskoin.Store.Fleet.Pool.Write`). A write of it adds and overwrites
  nothing that a published version can see.
- **A new key** is named in its record of
  keys, with its kind. A decision imports
  `Haskoin.Store.Fleet.Atomic.Keys`, never the writes of
  `Haskoin.Store.Fleet.Atomic`.
