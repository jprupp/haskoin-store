# Concurrency in haskoin-store

What runs at the same time in a store and across a fleet, who may change
what, and why no order of events breaks it. It ends with the known
limits, what to check when you change something, and the designs that
were rejected.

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
script would take one. And the longest change, a move of the tip, has to
be given the right to go first (the floor, below): new transactions wait
meanwhile.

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
| **area** | A set of keys that is emptied all at once, such as every entry of the cache. |
| **index of an area** | A set in Redis that names every key of an area that exists, so that emptying needs no search. |
| **keeper** | The one store that writes the pool and moves the tip ([keeper.md](keeper.md)). |
| **tenure** | The keeper's hold on the keeping, which every one of its writes names. The code calls it the lease of the pool. |
| **fence** | The check, in the step of each write of the keeper, that its tenure is still the one in Redis. |
| **lease** | A store's claim that it is running, renewed at every turn for ten seconds. A store whose lease runs is **live**. |
| **report** | What a store tells Redis at every turn: its **recent blocks** (the newest blocks of its chain that it can answer from, `fleet:recent`) and its ballot. |
| **ballot** | A store's vote on the keeper's next block, with that block and the height and work of the store's own newest block. The ballots decide whether the keeper keeps the keeping ([keeper.md](keeper.md#the-rules)). |
| **next block** | The block that the keeper says it will move the tip to (`fleet:next`). |
| **the keeper's block** | The keeper's own newest block, while its lease runs (`keeperTarget`, `keeperBlock`). The tip moves only there. |
| **move** | Taking the tip to the keeper's block, with the pool and the cache (`moveTip`). The store that does it, always the keeper, is the **mover** in what concerns the cache. |
| **the way** | The blocks between the old tip and the new one, and what they did. |
| **token** | A random number that a mover picks for one move. |
| **piece** | A part of what a move writes to the cache before the tip moves. |
| **the floor** | The right of the mover to go first (the keys `fx:moving` and `fx:beat`). |
| **beat** | The time that the mover writes every two seconds, to say that it is still at its move. |
| **gives way** | What a decision does when it has to wait: it writes nothing. |
| **put** | The keeper writes transactions of its node's mempool into the pool, with nothing judged. |
| **withdrawal** | Removing a transaction from the pool with all that spends from it. |
| **one write at a time** | The keeper makes its puts, withdrawals and moves of the tip one after the other, under one lock (`memberWriting` of `Haskoin.Store.Fleet.Member`). |
| **version of the pool** | A number that each write of the pool raises; a request reads the pool at one version. |
| **build**, **drop**, **eviction** | Writing the entry of an xpub into the cache; deleting one; deleting those of lowest priority. |
| **member** | The part of a store that takes its turns in the fleet (`Haskoin.Store.Fleet.Member`). |
| **fit for turns** | A store whose own blocks are healthy enough for it to take turns at all (`memberWell`, below). |
| **unwell** | A store that fails the check `fleet` of `/health` ([keeper.md](keeper.md#words-used-here)). |

### Words of the trade

These are terms of Haskell, of Redis or of testing. The page uses each in
the sense below.

| Term | In plain words |
| --- | --- |
| **STM** | Software transactional memory: a way for threads of one program to share variables. A block of reads and writes of such variables runs as one whole; if another thread changed a variable that it read, it runs again. A thread can also wait in STM until a variable changes, with no polling. |
| **TVar** | A variable that STM reads and writes. |
| **MVar** | A box that holds a value or is empty. A thread that takes it while it is empty waits; used as a lock. |
| **IORef** | A plain mutable variable; `atomicModifyIORef'` changes it in one indivisible step. |
| **monad** | In Haskell, the kind of computation a function may do. A function that "runs in any monad" can only use what it is given: here, ask Redis and list writes. |
| **QuickCheck**, **property** | A property is a statement that a test checks on hundreds or thousands of random cases; QuickCheck is the tool that draws them. |
| **Lua script** | A small program that Redis runs from start to end without running any other command meanwhile. |
| **native transaction of Redis** | `WATCH`, then `MULTI` and `EXEC`: Redis carries out a batch of commands only if none of the watched keys changed since `WATCH`. |
| **Valkey** | A free copy of Redis, which the tests run in a container. |
| **invariant** | A statement that is true in every state the system can reach. |
| **pin** | A request fixes the version of the pool that it reads at its first read, and every later read of the request names that version. |
| **fold** | A running total worked out over many transactions, such as what the pool holds at one busy address, kept so that it need not be added up again. |
| **bracket** | A Haskell function that runs a clean-up however the code between ends, by an error too. |
| **masked** | Run so that no other thread can interrupt it with an exception. |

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
what it depends on (the tip, the keeper's block, the token of a move),
and answers `raced` if that changed: like a refused decision, it then
changes nothing. For the pool, the cache and the keeping, the step is a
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
Redis the tip, the pool, the leases and reports, the cache and the
events. All of it is written only in single steps, and each step reads
again what it depends on.

| What is written | By what |
| --- | --- |
| the pool, its events, and the move of the tip with the pool | the decisions of `Haskoin.Store.Fleet.Pool.Decide` |
| the reports, the ballots and the keeping | the turn step, a decision of `Haskoin.Store.Fleet.Pool.Decide` (`turn`) |
| the cache | the decisions of `Haskoin.Store.Fleet.XPub.Decide` |
| only the note that an entry of the cache was used | the reads of the pool and of the cache, which are Lua scripts |

The model of the fleet is at the top of `RedisSpec` (which block the
stores agree on, from `Haskoin.Store.Fleet`, and leases). `RedisSpec`
runs the reports and the move of the tip in Redis against it, step by
step. The decisions of the pool are tested in `DecideSpec`, in the model
of Redis and in a Valkey.

### Decisions in one step

**The problem.** A change to the pool or to the cache depends on what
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

**What it rests on**, and how each part is known:

| Part | How it is known |
| --- | --- |
| A decision does nothing but ask and write | by its type: it is run as `forall m. Monad m => Atomic m a` |
| The script compares before it writes, and decides nothing | by reading it: a hundred lines, with no rule of the fleet in them |
| A decision sees its own writes as the model of Redis says them (`replay`) | by construction and sampled (1) |
| The rest of what a decision sees of its own writes | checked against the model after every two of 26 writes, on an empty and a full Redis, and against a Valkey after each write; sampled on ten random cases of each (2) |
| The model of Redis says what Redis says | tested against a Valkey: any writes, then every question |
| A decision whose answers changed writes nothing | tested against a Valkey, with a set and a hash of 200 members in whatever order Redis lists them |
| No change is lost when many decide at once | tested: eight threads, four hundred additions to one number |
| A decision has one clock, that of Redis when it was first asked | tested in the model of Redis (3) |
| A decision of any size is carried out | tested against a Valkey: 280,000 writes (4) |
| The writes that are sent do what all the writes do | sampled and tested (5) |
| An emptying deletes every key of the pool and of the cache, and walks no key space | by construction, and tested: see "The index of an area" |
| No write fails in Redis for the kind of its key | by type (6) |

1. What a write does to one cell is written once, in
   `Haskoin.Store.Fleet.Atomic.Cells`, and both the model and the
   decision use it. The properties of
   `Haskoin.Store.Fleet.Atomic.CellsSpec` sample it over random keys,
   marks and lists of writes of every kind: the cell of a key in the
   model after the writes is the answer that the decision works out from
   the cell before. They do not look into the arithmetic of `INCRBY`.
   For all the fields of a hash and all the members of a set, the
   decision changes its answer by the function that changes the model.
2. The names of the fields of a hash, a range and a count of a sorted
   set, whether a key is there, and that a write goes to the map of its
   own kind. Where a decision cannot tell, it stops with an error and
   guesses nothing.
3. Redis is asked three times, with a clock ten seconds later each time,
   and the decision reads the first. The test fails with a clock for each
   time. Why one clock: "One clock", below.
4. That is more words than Redis takes as arguments of one command
   (1,048,576). Questions and writes go a thousand to an argument,
   packed, and the script unpacks one argument at a time.
5. Writes that a later delete undoes are not sent (`tidy`): checked in
   the model of Redis on every list of up to three of 26 writes (each kind
   of write on each kind of key, at the edges of its values, and a wipe of
   each area), on an empty and a full Redis, and sampled on ten random
   lists. The rest become commands with many members: tested against a
   Valkey after each write and each two writes of one key, and on ten
   random lists of writes.
6. A key has its kind in its type (`Haskoin.Store.Fleet.Atomic.Keys`),
   given once where the key is named, and each write takes keys of one
   kind. A hash written to a set, or an addition to what is no number,
   does not compile; three such writes were tried. The decisions of the
   pool and of the cache import that module, and not the writes without
   kinds. A key that both write is named once: the cache takes it from
   the record of the pool.

No row is proved. They are by type, by reading, sampled or tested. So a
fault can only be in a pure function, where it is an exception before
any write, never in the middle of a script.

**What it costs.** Two calls to Redis where one script would make one: a
build of an xpub with 20 addresses and 300 rows takes 2 calls and about
1.5 milliseconds of Redis, against 1 call and 1.0 milliseconds for a
script. A decision takes more than one pass, to learn what it asks. So
Redis is asked in a few calls, and not once for each question.

**One clock.** A decision judges time by one clock, read at its start.
Say the clock were read again at each call to Redis. A move that took
ten seconds to decide would then judge the ten-second lease of its own
store ten seconds late: it would find no store live and give up, at
every turn. An early clock is safe for what stays true: a lease that had
run out has run out, and one that had not is what a script that ran at
the start would have found.

**One change to the cache.** A move whose store wrote nothing for ten
seconds is ended by whichever decision comes across it. A read does not
end it: to a read, an entry that the pieces of such a move wrote to is a
miss, and the build that follows the miss ends the move.

**Two fleets on one Redis.** The keys of a fleet start with
`hs3:NETWORK:` (`cachePrefix` of `Haskoin.Store.Manager.Fleet`). Stores
whose keys start otherwise are another fleet on the same Redis.

### The index of an area: emptying without a walk

**The problem.** The move of the tip that empties the cache of extended
public keys deletes every key of it: one for each entry. It does not
know them. It must not ask Redis for them with `KEYS`, which goes through
every key of the server, inside the script, with every client of that
Redis waiting. The Redis may be one that other programs use.

**The index.** Each such set of keys is an *area* (`Area` of
`Haskoin.Store.Fleet.Atomic`): today only the cache (`cacheArea`). It has
an *index*: a set, under `hs3:NETWORK:areas:fx:`, of the names of the
keys of the area that exist. The script keeps it, and nothing else reads
it. The pool needs none: it lies in a few keys of fixed names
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
compares each index with the keys of the model, and the reads of
`DecideSpec` compare the indexes with the keys that Redis has after every
step (`indexed`).

**What it costs.** For each command of a merged list of writes to a key
of an area: one call more (`SADD`, or `EXISTS`) and, for a key that is
gone, one more (`SREM`). The commands to one key that follow each other
are one command, so the extra calls are one for each key and kind of
write, not for each field. A wipe costs one `SSCAN` and one `DEL` for each
thousand keys of the area, and one `DEL` of the index: its cost depends
on the keys of the area and on nothing else in Redis. An index holds the
name of each key of its area, so it adds about the size of the names of
the keys to the memory of the cache. A Redis that holds keys that a store
of 2.2.0 wrote is not migrated: those keys are in no index, and a wipe
leaves them.

### The floor: a long decision gets its turn

**The problem.** A decision is carried out only if nothing that it read
has changed. That makes it right, and does not make it happen. A short
decision is refused now and then, and is made again. A long one, which
reads much, can be refused every time by short ones that each change an
answer or two.

The long decision is the move of the tip. It reads what the cache holds
at the addresses of its blocks, while other stores build entries of the
cache. A move refused at every try leaves the fleet answering from the
block before, while each store's health, which looks at its database,
says that all is well. The floor gives the move its turn. The pool is
not part of the problem: only the keeper writes it, one write at a time,
and its part of the move is written ahead of the readers, outside the
decision ([fleet-mempool.md, "When the tip moves"](fleet-mempool.md#when-the-tip-moves)).

**The rule.** The mover has the floor
(`Haskoin.Store.Fleet.XPub.Decide.begin`):

1. The mover writes its token to `fx:moving`, and the time beside it, to
   `fx:beat`.
2. It writes the time again every two seconds, for as long as it works at
   the move (`beat`, from `moveTip`).
3. The builders of the cache give way while that time is less than ten
   seconds old (`Haskoin.Store.Fleet.Pool.Decide.floorHeld`, asked by
   `Haskoin.Store.Fleet.XPub.Decide`). The pool has no other writer than
   the keeper, which makes one write at a time.

| Decision | While another store has the floor |
| --- | --- |
| a put or a withdrawal | never comes: the keeper that moves makes them after its move, one write at a time |
| a build of an entry of the cache | is busy (`Busy`), and waits for the move to end |
| a drop, an eviction | leaves the entries; whoever asked finds them there |
| the emptying of a cache that a store of 2.2.0 wrote, whose entries have no size (`sized`) | does not happen; the next store to start empties it |
| another move of the tip | does not begin |

Each of those reads `fx:moving`. So one that was decided before the
floor was taken, and would be carried out after, is refused by the
script and decided again. From the moment the token is written, nothing
but the mover changes what the move reads.

Two things still write under a floor, and the move does not read them in
a way that they change:

- A store renews its lease at every turn. The move asks which leases
  still run, and not when each runs out (`HAbove`), so a renewal gives
  the same answer.
- A read of the cache notes that an xpub was used, in a list that the
  move does not read.

**The floor lasts as long as the move**, and not ten seconds from when
it was taken: a move may take more than ten seconds to decide. So the
beat is a key of its own, written from a thread of its own:

- **The move reads the token and never the beat.** So a beat changes no
  answer of the move: the store cannot race itself. Were the beat in the
  key of the token, each beat would change an answer of the move, and the
  mover's own beats would have its move refused.
- **The decisions of the mover** (`piece`, `abort`, `advance`) **ask
  only whether the token is theirs.** A move is its store's until
  another decision ends it, which takes the token away.
- **Everyone else reads both**, and ends a move whose store wrote no
  beat for ten seconds. A store that stops loses the floor ten seconds
  later.

**What a store says of its moves.** A move that is not over in ten
minutes has gone wrong, and its store stops the beat. A store whose move
is refused five turns in a row says so in its log, as a warning, with
how long the last took and which answer had changed. One whose move took
a second or more says how long, since transactions wait meanwhile. Both
say where the time went: the blocks read from the database, the cache
read and written, the decision with how much of it was calls to Redis,
the call that carries it out, and how long the garbage collector ran
meanwhile. What would shorten a move depends on which of those is long,
and that is measured on the server, not guessed.

**The cost grows with the block, not with its square.** A decision sees
its own writes. For a question about one cell it goes only through the
writes to that cell (`writesTo` of `Haskoin.Store.Fleet.Atomic`, sampled
by the properties of `CellsSpec`). Going through every write to the key
would grow with the square of the block.

The pool's part of the move is not a decision at all: it is written
ahead, in batches of a few milliseconds each
([fleet-mempool.md, "In one step"](fleet-mempool.md#in-one-step)).

How this is known:

| Claim | How it is known |
| --- | --- |
| While its store keeps the beat, no other decision changes an answer that the move depends on, however long that lasts; neither does the beat | checked over every run of up to four decisions of the others, and one of thirty (1) |
| A move carried out twelve seconds after it was decided is carried out, with leases of ten seconds | tested against a Valkey (2) |
| A move takes out of the pool what its block confirms, and what spends what it spends, and keeps the children of what it confirms | tested against a Valkey (3) |
| A move over a full block is carried out at its first try while others write | tested against a Valkey (4) |
| The fleet only moves forward: no request that began after the fleet agreed on a state is answered from an older one | checked and tested: [one-fleet.md, "The fleet only moves forward"](one-fleet.md#the-fleet-only-moves-forward) |
| One store writes at a time; no run of the stores is stuck, or changes the keeping for ever; a stuck or forked keeper is replaced | checked, sampled and tested (5) |
| A request at a tip whose block its store has not imported waits for the import, and the others wait in line | tested against a Valkey (6) |
| A store answers from each new block while its node never stops taking transactions | tested against Bitcoin Core (7) |

1. In the model of Redis: a pool, a move decided, then any mix of builds,
   drops, evictions, another move of the cache begun, written and given
   up, and a lease renewed. There is no put or withdrawal: the keeper
   makes none during its move. Each comes seven seconds after the one
   before, with a beat a second before it. Every answer of the move is
   the same after them. With the floor taken and no beat after, the same
   check fails, and it fails without the floor: both are checked too.
2. A move over a block of 200 transactions of the pool, with builds of
   the xpub cache at their addresses every 5 ms and a beat every two
   seconds. With no beat the same move is refused, which is tested too.
3. For 40 transactions and for 400, a quarter with children in the pool
   and ten in conflict with the block, each with a child (`DecideSpec`,
   "takes out of the pool what a block confirms").
4. A move that takes 800 transactions out of the pool, with another
   store's reports and builds at their addresses every 5 ms. It fails if
   nobody gives way, and if the move depends on when a lease runs out.
5. Checked over every order of the stores' steps in small worlds, and
   sampled in 300 runs at random (`Haskoin.Store.Fleet.KeepingSpec`:
   [keeper.md, "What was checked, and how far"](keeper.md#what-was-checked-and-how-far)).
   Tested against a Valkey (`Haskoin.Store.Fleet.RedisSpec`): a tie keeps
   the keeper, two stores in conflict step it down, and every other store
   two blocks past steps it down, while one a block ahead does not.
6. `Haskoin.Store.Fleet.CacheSpec`: the request waits, `memberAwaiting`
   is true, the import ends both, and the store then answers from the
   tip.
7. Against Bitcoin Core in Podman (`Haskoin.Store.MempoolSpec`): the
   floor is the fleet's, the same on both nodes. A block that confirms 2,400
   transactions of the pool while about sixty a second keep coming. It
   fails without the floor.

Not known:

- **That the keeping changes once when a store takes it in the moment
  between another store's node moving and that store's report of it.**
  The model has each store report as its node moves, as its member does
  at a new best block. In that moment, the store that took the keeping
  may have to step down once the report lands.
- **That a move always wins within a bound** when the keeper's own report
  changes while the move is decided, as when its store takes blocks back
  over a reorganisation. That changes the keeper's block, and so, rightly,
  has the move decided again. The other stores' reports do not enter the
  move.
- **That the member keeps the beat while it works** is tested only where
  a move takes about a second (`Haskoin.Store.MempoolSpec`). In the test
  of the long move, the test writes the beat.
- **How long a move takes on a server** is not measured here. The tests
  run without optimisation.

### What the fleet relies on

Each of these invariants is true in every state that the fleet reaches.

| | Invariant | Why it holds, in short |
| --- | --- | --- |
| I1 | The tip, the pool and the cache's tip change only together | one decision, `advance`, carried out in one step |
| I2 | The pool holds no transaction that a node would refuse for its inputs | see below |
| I3 | The tip moves only to the keeper's newest block, while its lease runs; a store that lacks that block holds its requests until it has imported it | `advance` reads both in its step; see below |
| I4 | Only the keeper moves the tip | the fence, in the step of the move; see below |
| I5 | A store keeps a view of the tip while it is live | see below |
| I6 | The count of bytes of the cache (`fx:bytes`) is the sum of the sizes of its entries | changed in the same step as each entry; see below |
| I7 | A record that an xpub is too large (`fx:refused`) refuses a request only on a miss, and only on a store whose bound it is over | see below |

- **I2** in full: each input of a transaction of the pool spends an
  output of the pool, or one unspent at the tip; an output has one
  spender; every unconfirmed parent of a transaction of the pool is in
  the pool. Why: the keeper's node checked the transaction. The keeper
  puts a transaction only once it found each output that it spends in
  its view at the tip or in the pool. No move comes between that read and
  the put: the keeper makes one write at a time, the move's tip is noted
  before its write ends, and the batch of the put is fenced by the tip
  that it was planned at. Without that fence, a put planned before a
  move could land after it, and let in a transaction whose input the new
  block has just spent. A put of a transaction that spends what another
  spends withdraws that one in the same step.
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
- **I6**: every decision that changes an entry's size changes the count
  by as much, in the same step (`build`, `piece`, `dropped` of
  `Haskoin.Store.Fleet.XPub.Decide`), and a wipe of the cache deletes
  both. `CacheBytesSpec` samples it, in the model of Redis and in a
  Valkey.
- **I7**: a read gives the record only with a miss, and each store
  compares it with its own bound (`fleetSession`). A build that adds
  addresses deletes it in its step, and so do a drop and a wipe
  (`refuse`, `build`, `drop` of `Haskoin.Store.Fleet.XPub.Decide`).
  `CacheBytesSpec` tests it, in the model of Redis and in a Valkey.

### The member's own state

| State | Who changes it | Rule |
| --- | --- | --- |
| `views`, with `recent`, `reported`, `tip` | the member and the follower, which both let old views go | one STM transaction per change (`keepViews`) |
| `built`, announcements of builds | the listener, and the requests that wait | one STM transaction per change |
| `cleared`, the count of announcements that a move ended (`fleet:cleared`) | the listener, which only adds one | read before a look, waited on after it (1) |
| `healthy`, `owed`, `newBest`: what wakes the member | set by the web server's health check (`setHealthy`) and the importer (`noteBest`); cleared by the member | read and cleared in one STM transaction (2) |
| `started`, the start of the time of the pool after a block (`BlockStart`) | the importer starts it (`noteBest`), the keeper's move marks it (`moveTip`), the machine's thread ends or drops it | one STM transaction per change, with what it depends on: the keeping, the tip, the judgement of `blockTimed`. Only observation: no decision reads it |

An xpub is in `built` only while a request waits for it.

1. A build held back by a move (`Busy`), and a read of a marked entry,
   read the count before they look, and wait for it to grow after, for
   five and two seconds at most. An announcement that comes between the
   look and the wait ends the wait at once. One that is lost costs the
   wait, never the answer: they look again at its end.
2. `memberLoop` reads them, and clears what its turn sees to, in one STM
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
This figure shows who writes each key of the keeping, and in which step.
A plain arrow is a write; a dotted one is a read. Each store writes only
its own field of `fleet:votes`, `fleet:recent` and `fleet:lease`, so no
two stores write the same field, and its turn step reads every store's
fields to decide the keeping.

```mermaid
flowchart LR
    subgraph EveryStore["every store, in its turn step"]
        T[turn]
    end
    subgraph Keeper["the keeper only, fenced by its tenure"]
        P[propose]
        S[say]
        PR[prove]
        A[advance: the move]
        W[batches of Pool.Write]
    end
    T -->|its own field| votes[(fleet:votes)]
    T -->|its own field| recent[(fleet:recent)]
    votes -.->|all read by hold, same step| T
    recent -.->|all read by hold, same step| T
    T -->|its own field| lease[(fleet:lease)]
    T -->|take, renew, give up| tenure[(fleet:tenure, fleet:tenure-ends)]
    T --> P
    P --> next[(fleet:next)]
    S --> says[(fleet:says, fleet:restored, fleet:refilled)]
    PR --> proofs[(fleet:dsproofs, fleet:dsproof-tx)]
    A --> tip[(fleet:tip and the published pool)]
    W --> pool[(the pool, ahead of readers)]
```

The table says what runs at once, and why it holds. A note under the
table explains each row whose rule needs more than a phrase.

| State | Who writes it | Rule |
| --- | --- | --- |
| `fleet:tenure`, `fleet:tenure-ends`: the keeping | the store that takes, renews or gives it up | one decision, `hold`, in the turn step (1) |
| `keeping`: the keeping as the store sees it | the machine's thread | one `TVar`; a timer lets it go (2) |
| the pool in Redis | the keeper alone, one write at a time | each batch fenced by the tenure and the version (3) |
| `pool:memo`: the folds that readers keep | any request, after its answer | kept only under the last change of its address (4) |
| the version of the pool that a request reads | the request | pinned at its first read (5) |
| `fleet:says`: the keeper's status for `/health` | the keeper, under its tenure | one fenced decision, `say` (6) |
| `fleet:reorganisations`, `fleet:restored`, `fleet:refilled`: what a reorganisation or a restart left the pool short of | the move of the tip; the keeper, under its tenure | counted in the move's decision, `advance`; restored by one fenced decision that never lowers them, `sayRestored` (6) |
| `fleet:next`: the keeper's next block | the keeper, under its tenure | one fenced decision, `propose`, in the turn step (7) |
| `fleet:votes`: each store's ballot | each store, its own field | written in its turn step (8) |
| `awaiting`: requests that wait for the tip's block | each such request | counted while it waits, let go in a `bracket` (9) |
| `fleet:dsproofs`, `fleet:dsproof-tx`: the double-spend proofs (Bitcoin Cash Node) | the keeper alone | both keys replaced in one fenced decision, `prove` (10) |

1. **The keeping.** `hold` of `Haskoin.Store.Fleet.Pool.Decide` is a
   part of the store's turn step (`turn`). It reads the ballots
   (`fleet:votes`) and the recent blocks (`fleet:recent`) in the same
   step, so it judges them as they are when it is carried out. It says
   what it did: `TakenAnew`, `Renewed`, `SteppedDown`, `Declined` or
   `NotHeld`. Who may take the keeping, and when the keeper steps down,
   are the rules of [keeper.md](keeper.md#the-rules). A new tenure is the
   one event of a change of keeper: `keepingBegins` of
   `Haskoin.Store.Fleet.Member` runs once for it.
2. **The keeping as the store sees it.** The `TVar` holds the store's
   tenure, if it keeps. It is set at each turn of the member that takes
   or renews the keeping. A timer, of the length of the lease that the
   store last renewed, lets it go if no turn renews it, since another
   store may keep by then. A store that stops gives the keeping up once
   its mirror's threads have stopped (`releaseLease`): one decision
   deletes the tenure, only if it is still the store's. So the pool does
   not stand still for ten seconds when a keeper stops. The release waits
   for Redis for one lease at most, so that a store stops in bounded time
   when its Redis froze; past that, the tenure has run out anyway.
3. **The pool.** The keeper writes the pool only with `poolPut`,
   `poolWithdraw` and the move of the tip (`fleetCommitTelling`), under
   its write lock (`memberWriting`). Each batch of
   `Haskoin.Store.Fleet.Pool.Write` is a native transaction of Redis that
   watches the tenure and the counter of versions; a batch that writes
   the fleet tip too watches that as well. Redis carries it out only if
   none changed and the tip is the one that the put was planned at
   (the code calls this check of the tenure, the versions and the tip
   `Fence`, a wider check than the fence of the tenure alone). The
   move's own step (`advance`) names the tenure as every
   decision does (`fenced`). That is the only check of a write. A put
   that the store no longer keeps for comes back `False`, and the
   machine hears `NotTaken`.
4. **The folds.** A fold is kept under two versions: that of the last
   change of its address or category, and that at which the reader's tip
   began. A script keeps it only if that change is still the last in
   `pool:changed`, which the keeper's published batches write. A reader
   uses a fold only under the last change at or below its own version,
   and the start of its own tip
   ([fleet-mempool.md](fleet-mempool.md), "Folds kept for each change").
5. **The version a request reads.** The request's first read takes the
   published version, with the tip, inside the script that reads
   (`pool.pin`). Its later reads name that version (`Pin` of
   `Haskoin.Store.Fleet.Redis`). Reads of one request that run at once
   wait for the first to take the version, under one `MVar`, so they all
   read one version. What the keeper writes after is above that version,
   and what left below it stays until no request may read it (three
   tips).
6. **The keeper's status.** It is one field of a hash, named by the
   tenure, written whole. The stores that do not keep read the field of
   the tenure that runs (`keeperSaid`). So the status of a keeper whose
   tenure ran out is not read, and a pool that no store keeps reads as
   not in sync. The status also says whether the machine fills the pool
   again (`refilling`), a fact for `/health` that nothing waits for.
   Each move of the tip that abandons blocks counts itself
   (`fleet:reorganisations`) in the decision that takes transactions out
   of the pool. The keeper notes the count before it asks its node for a
   whole reading, and writes it as restored (`fleet:restored`) once that
   reading is taken in and the machine is in sync, before it shows that
   it is in sync: fenced, and never lower, so a keeper whose tenure ran
   out writes nothing and two keepers' words cannot undo each other. The
   count of restarts goes the same way into `fleet:refilled`. A keeper
   that takes the keeping anew drops the counts it noted before, which
   may be those of a Redis that lost its data. Every store reads the four
   counts in one `MGET` when `/health` answers, so a store that did not
   take a turn since the move still says that the pool is short;
   `restoring` and part of `rebuilding` come from them. Nothing waits for
   them. The proof is in
   [mempool-mirror.md](mempool-mirror.md#after-a-reorganisation).
7. **The next block.** It is written at each turn of the keeper, in the
   turn step that takes or renews the keeping. A store that takes the
   keeping anew deletes the last keeper's block first, so that a new
   keeper's block is never mixed with an old one's. Otherwise it is kept,
   even when the keeper gives up the keeping (rule 8 of
   [keeper.md, "The rules"](keeper.md#the-rules)).
8. **The ballots.** The ballots are what the rules of the keeping count:
   whether the keeper must step down, and whether a store may take the
   keeping ([keeper.md](keeper.md#the-rules)).
   - *Who writes.* Each store writes only its own field, in its turn
     step, in the same step as its report and the keeping. So a ballot
     and the keeping it affects are judged at one moment.
   - *What the field holds.* The time the ballot runs out, one lease
     after the report on the clock of Redis; then the ballot itself: the
     next block, the store's vote on it, and the height and work of the
     store's newest block.
   - *When it goes.* A ballot that ran out is deleted by the next report
     of any store. Without that, a store that died would go on voting.
     The recent blocks (`fleet:recent`) are deleted only when their store
     has neither a lease nor a ballot.
   - *Every report is taken*, whatever the store has imported, so every
     live store is counted. Refusing the reports of stores that lack the
     tip's block left a fleet stuck for ever
     ([keeper.md, "Designs that were rejected"](keeper.md#designs-that-were-rejected)).
   - *How the vote is worked out.* Whether the store's own chain has the
     next block takes a read of its database, which cannot happen inside
     a step of Redis. So the store reads it just before the step, for the
     next block it saw then (`memberTurn` of
     `Haskoin.Store.Fleet.Member`). If another store changed the next
     block in between, the step works the vote out from the store's
     recent blocks instead.
9. **Requests that wait.** `memberAwaitTip` counts itself in `awaiting`
   while it waits. It waits in STM for the view of the block, a change of
   the member's tip, or the store becoming unwell (it then answers 503).
   The count is let go in a `bracket`, so an interrupted request lets it
   go too.
10. **The proofs.** Each time it reads the node's proofs, the keeper
    deletes the two keys and writes them again, whole, in one fenced
    decision. A reader sees the old set or the new, never half of each.

**Two keepers at once cannot write.** A keeper can stall past its lease
and go on. Its timer is an event of its own thread, so it ends the
keeping only when that thread runs again, and it may try to write once
more before. So each write of the keeper names its **tenure**: the
store's name and a random word drawn when it took the keeping. Each write
is **fenced**: the decision asks Redis which tenure there is, in the same
step as its writes (`fenced`), and writes nothing when it is not the one
it names ([keeper.md, "Words used here"](keeper.md#words-used-here)).

- The old keeper's puts come back `False`, its withdrawals and its status
  come back refused, and it hears at its next turn that it no longer
  keeps.
- A store that takes the keeping again after it lost it draws a new word,
  so even its own old tenure cannot write.
- The fence asks only which tenure there is, not the clock. A tenure that
  ran out, and that no store took yet, still writes. That is harmless,
  since no other keeper writes meanwhile.

A tenure given up by a store that stops is the same case, sooner: a write
of its mirror that was still on its way to Redis when its threads stopped
finds no tenure, or the next keeper's, and writes nothing.

A Redis that lost its keys, or that came back from an older copy, either
holds no tenure, and the next store to ask takes a new one, or holds an
old one that no running store names, which writes nothing and runs out.

### The move of the tip and the pool

A move first writes, ahead of the readers, what leaves the pool. Then, in
the step that moves the tip, it publishes the version at which those
transactions have left: what its blocks confirmed or made invalid, with
all that spends from what they made invalid
([fleet-mempool.md](fleet-mempool.md), "In one step"). So there is no
moment at which the tip is at a block and the published pool still has
what the block took out. There is nothing to own between the two either:
the step is the keeper's, under its tenure, one write at a time with its
puts and withdrawals. A request reads the pool at the version published
with its tip, so it never mixes the pool of one block with the chain of
another.

### A move over a reorganisation

A move of the tip over abandoned blocks is one step like any other. What
spends from the transactions of those blocks, and is not confirmed by
the new ones, is written ahead with the rest of what leaves, and
published with the tip. Nothing else is owned for it.

## The web server

The web server answers each request in a thread of its own. What those
threads share:

| Protocol | Machine | Rule |
| --- | --- | --- |
| The xpub indexer: jobs, queue, waiters | `Haskoin.Store.XPub.Indexer`, one `queue` TVar | one STM transaction per change (1) |
| Admission: slots and line | `Haskoin.Store.Web.Admission` | one STM transaction per change, masked |
| Events: the log and each client's place | `Haskoin.Store.Web.Events` | append-only log; a client's start is taken before its filters |
| The health check that the web server runs by itself (`healthCheckLoop`) | `rerunOn` | runs again when what it reads changes (2) |
| When the newest transaction entered the pool (`newestTx`) | `feedEvents` | single writer (3) |
| Background loops | `supervised` | a loop that fails is logged and started again |

1. A reservation is undone if its request is interrupted. The sweeper
   waits in STM for a waiter, then sleeps to the earliest deadline, on an
   alarm that a request with an earlier deadline rings, before or during
   the sleep: no wake is lost (`Haskoin.Store.Alarm`). The renewer waits
   in STM for a held lock.
2. Before each check, `rerunOn` reads, in one STM transaction, what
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
3. The reader of the fleet's events writes it, at the time Redis gave the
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
| A move of the tip that the store makes | `moveTip`, its beats | 2 s, only during a move | the floor of the move |
| Another store's dibs on an xpub | `awaitOther` | 1 s, only while a request waits | a holder that died sends nothing |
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
- **A store that stops for more than ten seconds in the middle of a
  move**, as a machine that swaps can, loses the floor. Its move can be
  ended by another store, or refused. That costs time, never the state:
  the last decision of the move reads the token and every answer.
- **Transactions wait after a block**, while the move writes what leaves
  ahead and then cleans up: about half a second for a block of 4,000 on
  the bench, most of it the clean-up. A move over a way that the keeper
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
  the fleet (`RedisSpec`), and one to a decision of the cache against
  the stores that read it (`CacheSpec`).
- **A new key of the pool** goes in `Haskoin.Store.Fleet.Pool.Layout`,
  in `held` of the keys of `Haskoin.Store.Fleet.Pool.Decide`, so that an
  emptying deletes it, and in the clean-up (`cleanUp` of
  `Haskoin.Store.Fleet.Pool.Write`). A write of it adds and overwrites
  nothing that a published version can see.
- **A new key of the pool or of the cache** is named in its record of
  keys, with its kind. A decision imports
  `Haskoin.Store.Fleet.Atomic.Keys`, never the writes of
  `Haskoin.Store.Fleet.Atomic`.

## Designs that were rejected

- **One Lua script for each change of the pool**: Redis undoes nothing of
  a script that fails half way, and the rules had to be written a second
  time in Haskell for the tests.
- **Finding the keys of an area with `KEYS`**, as 2.2.0 did: it walks
  every key of the server, with every client of that Redis waiting.
- **A floor of ten seconds from when it was taken**: a move that took
  longer to decide lost it and was refused at every turn. The beat keeps
  it for as long as the move runs.
- **Reading the clock again at each call of a decision**: a move that
  took ten seconds judged its own lease ten seconds late, and gave up.
- **A move sent to Redis as one command**: a full block came to a
  million arguments, near the most that Redis takes. Questions and writes
  go a thousand to an argument.
