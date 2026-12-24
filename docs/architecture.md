# The architecture of haskoin-store

For anyone who wants the whole picture of a store before reading a deeper page: how the parts fit together, where
each piece of data lives, and why. It describes the code; it is not part of the package. Each section points to the
page that goes deeper.

## In short

A wallet asks "what is the balance of this address?" A Bitcoin node cannot answer quickly: it keeps blocks, not an
index of addresses. Haskoin Store keeps that index, and answers over HTTP.

The store does as little as it can. It does not talk to the Bitcoin network and it checks no rule of the chain. It
follows one full node, Bitcoin Core or Bitcoin Cash Node, which does both. From that node it takes three things:

1. **Its answers** over JSON-RPC (the node's command interface): which block is best, what is in the mempool (the
   transactions that the node has received and that are not in a block yet).
2. **Its news** over ZeroMQ (a messaging socket that the node publishes on): a new block, a transaction that
   entered or left the mempool.
3. **Its files**: the node's block files (`blk*.dat`, every block) and undo files (`rev*.dat`: for each block, the
   outputs that it spent, so that the node can take the block back), read where the node wrote them, and never
   written.

What the store builds lives in two places of its own; the node's files are the third:

- an index of the whole chain in a **sediment folder**: flat files on the store's disk, written once and never
  changed, with a small text file, the manifest, that names them. The newest blocks are held in memory until they are
  folded into the files. The files keep their keys sorted by their bytes, and the layout below rests on that: to read a
  list, the store jumps to the first key that starts the right way (a **seek**) and reads on in order (a **scan**);
- a mirror of the node's mempool in **Redis** (or Valkey, a compatible server), a key-value server in memory that
  several stores can share.

![The three storage layers](figures/storage-layers.svg)

## Words used here

The words that every page shares (store, node, fleet, keeper, the pool, view, decision, turn) are in
[README.md](README.md). This page adds:

| Word | What it means here |
| --- | --- |
| **block record, undo record** | One block as it sits in a `blk*.dat` file, and what the node writes beside it to take it back: the outputs that it spent, as they sit in a `rev*.dat` file. The store reads both to import a block, and reads neither to take one back. |
| **sediment folder**, **manifest** | The store's database: flat files that are written once, and a small text file, the manifest, that names the files in use. Writing a new manifest is the only commit. |
| **table** | One of the sets of records in the folder (`blocks`, `txs`, `txids`, `spenders`, `addresses`, `coins`, `tokens`). |
| **step**, **recent layer**, **fold** | A step is what one block adds to every table. The steps that are not in the files yet are the recent layer, held in memory. A fold moves the oldest steps to the files and writes a new manifest. |
| **tx number** | How many transactions come before a transaction in the main chain. It names a transaction in the tables. |
| **combine** | The function that joins two records of one key into one ("add 5"), so that a block writes how a value changes without reading it first. |
| **the node's best block**, **the store's tip**, **the fleet tip** | Three different blocks. The first is the newest block of the node's chain; the second is the newest block in this store's database; the third is the block that every store of a fleet answers from (below). |
| **turn** | What a store does every two seconds, and at once at a new block: tell Redis which blocks it has, and, if it is the keeper, move the fleet tip (`memberLoop` of `Fleet.Member`). |
| **xpub** | An extended public key: one key from which a wallet derives all its addresses. Requests about one ask about all its addresses at once. |
| **reorganisation** | The node switches to another chain: some of its newest blocks are dropped and others take their place. |
| **bootstrap** | Building an empty database straight from the node's files, far faster than importing every block. |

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
    importer["Logic, Step"]
    mirror["Mirror"]
    member["Fleet.Member"]
    web["Web server"]
  end
  folder[("Sediment folder")]
  redis[("Redis or Valkey")]
  client(["Clients"])
  rpc <--> link
  zmq -- "hashblock, sequence, hashtx, hashds" --> link
  link -- "wake" --> follower
  link -- "heard" --> mirror
  files -- "read only" --> follower
  follower --> importer --> folder
  mirror -- "puts, withdrawals" --> member
  member -- "decisions" --> redis
  folder -- "view at the fleet tip" --> web
  redis -- "pool, xpub trees, tip" --> web
  web <--> client
```

The ZeroMQ topics are `hashblock` (a new best block), `sequence` (each transaction that enters or leaves the
mempool, in order, on Bitcoin Core), and `hashtx` and `hashds` (a new transaction, a double-spend proof, on Bitcoin
Cash Node). On "wake", the follower looks at the node again; on "heard", the link hands the message to the mirror.

The modules, in the order in which data passes through them:

| Part | Module | What it does |
| --- | --- | --- |
| The link | `Haskoin.Store.Node.Link` | Calls the node's RPC, subscribes to its ZeroMQ topics, and says whether both are up. |
| The follower | `Haskoin.Store.Follower`, `Haskoin.Store.Follow` | Decides, one step at a time, which block to take in or take back, so that the store ends on the node's best chain. |
| The watch | `Haskoin.Store.Node.Shared`, `Node.Watch` | Finds each block in the node's files by walking them, and knows which parts of those files are final: after a crash the node may write over the newest part. It watches the names and sizes of the files of the node's block index to see when the node flushed (wrote what it has to disk), and never reads that index. |
| The reader of the node's files | `Haskoin.Store.BlockFiles` | Opens the node's `blocks` folder for reading only, with its key, and reads a block or an undo record at its place, or walks a whole file. The follower, the requests, the watch and the bootstrap all read through it. |
| The import | `Haskoin.Store.Database.Logic`, `Database.Step` | Turns one block into one step: every table at once, or nothing. |
| The mirror | `Haskoin.Store.Mirror`, `Mirror.Run`, `Mirror.Node` | Keeps the pool in Redis equal to the node's mempool, from what ZeroMQ says and what the RPC answers. Only the keeper runs it. |
| The member | `Haskoin.Store.Fleet.Member` | The store as one of a fleet: it reports its blocks, moves the fleet tip, writes the pool. |
| The web server | `Haskoin.Store.Web` | Answers requests from the folder, as it was at the fleet tip, with the pool on top. |
| The wiring | `Haskoin.Store.Manager` | Starts them all in order and stops them together. |

### A new block

When the node takes a block, it publishes `hashblock`. The follower wakes, asks the node for its best chain, and
imports what is missing:

```mermaid
sequenceDiagram
  participant N as Node
  participant F as Follower
  participant W as Watch of the files
  participant D as Folder
  participant M as Member
  participant R as Redis
  N->>F: hashblock (ZeroMQ)
  F->>N: getblockheader, getblockhash (RPC)
  F->>W: where is this block?
  W-->>F: file, offset, and its undo record
  F->>D: import: one step with every table and the places
  F->>M: noteBest: take a view
  M->>R: turn: report my blocks
  M->>R: the keeper: move the fleet tip to its newest block
  Note over M,R: the same move publishes the pool without what the block confirmed
```

Why the store reads the node's files and not the block over RPC: a block does not say what its inputs spend (their
amounts and scripts), and every index needs that. The undo record says it, and the node has written it already.
Over RPC the block would cross a socket as text, and a copy of it would have to be kept. Why the store keeps no
copy of the transactions: the node keeps them already, and they are most of the size. More in
[shared-files.md](shared-files.md), [block-files.md](block-files.md) and [block-import.md](block-import.md).

### A new transaction

Only one store of a fleet, the **keeper**, mirrors its node's mempool into Redis. The keeper holds a **lease** in
Redis: a key that names it, renewed at each turn and valid for ten seconds. If the keeper dies, the lease runs out
and another store takes it. Every write of the keeper names its lease, so a keeper that stalled cannot write over
the next one ([keeper.md](keeper.md)).

```mermaid
flowchart LR
  zmq["ZeroMQ: sequence on Core, hashtx on Cash Node"] --> machine["Mirror: a pure machine"]
  machine -- "fetch these ids" --> worker["Mirror.Node: calls over the link's RPC"]
  worker -- "getrawmempool, getmempoolentry, getrawtransaction" --> node["Node"]
  node -- "transactions" --> worker --> machine
  machine -- "Add, Remove" --> member["Member: put, withdraw"]
  member -- "one native transaction of Redis for each batch" --> redis[("pool:* in Redis")]
```

The mirror is a **pure machine**: a function with no effects, which takes one event (a message heard, an answer of
the RPC) and gives back its new state and what to do; `Mirror.Run` does it, and calls the node through
`Mirror.Node`, over the same RPC connection as the rest of the store. So every case of the mirror is tested without
a node or a Redis.

The mirror puts what one fetch brought, up to a thousand transactions, in **batches** of 200: each batch is one
round trip to Redis to read and one native transaction of Redis to write, under a new version of the pool that
readers see at once ([fleet-mempool.md, "Getting in: the put"](fleet-mempool.md#getting-in-the-put)). The mirror
judges nothing: what the node took, the pool takes, and the node is its only memory. If the node loses a
transaction in a crash, the pool drops it the next time the mirror reads the node's mempool. See
[mempool-mirror.md](mempool-mirror.md) (why a pure machine, what each node publishes, the cost for a mainnet
mempool) and [fleet-mempool.md](fleet-mempool.md) (the layout in Redis).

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
  view -- "it has one" --> chain["the folder at that block: balance record"]
  chain --> pool["the pool in Redis: what the mempool adds"]
  pool --> answer(["one answer, of one block"])
```

A heavy request runs in one of a few **slots**; when they are all taken, it waits in a short **line**, and is
refused with 429 (Too Many Requests: come back later) when the line is full. A list of thousands of entries takes a
**turn** instead, with a line of its own ([congestion-control.md](congestion-control.md#huge-lists-take-turns)).
Light routes, such as `/health` and `/events`, never wait.

Every store of a fleet answers from the same block, the **fleet tip**: the keeper's newest block ([one-fleet.md,
"Why"](one-fleet.md#why)). A store keeps a **view** of each recent block of its own: the
database as it was right after that block, which later blocks do not change (`Database.Views`). So it can answer
from a block older than its newest. A store answers 503 (Service Unavailable) with the error `behind-fleet` when
Redis has no fleet tip yet, or when it has no view of that block: it has just started, or it is still building its
database (`Web.Preparing`), or the tip moved past its views between two tries.

Requests about an xpub are answered by any store, at once, from the tree of its addresses that Redis keeps (the
keys `xt*`), with the pool laid over it ([xpub-indexing.md](xpub-indexing.md)). The routes are values of
`Haskoin.Store.Api` in haskoin-client, served by warpy-server, the HTTP framework of the project (`webRoutes` of
`Haskoin.Store.Web`): the server, the Haskell client and the API reference at `/` are made from the same values.
The endpoints under `/blockchain/` keep the JSON shape of the Blockchain.info API, an older public API that some
clients expect.

How many heavy requests run at once, and what waits: see [congestion-control.md](congestion-control.md).

### The fleet

A **fleet** is the stores that share one Redis; a single store is a fleet of one and runs the same code. Redis
holds what must be the same for every store: the fleet tip, the pool, the trees of xpubs (`xt*`), and the
stream of events (`fleet:events`) that `/events` sends to its clients, a message for each new block and each new
transaction. Each store keeps its own folder, built from its own node. The design and its cost:
[one-fleet.md](one-fleet.md). Why nothing that runs at once can break it: [concurrency.md](concurrency.md). What
happens to the pool when the tip moves: [fleet-mempool.md](fleet-mempool.md), "In one step".

## The database: a folder of flat files

The database holds the chain and nothing else: no mempool, and no bytes of any transaction. It is a **sediment
folder**: flat files that are written once and never changed, and a small text file, the **manifest**, that names the
files that make up the database now. A new manifest is written beside the old one and renamed over it, and that rename
is the only commit. The files are made by the library `sediment`; the store gives it the tables below and the rules
that join records (`Haskoin.Store.Database.Schema`, the bytes of every record in `Haskoin.Store.Database.Records`).

The newest blocks are not in the files yet: 100 to 116 at the tip. Each block that the store imports is one **step**:
what that block adds to every table. The steps not yet on disk are the **recent layer**, an immutable value in memory.
Every 16 blocks, a **fold** moves the oldest steps to the files and writes a new manifest. A **join** now and then
rewrites the files of a table as one. The store folds and joins in a thread of its own, when the import tells it that
there is a new block (an event, not a clock). A store that catches up may import faster than that thread writes. So
the layer has a bound, 232 blocks, twice those that make a fold due: the import waits there until a fold has taken
some. A **view** is the files of one manifest and the layer at one step. It never changes, and a request reads one
view.

Each step of the recent layer is also in a file of its own, in the subfolder `newest`, written when its block is
imported and removed once the tables hold it or the block is taken back (`Haskoin.Store.Database.Layer`). Only a
start reads these files: it puts the steps back instead of importing their blocks again, after an orderly stop,
after a crash, and in a copy of the folder made while the store ran. The manifest stays the only commit: a step
goes only on its own parent. The files are not synced to the drive. After a power loss, the store imports the
blocks from the first file that is missing or cut short.

| Table | What it is | Its key or index |
| --- | --- | --- |
| `blocks` | One record for each block of the main chain, of 224 bytes: header, hash, chain work, size, weight, the count and the numbers of its first transaction and first output, its fees, and the places of its block record and undo record in the node's files. 81 bytes of each are held in memory (below). | height |
| `txs` | The id of each transaction, where it starts in its block's record, where its coins start in the block's undo record, and where its first output is. 44 bytes. | tx number |
| `txids` | The tx number of an id. A hash index, with a seed that belongs to the folder. | txid |
| `spenders` | The transaction and input that spend each output; all ones if nothing does. 8 bytes. | output number |
| `addresses` | For each address: its balance, and its history, in rows of one span each. | address key, then a number of 4 bytes |
| `coins` | The unspent outputs of each address: amount, the id of the transaction, and the script if it is not the usual script of the address. | address key, transaction number, output index |
| `tokens` | The CashTokens records (below). Bitcoin Cash only. | kind, then 65 bytes |

A **tx number** is the count of transactions before a transaction in the main chain, in 4 bytes; an **output number**
is the same count of outputs. Both are the same on every store and after every rebuild. The first two tables are
**arrays**: record number *n* is at offset *n* times the record size. `spenders` is a table of **slots**, written as
the blocks come, which a later block fills. Each slot has a stamp, the spender's tx number, and a view has a bound,
its count of transactions: a slot whose stamp is at or above the bound reads as empty, so a view never sees a spender
that a newer block wrote. `addresses`, `coins` and `tokens` are **sorted runs**: records sorted by their key bytes, in
files, with the layer holding the newest. To read a list, the store jumps to the first key that starts the right way
(a **seek**) and reads on in order (a **scan**), and the library joins what the layer, the recent files and the base
say. The store never sees the tiers.

![The three storage layers](figures/storage-layers.svg)

### The number of a transaction

The history of an address must answer three questions fast: which are its newest transactions, how many to skip, and
how much each moved, all without reading a transaction. So the history keeps numbers, not ids.

- **The history of an address** is one row for each **span** of 65,536 numbers, about twenty Bitcoin blocks of today.
  The key is the address key and the span with every bit turned (`~span`), so that the newest span sorts first. The
  value is the **entries** of the address in that span, the newest first. An entry is the low 16 bits of the number,
  one byte with the lengths of two amounts, and the amount that the transaction pays to the address and the amount
  that it spends from it, each in as many bytes as it needs; an entry that spends adds one byte with the length of the
  fee of the transaction and the fee (`encodeEntries` of `Haskoin.Store.Database.Types`). So the amounts and the fees
  are in the history, and the count of a span is one pass over the lengths. A page of the newest entries of a long row
  decodes only the front of the row (`newestEntries`).
- **The blocks in memory** are rows of 81 bytes, one a block, in chunks of 1,024 (`Haskoin.Store.Database.Blocks`):
  the part of each record of `blocks` that the reads of transactions and histories need, which is its hash and time,
  its numbers and counts, and its two places. A table of heights finds a block by its hash, with 6 bytes a block, and
  another by a transaction number, with 4 bytes a block at most. Each view has the rows of its own step, and shares all
  but the newest chunk with the view before it. The full chunks are outside the heap of GHC, which would keep free room
  in proportion to them. The rest of a record (the header, the work, the sizes, the amounts) is read from the folder in
  the same view when a block is asked for, so it belongs to the same step as the row.
- **The block of a number** is found in those rows, which hold the number of the first transaction of each block
  (`blockOfNumber`). The second table has the height of the block at every number that is a multiple of a power of
  two, so a search looks only at the blocks between two of its heights, one or two where blocks are full. A place in
  the chain, with a height and a position, is worked out from the number the same way. A page of a history searches
  only for a number that is not in the block of the number before it (`placesOf`). It keeps the places and the ids in
  arrays (`RefPage`), and the JSON of an answer of many pages is written from them.
- **A number names a transaction only together with a block.** A block taken back frees its numbers, and the block that
  replaces it uses them again. So every reader has the block: its view, or the block hash of a tree in Redis.

### Addresses

A key of `addresses` or `coins` names an address by 12 bytes: the first 12 bytes of SipHash-2-4 of the address bytes,
keyed with the seed of the folder. The seed makes the key one that nobody can choose to collide with another. The key
of a holder of a CashTokens category is the exception: it holds the address bytes themselves, because the API lists
holders in the order of those bytes. The key of `addresses` is 16 bytes: the address key and 4 bytes that say what the
record is. 0 is the balance of the address, and `~span` is a row of its history. Both sort under the address, balance
first.

### Balances, without a read

A block changes the balance of every address that it pays or spends from. Reading each balance to change it was most
of the reads of a block. So a step holds, for each address, a record that has only the change to each of the five
numbers of a balance. When two records of one key meet, the library calls a function of the store (`combine`) that
adds them. It meets in the layer, at a fold and at a join, and when a key is read. A balance is a few numbers, each in
as many bytes as it needs. A change may hold a number that wrapped below zero: the sums are modulo 2^64, so a change
is a sum. A row of history joins in the same way: the entries of the newer record go in front of those of the older
one, and two entries of one number become one. The other tables keep the newer record; an empty record deletes.
`Haskoin.Store.Database.Records` holds all of these rules.

### A transaction's bytes, from the node's files

The database says only where a transaction is. Its bytes, and the coins that it spends (the outputs, from its undo
record), are read in the node's files (`Haskoin.Store.Database.Bodies`), in these steps:

| Step | Read | Gives |
| --- | --- | --- |
| 1 | `txids` | a tx number, which the next step confirms |
| 2 | `txs`, the record of the number and the next one | that the id is that of the number; where the transaction starts and ends in the block record, and where its coins start and end in the undo record |
| 3 | the row of the block (in memory) | the block that holds the number, and the places of its block record and undo record |
| 4 | two reads of the node's files | the bytes, and the coins |

If the node crashes before it has flushed its files to disk, it may later write other blocks over the places that the
store recorded. So the bytes are taken only if they hash to the id.

The unspent output of an outpoint has no row of its own. It is read from the transaction in the node's files, if the
slot of its output in `spenders` is empty.

**Taking a block back.** A view above the files is dropped, not undone: the store drops the steps above the parent of
the block, and no file is read or written. The block is kept in memory, with the ids of its transactions, as a block
taken back, for the requests that still read the views of before and for the fleet, which needs it to find the way
between two tips. That memory is lost at a restart. The store takes back up to 100 blocks this way, which is as many
as the layer holds. A deeper reorganisation is a rebuild ([A reorganisation](#a-reorganisation)).

**The tags.** The manifest also holds a few lines of the store's own: the version of the layout (`store-version`), the
node's folders (`block-mode`, [block-files.md](block-files.md)) and the first block file that the node may still write
in (`left-for-good`, [shared-files.md](shared-files.md)).

## Extended public keys

**The gap.** Addresses are derived up to an exact gap: every address up to the last used one of each chain, then
exactly `--xpub-gap` unused ones, and always the first 20. A payment further away is not seen, as a wallet that
follows BIP 44 with the same gap would not see it. Raise the gap to see it.

**The most addresses.** A request reads at most `--xpub-max-addresses` addresses of an xpub (65,535), both chains
together, gaps included, and refuses an xpub with more with 400. The scan stops at the cap, so a wallet that is too
large costs what one at the cap costs, not all of its own. Without a cap, one request about a public xpub with a
million used addresses held a request slot for 94 s and a heap of 4 GB on the benchmark `xpub-big`; at 65,536,
1.4 s and 0.34 GB.

**The kind of address.** An xpub does not record which kind of address its wallet derives, so a request names it
with `derive` (`legacy`, `compat`, `segwit`, `taproot`). If the xpub has no transactions of that kind, the store
looks at the first 20 addresses of the other kinds. If one of them is used, it refuses the request with 400 and
names that kind: an empty answer would look like a wallet with no money. These extra reads happen only for wallets
that look empty.

On a network without SegWit, such as Bitcoin Cash, `derive` is accepted and ignored everywhere: every kind is the
legacy one, so the cache keeps one tree for a key. Blockchain.info's own parameters (`active`, `activeP2SH`,
`activeBech32`) name no Taproot kind, and the store adds none: read a Taproot wallet there with `rawaddr` and
`derive=taproot`.

The cache of xpubs in Redis, and how an answer stays exact: [xpub-indexing.md](xpub-indexing.md).

## Starting up

A store started with no argument finds what it needs on its machine, and starts nothing: with no node or no Redis,
it stops and says what to set. The decisions are pure (`Haskoin.Store.Resolve`, `RedisChoice`,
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
  prep -- "marker of a bootstrap or a rebuild" --> wipe["delete it"] --> empty
  prep -- "older version, --replace-old-database" --> wipe
  prep -- "other version" --> err5["stop: say the version and what to do"]
  prep -- "empty" --> empty{"the node's state"}
  empty -- "initial download" --> wait["wait for the next hashblock"] --> empty
  empty -- "at most 100 blocks after genesis" --> genesis["follow from genesis"]
  empty -- "more, coinstatsindex built" --> boot["bootstrap"] --> run
  empty -- "more, index being built" --> wait
  empty -- "more, no index, regtest" --> genesis
  empty -- "more, no index, other network" --> err3["stop: add coinstatsindex=1"]
  genesis --> run
```

Words of the diagram: `bitcoin-cli`, the node's own command-line client, whose settings (data directory, port,
cookie) say where a local node listens; `DIR/NETWORK`, the store's folder for one network, locked so that two
stores never share it; a **marker**, a small file in that folder that a previous run left to say what the next
start must do; **initial download**, the node's first download of the whole chain; **genesis**, the first block;
**regtest**, a private test network with a short chain. **coinstatsindex** (`coinstatsindex=1`) is an index of the
node that counts its unspent outputs at any past height (`gettxoutsetinfo`): the bootstrap checks its own count
against it, so on a long chain no index means no bootstrap, and the store stops and says which line to add.

The rules behind it, decisions of the project:

- **The store starts no program.** It depends on a node and a Redis, and follows those that it is told of or finds
  running; it never runs one of its own. Both refusals name the README's section "Running in a Podman pod". The
  repository has the one image of the pods, with both nodes and Valkey ([pod.md](pod.md)).
- **A Redis that is there is used.** A Redis that answers on the default port is used; anything else there is an
  error, never a guess.
- **The network is the node's.** A store given no `--net` runs the network of the node that it follows.
- **Waits are events.** The wait for the node's download ends at a `hashblock`, not on a clock.

## A reorganisation

The store follows a reorganisation of up to 100 blocks, and never answers from a database that is half-way between two
chains. A deeper one makes the store build its database again.

The node says whether a block is on its best chain by its `confirmations` in `getblockheader`: 1 or more if it is,
-1 if it is not, and an error if it does not have the block at all. The rule (`next` of `Haskoin.Store.Follow`), in
one sentence: **the store takes a block back only when the node says that its best chain does not hold it, never
because the node is behind.** A node that crashed before it flushed its files forgets its newest blocks, and a node
that is still downloading has not reached the store's tip: either is behind, and the store waits for it, with
`/health` failing meanwhile, and takes nothing back.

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
        F->>F: take the block back: drop its step
      end
      loop until the tip is the node's best
        F->>F: import the next block
      end
      M->>R: at its next turn: report the new best block
      M->>R: the keeper: move the fleet tip off the abandoned blocks
      Note over M,R: the move takes out what spends from the<br/>abandoned blocks
      Note over N,R: The node put what is still valid of the abandoned<br/>blocks back in its own mempool, unconfirmed.
      Note over M,R: The keeper reads its node's mempool once,<br/>and adds them to the fleet's pool again.
    end
  end
```

The store takes one block back at a time, and asks the node again after each: two questions more for each block taken
back. Taking a block back drops its step from the recent layer. It reads no file, not the node's and not the folder's,
so it works even when the node has forgotten the block. The store keeps the 100 newest blocks in the layer for this.
Reorganisations are rare, and a block taken back is never on the path of the import of a new block on top of the tip,
which is the one that must be fast.

**A reorganisation deeper than 100 blocks** is a rebuild. The follower writes the marker `rebuild` in the store's
folder for the network, the store stops as at any stop, and the program exits with status 75, which whatever starts
the store starts again. At that start the store deletes its database and builds it again from the node's files, as for
an empty one ([bootstrap.md](bootstrap.md)). `/health` answers 503 with the check `preparation` meanwhile. To its
fleet, this store stopped and a new one joined.

A move of the fleet tip over more than 50 blocks (`farthest` of `Haskoin.Store.Fleet`) does not read the way
between the two tips: the member starts the pool again from the new tip ([fleet-mempool.md](fleet-mempool.md),
"When nobody can say what the blocks did").

The pool gives none of the abandoned transactions back itself: the node puts them back in its mempool, and the
mirror reads them from there. What spent from them is missing from the pool for the time of one reading of the
node's mempool ([mempool-mirror.md, "After a reorganisation"](mempool-mirror.md#after-a-reorganisation)). A tree of
an xpub is of one block. After the move the tip is at another block, so the next request that finds no tree of
that block makes it, from the tree of an earlier block when the cache has one.

Why requests go on: each request reads the store's view of its database at the fleet tip, which the store's own
walk does not change, and the pool at the one version that was published with that tip, which is valid on top of
it. No answer mixes two chains. The move empties nothing, so there is nothing to wait for. `/health` says
`"reorganising": true` in its check `node` while the store walks, a fact that decides nothing.

## The bootstrap

A store with an empty database on a long chain does not import block by block: that is far too slow on a long chain. It
builds the folder from the node's files directly (`Haskoin.Store.Bootstrap`), up to 100 blocks below the node's best
block when the bootstrap starts, then imports those last 100 blocks one by one and follows the node from there as
usual. The 100 blocks are the recent layer that a store must hold before it can take back a block. The result is the
database that importing every block would have left.

```mermaid
flowchart TD
  flush["1. the end: the block 100 below the node's best; the node flushes its files"] --> map
  map["2. map the node's files: which block is where, with its undo record"] --> scan
  scan["3. scan every block file, on every core, in C"] --> recs
  recs[("transaction ids, spends, address records, block facts")] --> join
  join["4. join every spend to its output: who spends each output"] --> tables
  tables["5. write the blocks, txs, txids and spenders tables"] --> addr
  addr["6. sort the address records into buckets; write the addresses, coins and tokens tables"] --> check
  check{"7. the coins' count and amount = the node's, from gettxoutsetinfo?"}
  check -- "no" --> stop["stop, no manifest written"]
  check -- "yes" --> load["8. write the manifest: the database exists"]
  load --> follow(["the store imports the last 100 blocks and follows the node"])
```

The steps, what is checked and what is trusted, what it costs, and how much disk and memory it needs:
[bootstrap.md](bootstrap.md).

## Design principles

- **Index for the questions people ask.** Every index is laid out so that an API query is one seek and a short scan
  in the folder, newest first, which keeps response times flat as the chain grows.
- **Never half-write.** The folder changes only when a manifest is renamed into place, and each change of the shared
  pool is one step of Redis. A crash leaves the folder at its last manifest; the store replays the blocks above it from
  the node's files before it takes part in the fleet, and every table file that no manifest names is deleted.
- **Unconfirmed transactions matter.** The mempool is one pool in Redis that every store of a fleet shares, the
  mirror of the node's mempool, indexed by address and ordered before confirmed history. A wallet sees a payment
  the moment the node takes it.
- **Extended public keys are first class.** Wallets are mostly xpubs, so the store derives their addresses up to an
  exact gap, and keeps a tree of the balances of their addresses in the Redis that the stores of a fleet share.
  Any store answers at once.
- **Bounded resources.** API limits stop one request from monopolising the server, slow event clients are dropped,
  and the recent layer is bounded: 100 to 116 blocks in memory at the tip, and never more than 232.
- **Operable.** A health endpoint that tells a load balancer when an instance is behind, StatsD metrics for
  everything, configuration through flags or environment variables, and nothing to configure at all for a store
  beside its node.
- **The node is the judge.** The store checks no rule of the chain. It takes the node's best chain as the node
  gives it, keeps in the pool what the node's mempool holds, and gives every posted transaction to the node, whose
  answer is the answer. With one judge, the store and the node never disagree on what is valid. The cost: the store
  is as right as its node. See [node.md](node.md).
- **Events, not clocks.** The node says over ZeroMQ when it takes a block or a transaction, and the store asks its
  RPC only when such a message says that something changed, or when a request of `/health` asks how the node
  stands.

## What the design gives up

| Choice | What it costs | Why it is worth it |
| --- | --- | --- |
| The node judges everything | A store is only as right as its node | One judge, and the one that the network already trusts; the store has no rules to get wrong |
| Bodies read from the node's files | A few reads more per transaction; the store needs the node's files on the same machine | More than half of the database gone |
| Redis on every install | One more server, even for one store on a laptop | One design for one store or many, so one design to test |
| A store that loses Redis stops | A restart, by systemd or whatever runs it | No code that keeps a store half alive; the node refills the pool |
| No copy of any block, and a layer of 100 blocks | A reorganisation deeper than 100 blocks makes the store build its database again | A block is taken back with no file read, and an import writes no log and no undo |
| The files of the newest blocks are not synced | After a power loss the store may replay blocks of the layer, 116 at most at the tip and 232 in a catch-up, from the node's files before it takes part in the fleet | One commit for each fold, not for each block; nothing to repair on disk |
| No resumption of a bootstrap | A bootstrap killed at 90 % starts again | No progress records, no recovery paths to test |

## Where the code is

The table in "The parts and how data flows" lists the main modules. Every module under `src/` opens with a comment
that says what it is for; the Haddock of the package (`haskell-dev docs`, or Hackage) lists them all.
`haskoin-node-files map btc ~/.bitcoin/blocks --tip "$(bitcoin-cli getbestblockhash)"` builds the map of a node's
chain from its files, to compare with the node's best block. For the rest, see [README.md](README.md).

The figure of this page is an SVG file in `figures/`. Edit it with any text editor.
