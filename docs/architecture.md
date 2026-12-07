# The architecture of haskoin-store

How the parts of a store fit together, where each piece of data lives, and
why it is built this way. It describes the code; it is not part of the
package. Each section points to the page that goes deeper.

## In short

A wallet asks "what is the balance of this address?" A Bitcoin node cannot
answer quickly: it keeps blocks, not an index of addresses. Haskoin Store
keeps that index, and answers over HTTP.

The store does as little as it can. It does not talk to the Bitcoin network
and it checks no rule of the chain. It follows one full node, Bitcoin Core
or Bitcoin Cash Node, which does both. From that node it takes three things:

1. **Its answers** over JSON-RPC (the node's command interface): which
   block is best, what is in the mempool (the transactions that the node
   has received and that are not in a block yet).
2. **Its news** over ZeroMQ (a messaging socket that the node publishes
   on): a new block, a transaction that entered or left the mempool.
3. **Its files**: the node's block files (`blk*.dat`, every block) and
   undo files (`rev*.dat`: for each block, the outputs that it spent, so
   that the node can take the block back), read where the node wrote
   them, and never written.

What the store builds lives in two places of its own; the node's files are
the third:

- an index of the whole chain in **RocksDB**, a key-value database that
  runs inside the store's process and keeps its data on the store's disk.
  RocksDB keeps its keys sorted by their bytes, and the whole layout
  below rests on that: to read a list, it jumps to the first key that
  starts the right way (a **seek**) and reads on in order (a **scan**);
- a mirror of the node's mempool in **Redis** (or Valkey, a compatible
  server), a key-value server in memory that several stores can share.

![The three storage layers](figures/storage-layers.svg)

## Words used here

The words that every page shares (store, node, fleet, keeper, the pool,
view, decision, turn) are in [README.md](README.md). This page adds:

| Word | What it means here |
| --- | --- |
| **block record, undo record** | One block as it sits in a `blk*.dat` file, and what the node writes beside it to take it back: the outputs that it spent, as they sit in a `rev*.dat` file. The store reads the undo record to take a block back too. |
| **column family** | One of the separate key spaces of a RocksDB database, each with its own settings. A family holds one kind of key, or a few related kinds. |
| **BlockRef**, **place** | The place of a transaction in the chain, in 9 bytes: one type byte, 4 bytes for the height of its block and 4 for its position in the block. Most keys name a transaction this way instead of by its 32-byte id. |
| **merge record** | A RocksDB write that says how a value changes ("add 5"), without reading it first. |
| **the node's best block**, **the store's tip**, **the fleet tip** | Three different blocks. The first is the newest block of the node's chain; the second is the newest block in this store's database; the third is the block that every store of a fleet answers from (below). |
| **turn** | What a store does every two seconds, and at once at a new block: tell Redis which blocks it has, and, if it is the keeper, move the fleet tip (`memberLoop` of `Fleet.Member`). |
| **xpub** | An extended public key: one key from which a wallet derives all its addresses. Requests about one ask about all its addresses at once. |
| **reorganisation** | The node switches to another chain: some of its newest blocks are dropped and others take their place. |
| **bootstrap** | Building an empty database straight from the node's files, in about an hour on Bitcoin, where importing every block would take days. |

### The colours of the figures

Every figure of this page draws a field of a key or a value in the same
colour for the same kind of thing. A dashed box has no fixed size.

| Colour | What it is |
| --- | --- |
| grey | the **kind byte** that starts every key of the database, and says which kind of key it is |
| dark blue | the **type byte** inside an address, which says which kind of address it is |
| light blue | the hash of an address |
| orange | a place in the chain (a BlockRef, or its height and position) |
| green | a hash: the id of a transaction or of a block |
| purple | a number: a count, an index, an offset, a height used as a number |
| yellow | an amount of satoshis (1 bitcoin is 100,000,000 satoshis) |
| red | an output script, the condition that spending an output must meet |
| brown | a token category (CashTokens, the tokens of Bitcoin Cash) |
| blue-grey | raw bytes: a block record, an undo record, a folder's path |

## The parts and how data flows

```mermaid
flowchart LR
  subgraph node["The node: bitcoind"]
    rpc["JSON-RPC"]
    zmq["ZeroMQ"]
    files[("blk and rev files")]
  end
  subgraph store["One store"]
    link["Node.Link"]
    follower["Follower"]
    importer["Logic, Writer"]
    mirror["Mirror"]
    member["Fleet.Member"]
    web["Web server"]
  end
  rocks[("RocksDB")]
  redis[("Redis or Valkey")]
  client(["Clients"])
  rpc <--> link
  zmq -- "hashblock, sequence, hashtx, hashds" --> link
  link -- "wake" --> follower
  link -- "heard" --> mirror
  files -- "read only" --> follower
  follower --> importer --> rocks
  mirror -- "puts, withdrawals" --> member
  member -- "decisions" --> redis
  rocks -- "view at the fleet tip" --> web
  redis -- "pool, xpub cache, tip" --> web
  web <--> client
```

The ZeroMQ topics are `hashblock` (a new best block), `sequence` (each
transaction that enters or leaves the mempool, in order, on Bitcoin Core),
and `hashtx` and `hashds` (a new transaction, a double-spend proof, on
Bitcoin Cash Node). On "wake", the follower looks at the node again; on
"heard", the link hands the message to the mirror.

The modules, in the order in which data passes through them:

| Part | Module | What it does |
| --- | --- | --- |
| The link | `Haskoin.Store.Node.Link` | Calls the node's RPC, subscribes to its ZeroMQ topics, and says whether both are up. |
| The follower | `Haskoin.Store.Follower`, `Haskoin.Store.Follow` | Decides, one step at a time, which block to take in or take back, so that the store ends on the node's best chain. |
| The watch | `Haskoin.Store.Node.Shared`, `Node.Watch` | Finds each block in the node's files by walking them, and knows which parts of those files are final: after a crash the node may write over the newest part. It watches the names and sizes of the files of the node's block index to see when the node flushed (wrote what it has to disk), and never reads that index. |
| The reader of the node's files | `Haskoin.Store.BlockFiles` | Opens the node's `blocks` folder for reading only, with its key, and reads a block or an undo record at its place, or walks a whole file. The follower, the requests, the watch and the bootstrap all read through it. |
| The import | `Haskoin.Store.Logic`, `Database.Writer` | Turns one block into one atomic RocksDB write: every index at once, or nothing. |
| The mirror | `Haskoin.Store.Mirror`, `Mirror.Run`, `Mirror.Node` | Keeps the pool in Redis equal to the node's mempool, from what ZeroMQ says and what the RPC answers. Only the keeper runs it. |
| The member | `Haskoin.Store.Fleet.Member` | The store as one of a fleet: it reports its blocks, moves the fleet tip, writes the pool and the cache of xpubs. |
| The web server | `Haskoin.Store.Web` | Answers requests from RocksDB, as it was at the fleet tip, with the pool on top. |
| The wiring | `Haskoin.Store.Manager` | Starts them all in order and stops them together. |

### A new block

When the node takes a block, it publishes `hashblock`. The follower wakes,
asks the node for its best chain, and imports what is missing:

```mermaid
sequenceDiagram
  participant N as Node
  participant F as Follower
  participant W as Watch of the files
  participant D as RocksDB
  participant M as Member
  participant R as Redis
  N->>F: hashblock (ZeroMQ)
  F->>N: getblockheader, getblockhash (RPC)
  F->>W: where is this block?
  W-->>F: file, offset, and its undo record
  F->>D: import: one batch with every index and the places
  F->>M: noteBest: take a view (a RocksDB snapshot)
  M->>R: turn: report my blocks
  M->>R: the keeper: move the fleet tip to its newest block
  Note over M,R: the same move publishes the pool without what the block confirmed
```

Why the store reads the node's files and not the block over RPC: a block
does not say what its inputs spend (their amounts and scripts), and every
index needs that. The undo record says it, and the node has written it
already. Over RPC the block would cross a socket as text, and a copy of
it would have to be kept. Why the store keeps no copy of the transactions:
the node keeps them already, and they are most of the size. A Bitcoin
store of 2.2.0, which kept a copy, had a database of 1,521 GiB, of which
895 GiB were transaction bytes (measured on 5 December 2026). More in
[shared-files.md](shared-files.md), [block-files.md](block-files.md) and
[block-import.md](block-import.md).

### A new transaction

Only one store of a fleet, the **keeper**, mirrors its node's mempool into
Redis. The keeper holds a **lease** in Redis: a key that names it, renewed
at each turn and valid for ten seconds. If the keeper dies, the lease runs
out and another store takes it. Every write of the keeper names its lease,
so a keeper that stalled cannot write over the next one. How the keeper is
chosen: [keeper.md](keeper.md).

```mermaid
flowchart LR
  zmq["ZeroMQ: sequence on Core, hashtx on Cash Node"] --> machine["Mirror: a pure machine"]
  machine -- "fetch these ids" --> worker["Mirror.Node: calls over the link's RPC"]
  worker -- "getrawmempool, getmempoolentry, getrawtransaction" --> node["Node"]
  node -- "transactions" --> worker --> machine
  machine -- "Add, Remove" --> member["Member: put, withdraw"]
  member -- "one native transaction of Redis for each batch" --> redis[("pool:* in Redis")]
```

The mirror is a **pure machine**: a function with no effects, which takes
one event (a message heard, an answer of the RPC) and gives back its new
state and what to do; `Mirror.Run` does it, and calls the node through
`Mirror.Node`, over the same RPC connection as the rest of the store. So
every case of the mirror is tested without a node or a Redis.

The mirror puts what one fetch brought, up to a thousand
transactions, in **batches** of 200: each batch is one round trip to
Redis to read what it needs and one native transaction of Redis to write,
under a new version of the pool that readers see at once
([fleet-mempool.md, "Getting in: the put"](fleet-mempool.md#getting-in-the-put)).
What that costs for a mempool of mainnet:
[mempool-mirror.md, "After a reorganisation"](mempool-mirror.md#after-a-reorganisation).

The mirror judges nothing: what the node took, the pool takes. The node is
its only memory. If the node loses a transaction in a crash, the pool
drops it the next time the mirror reads the node's mempool. Why a pure machine, and
what each node publishes: [mempool-mirror.md](mempool-mirror.md). How the
pool is laid out in Redis: [fleet-mempool.md](fleet-mempool.md).

### A request

```mermaid
flowchart TD
  req(["GET /address/X/balance"]) --> adm{"Admission: a slot free?"}
  adm -- "no" --> line{"room in the line?"}
  line -- "no" --> busy["429 Too Many Requests"]
  line -- "yes: wait for a slot" --> tip
  adm -- "yes" --> tip["read the fleet tip in Redis"]
  tip --> view{"no tip yet, or no view of it?"}
  view -- "yes: this store cannot answer" --> behind["503 behind-fleet"]
  view -- "it has one" --> chain["RocksDB at that block: balance row"]
  chain --> pool["the pool in Redis: what the mempool adds"]
  pool --> answer(["one answer, of one block"])
```

A heavy request runs in one of a few **slots**; when they are all taken,
it waits in a short **line**, and is refused with 429 (Too Many Requests:
come back later) when the line is full. Light routes, such as `/health`
and `/events`, never wait.

Every store of a fleet answers from the same block, the **fleet tip**: the
keeper's newest block ([one-fleet.md, "Why"](one-fleet.md#why)). A store
keeps a **view** of each recent block of its own, a RocksDB snapshot: the
database as it was right after that block, which later writes do not
change (`Database.Views`). So it can answer from a block older than its
newest. A store answers 503 (Service Unavailable) with the error
`behind-fleet` when Redis has no fleet tip yet, or when it has no view of
that block: it has just started, or it is still building its database
(`Web.Preparing`), or the tip moved past its views between two tries.

Requests about an xpub are answered from its entry in Redis (the keys
`fx:*`), built once by one store of the fleet
([xpub-indexing.md](xpub-indexing.md)). The routes are values of
`Haskoin.Store.Api` in haskoin-core, served by warpy-server, the HTTP
framework of the project (`webRoutes` of `Haskoin.Store.Web`): the server,
the Haskell client and the API reference at `/` are made from the same
values. The endpoints under `/blockchain/` keep the JSON shape of the
Blockchain.info API, an older public API that some clients expect.

How many heavy requests run at once, and what waits: see
[congestion-control.md](congestion-control.md).

### The fleet

A **fleet** is the stores that share one Redis; a single store is a fleet
of one and runs the same code. Redis holds what must be the same for every
store: the fleet tip, the pool, the cache of xpubs (`fx:*`), and the
stream of events (`fleet:events`) that `/events` sends to its clients, a
message for each new block and each new transaction. Each store keeps its
own RocksDB, built from its own node.

```mermaid
flowchart LR
  subgraph a["Store A, keeper"]
    na["node A"] --> da[("RocksDB A")]
  end
  subgraph b["Store B"]
    nb["node B"] --> db[("RocksDB B")]
  end
  r[("Redis: fleet:tip, pool:*, fx:*, fleet:events")]
  da -- "report blocks" --> r
  db -- "report blocks" --> r
  na -- "mempool, by the mirror" --> r
  lb(["load balancer"]) --> a
  lb --> b
```

The design and its cost: [one-fleet.md](one-fleet.md). Why nothing that
runs at once can break it: [concurrency.md](concurrency.md). What happens
to the pool when the tip moves: [fleet-mempool.md](fleet-mempool.md), "In one step".

## The database: RocksDB, key by key

The database holds the chain and nothing else: no mempool, and no bytes of
any transaction. Every key starts with one byte that says its kind, the **kind
byte**, so that keys never collide. Each column family holds one kind or
a few related kinds, with settings that suit how they are read. The full table is in the header of
`Haskoin.Store.Database.Types`; the families and their settings in
`columnFamilyConfig` of `Haskoin.Store.Database.Reader`.

Some families give RocksDB a **prefix length**: the first bytes of a key
that every key of one list shares. For each file, RocksDB then keeps a
**Bloom filter** of the prefixes in it, a small table that answers "surely
not here" or "maybe here", so that a seek skips the files that cannot hold
the list. The figure marks each prefix with a bracket.

![Every column family, its keys and its values](figures/column-families.svg)

### The place of a transaction

Most keys name a transaction by where it is in the chain. A place is 9
bytes where an id is 32, and its bytes sort the newest transaction first,
so a page of a history is one seek and a short scan:

![The bytes of a BlockRef](figures/blockref.svg)

The rows of an address hold places, not ids. A place names a transaction
only through the block at that height, whose row lists the ids of its
transactions. So the store first cuts a page of places, then reads the
ids from the rows of the blocks involved, each block once (`getTxIdsAt` of
`Database.Query`).

### Addresses

An address in a key is a type byte and a hash. The first 22 bytes of
every key of one address are the same: the kind byte, the type byte and
20 bytes of the hash. That is the prefix that the families of addresses
give to RocksDB:

![The keys of an address](figures/address-keys.svg)

### Balances, without a read

A block changes the balance of every address that it pays or spends from.
Reading each balance to change it was most of the reads of a block. So the
import writes, for each address, a **merge record** instead: a small
record that holds only the change to each of the five numbers of a
balance. RocksDB adds those changes to the stored balance later, with a
function in C (`Database.Merge`, `cbits/haskoin_store_merge.c`): when the
key is read, or when it rewrites its files in the background (a
**compaction**). Reading a balance is a few microseconds slower. Taking a
block back, which is rare, still reads the balance and writes it whole.

![A balance and its merge records](figures/balance-merge.svg)

### A transaction's bytes, from the node's files

The `tx` family says only where a transaction is. Its bytes, and the
coins that it spends (the outputs, from its undo record), are read in the
node's files, at the places that the import of its block recorded
(`Haskoin.Store.Database.Bodies`):

![How a transaction is read from the node's files](figures/tx-read.svg)

If the node crashes before it has flushed its files to disk, it may later
write other blocks over the places that the store recorded. So the bytes
are taken only if they hash to the id.

A block is taken back from the node's files too, from its block record
and its undo record, at any depth: the node keeps both for every block,
on its chain or off it. The store keeps no copy of either. The one case
that a copy would serve is rare: the node crashes before it flushes,
forgets the store's newest blocks, writes other blocks over their places,
and then makes a chain without them. Then the store cannot take its block
back, and stops for good, saying that only a new database mends it
([shared-files.md](shared-files.md), "A block that the files lost").

The alternative is the design of 2.2.0: a copy of every transaction in
RocksDB. It needed one RocksDB read; this one needs a few, and two reads of
the node's files. In return the database is less than half the size.

## Starting up

A store started with no argument finds what it needs on its machine, and
starts nothing: with no node or no Redis, it stops and says what to set.
The decisions are pure (`Haskoin.Store.Resolve`, `RedisChoice`,
`Database.Version.versionStep`, `Prepare.prepareStep`) and tested as tables; the effects are in
`Haskoin.Store.Start` and `Haskoin.Store.Prepare`.

```mermaid
flowchart TD
  start(["haskoin-store"]) --> given{"--node-rpc given?"}
  given -- "yes" --> follow["follow that node"]
  given -- "no" --> look{"a node where bitcoin-cli looks?"}
  look -- "it answers" --> follow
  look -- "something answers, unusable" --> err1["stop: say what is wrong"]
  look -- "nothing runs" --> err0["stop: no node, say what to set"]
  follow --> lock["lock DIR/NETWORK"]
  lock --> rgiven{"--redis-url given?"}
  rgiven -- "yes" --> useit["use it"]
  rgiven -- "no" --> port{"Redis on port 6379?"}
  port -- "answers PING" --> useit
  port -- "answers wrongly" --> err2["stop: say what is wrong"]
  port -- "nothing listens" --> err4["stop: no Redis, say what to set"]
  useit --> prep{"the database"}
  prep -- "has data" --> run["follow from its best block"]
  prep -- "bootstrap marker" --> wipe["delete it"] --> empty
  prep -- "older version, --replace-old-database" --> wipe
  prep -- "other version" --> err5["stop: say the version and what to do"]
  prep -- "empty" --> empty{"the node's state"}
  empty -- "initial download" --> wait["wait for the next hashblock"] --> empty
  empty -- "the genesis block alone" --> genesis["follow from genesis"]
  empty -- "coinstatsindex built" --> boot["bootstrap"] --> run
  empty -- "index being built" --> wait
  empty -- "no index, regtest" --> genesis
  empty -- "no index, other network" --> err3["stop: add coinstatsindex=1"]
  genesis --> run
```

Words of the diagram: `bitcoin-cli`, the node's own command-line client,
whose settings (data directory, port, cookie) say where a local node
listens; `DIR/NETWORK`, the store's folder for one network, locked so
that two stores never share it; a **marker**, an empty file in that folder
that a previous run left to say what the next start must do;
**initial download**, the node's first download of the whole chain;
**genesis**, the first block; **regtest**, a private test network whose
chain is short. **coinstatsindex** is an index of the node
(`coinstatsindex=1`) that counts its unspent outputs at any past height
(`gettxoutsetinfo`): the bootstrap checks its own count against it, so on
a long chain no index means no bootstrap, and the store stops and says
which line to add.

The rules behind it, decisions of the project:

- **The store starts no program.** It depends on a node and a Redis, and
  follows those that it is told of or finds running; it never runs one of
  its own. Both refusals name the README's section "Running in a Podman
  pod". The repository has the images of the nodes and of Valkey
  ([containers.md](containers.md)).
- **A Redis that is there is used.** A Redis that answers on the default
  port is used; anything else there is an error, never a guess.
- **The network is the node's.** A store given no `--net` runs the network
  of the node that it follows.
- **Waits are events.** The wait for the node's download ends at a
  `hashblock`, not on a clock.

## A reorganisation

The store follows a reorganisation of any depth, and never answers from a
database that is half-way between two chains.

The node says whether a block is on its best chain by its
`confirmations` in `getblockheader`: 1 or more if it is, -1 if it is not,
and an error if it does not have the block at all. The rule
(`next` of `Haskoin.Store.Follow`), in one sentence: **the store takes a
block back only when the node says that its best chain does not hold
it, never because the node is behind.** A node that crashed before it
flushed its files forgets its newest blocks, and a node that is still
downloading has not reached the store's tip: either is behind, and the
store waits for it, with `/health` failing meanwhile, and takes nothing
back.

```mermaid
sequenceDiagram
  participant N as Node
  participant F as Follower
  participant M as Member
  participant R as Redis
  N->>F: hashblock: a new best block
  F->>N: is my tip on your best chain?
  alt yes
    F->>F: import the next blocks
  else you do not have it, or not on your best chain
    F->>N: which block is at my tip's height on your best chain?
    alt none, and you do not have my tip
      Note over F,N: The node is behind: the store waits for its next block.<br/>/health fails meanwhile.
    else another block, or none and my tip is off your chain
      Note over F,M: Requests go on, from the fleet tip.<br/>/health says reorganising, and passes.
      loop until the tip is on the best chain
        F->>F: revertBlock, from the block and undo records in the node's files
      end
      loop until the tip is the node's best
        F->>F: import the next block
      end
      M->>R: at its next turn: report the new best block
      M->>R: the keeper: move the fleet tip off the abandoned blocks
      Note over M,R: the move takes out what spends from the<br/>abandoned blocks, and empties the xpub cache
      Note over N,R: The node put what is still valid of the abandoned<br/>blocks back in its own mempool, unconfirmed.
      Note over M,R: The keeper reads its node's mempool once,<br/>and adds them to the fleet's pool again.
    end
  end
```

The store takes one block back at a time, and asks the node again after
each: two questions more for each block taken back. Reorganisations are
rare, and a block taken back is never on the path of the import of a new
block on top of the tip, which is the one that must be fast. If the
node's files no longer hold a block that the store must take back (the
crash above, followed by a chain of other blocks), the store stops for
good with a message that says so, and goes on answering from its own
chain (`BlockNotInFiles`,
[node.md, "What stops the store"](node.md#what-stops-the-store)).

A move of the fleet tip over more than 50 blocks (`farthest` of
`Haskoin.Store.Fleet`) does not read the way between the two tips: the
member starts the pool and the xpub cache again from the new tip
([fleet-mempool.md](fleet-mempool.md), "When nobody can say what the
blocks did").

The pool gives none of the abandoned transactions back itself: the node
puts them back in its mempool, and the mirror reads them from there. What
spent from them is missing from the pool for the time of one reading of
the node's mempool
([mempool-mirror.md, "After a reorganisation"](mempool-mirror.md#after-a-reorganisation)).
The xpub cache is emptied with the move: a move of the
tip only adds the transactions of new blocks to its entries (`tipMoves` of
`Fleet.XPub`), and cannot take out those of abandoned ones. Entries are
built again when they are asked for.

Why requests go on: each request reads the store's view of its database at
the fleet tip, which the store's own walk does not change, and the pool at
the one version that was published with that tip, which is valid on top of
it. No answer mixes two chains. The move empties nothing but the xpub
cache, so there is nothing to wait for. `/health` says
`"reorganising": true` in its check `node` while the store walks, a fact
that decides nothing.

## The bootstrap

A store with an empty database on a long chain does not import block by
block: that takes days on Bitcoin. It builds the database from the node's
files directly (`Haskoin.Store.Bootstrap`), up to the node's best block
when the bootstrap starts, then follows the node from there as usual. The
result is the database that importing every block would have left, key for
key: a property test compares the two on made-up chains of both networks
(`Bootstrap.EqualSpec`).

```mermaid
flowchart TD
  flush["1. the end: the node's best block; the node flushes its files"] --> map
  map["2. map the node's files: which block is where, with its undo record"] --> scan
  scan["3. scan every block file, on every core, in C"] --> recs
  recs[("transaction rows, spends, address records, block facts")] --> join
  join["4. join every spend to its output: who spends each output"] --> tables
  tables["5-7. sort into temporary files; write the tx, addr-tx, balance, spender tables"] --> coins
  coins["8. read the block files again for the unspent outputs"] --> check
  check{"9. their count and amount = the node's, from gettxoutsetinfo?"}
  check -- "no" --> stop["stop, nothing written to the database"]
  check -- "yes" --> rest["10-11. write the unspent, addr-out, block and height tables"]
  rest --> load["12. ingest every table into RocksDB; CashTokens families, best block"]
  load --> follow(["the store follows the node from the end"])
```

Step 1 asks the node to flush, so that every block up to the end is on
disk where the map of step 2 finds it. Step 9 is the check: the count and
the total amount of the unspent outputs must be the node's own, or the
bootstrap stops and the database is left empty.

The scan writes small records of fixed size, so that sorting is sorting
bytes, and each table file (a sorted file in RocksDB's own format) is
written once, from start to end. RocksDB normally records each write in a
log and in a table in memory, then merges them into its files in the
background. The bootstrap writes finished files and hands them over whole
(an **ingest**), so none of that is needed:

![The records of the scan](figures/bootstrap-records.svg)

What it checks and what it trusts, what it costs, and how much disk and
memory it needs: [bootstrap.md](bootstrap.md).

A bootstrap is never resumed. It writes the marker `bootstrap-started`
before it starts and deletes it at its end; a store that finds the marker
deletes what the bootstrap wrote and starts again
(`clearMarked` of `Haskoin.Store.Prepare`). It keeps no record of its
progress, and so has no path of recovery to test.

## What the design gives up

| Choice | What it costs | Why it is worth it |
| --- | --- | --- |
| The node judges everything | A store is only as right as its node | One judge, and the one that the network already trusts; the store has no rules to get wrong |
| Bodies read from the node's files | A few reads more per transaction; the store needs the node's files on the same machine | More than half of the database gone |
| Redis on every install | One more server, even for one store on a laptop | One design for one store or many, so one design to test |
| A store that loses Redis stops | A restart, by systemd or whatever runs it | No code that keeps a store half alive; the node refills the pool |
| No copy of any block | A node that crashed, forgot the store's newest blocks, wrote over them and left them stops the store for good | A reorganisation of any depth from the node's files, and an import that writes nothing for it |
| No resumption of a bootstrap | A bootstrap killed at 90 % starts again | No progress records, no recovery paths to test |

## Designs that were rejected

- **The pool giving back the transactions of abandoned blocks itself**:
  it needed a view of the database at the old tip and code of its own,
  for what the node does anyway.

## Where to go next

| To know | Read |
| --- | --- |
| Why stores share Redis, in five rules | [one-fleet.md](one-fleet.md) |
| How the store talks to its node, and when it stops following | [node.md](node.md) |
| How the store reads the node's files safely | [shared-files.md](shared-files.md), [block-files.md](block-files.md) |
| What an import writes, and what it costs | [block-import.md](block-import.md) |
| The pool in Redis, and what happens when the tip moves | [fleet-mempool.md](fleet-mempool.md) |
| How the mirror keeps the pool equal to the node's mempool | [mempool-mirror.md](mempool-mirror.md) |
| What runs at once, and who owns what | [concurrency.md](concurrency.md) |
| The images of the nodes and of Valkey | [containers.md](containers.md) |
| The bootstrap in detail | [bootstrap.md](bootstrap.md) |

The figures of this page are SVG files in `figures/`. Edit them with any
text editor, and keep the colours of
[the table above](#the-colours-of-the-figures).
