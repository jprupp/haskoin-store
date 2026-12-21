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

- an index of the whole chain in **RocksDB**, a key-value database that runs inside the store's process and keeps
  its data on the store's disk. RocksDB keeps its keys sorted by their bytes, and the whole layout below rests on
  that: to read a list, it jumps to the first key that starts the right way (a **seek**) and reads on in order (a
  **scan**);
- a mirror of the node's mempool in **Redis** (or Valkey, a compatible server), a key-value server in memory that
  several stores can share.

![The three storage layers](figures/storage-layers.svg)

## Words used here

The words that every page shares (store, node, fleet, keeper, the pool, view, decision, turn) are in
[README.md](README.md). This page adds:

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
| **bootstrap** | Building an empty database straight from the node's files, far faster than importing every block. |

### The colours of the figures

Every figure of this page draws a field of a key or a value in the same colour for the same kind of thing. A dashed
box has no fixed size.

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
| The import | `Haskoin.Store.Logic`, `Database.Writer` | Turns one block into one atomic RocksDB write: every index at once, or nothing. |
| The mirror | `Haskoin.Store.Mirror`, `Mirror.Run`, `Mirror.Node` | Keeps the pool in Redis equal to the node's mempool, from what ZeroMQ says and what the RPC answers. Only the keeper runs it. |
| The member | `Haskoin.Store.Fleet.Member` | The store as one of a fleet: it reports its blocks, moves the fleet tip, writes the pool. |
| The web server | `Haskoin.Store.Web` | Answers requests from RocksDB, as it was at the fleet tip, with the pool on top. |
| The wiring | `Haskoin.Store.Manager` | Starts them all in order and stops them together. |

### A new block

When the node takes a block, it publishes `hashblock`. The follower wakes, asks the node for its best chain, and
imports what is missing:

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
  view -- "it has one" --> chain["RocksDB at that block: balance row"]
  chain --> pool["the pool in Redis: what the mempool adds"]
  pool --> answer(["one answer, of one block"])
```

A heavy request runs in one of a few **slots**; when they are all taken, it waits in a short **line**, and is
refused with 429 (Too Many Requests: come back later) when the line is full. Light routes, such as `/health` and
`/events`, never wait.

Every store of a fleet answers from the same block, the **fleet tip**: the keeper's newest block ([one-fleet.md,
"Why"](one-fleet.md#why)). A store keeps a **view** of each recent block of its own, a RocksDB snapshot: the
database as it was right after that block, which later writes do not change (`Database.Views`). So it can answer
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
transaction. Each store keeps its own RocksDB, built from its own node. The design and its cost:
[one-fleet.md](one-fleet.md). Why nothing that runs at once can break it: [concurrency.md](concurrency.md). What
happens to the pool when the tip moves: [fleet-mempool.md](fleet-mempool.md), "In one step".

## The database: RocksDB, key by key

The database holds the chain and nothing else: no mempool, and no bytes of any transaction. Every key starts with
one byte that says its kind, the **kind byte**, so that keys never collide. Each column family holds one kind or a
few related kinds, with settings that suit how they are read. The full table is in the header of
`Haskoin.Store.Database.Types`; the families and their settings in `columnFamilyConfig` of
`Haskoin.Store.Database.Reader`.

Some families give RocksDB a **prefix length**: the first bytes of a key that every key of one list shares. For
each file, RocksDB then keeps a **Bloom filter** of the prefixes in it, a small table that answers "surely not
here" or "maybe here", so that a seek skips the files that cannot hold the list. The figure marks each prefix with
a bracket.

![Every column family, its keys and its values](figures/column-families.svg)

### The place of a transaction

Most keys name a transaction by where it is in the chain, except the histories of addresses, which use its number
(next section). A place is 9 bytes where an id is 32, and its bytes sort
the newest transaction first, so a page of the coins of an address is one seek and a short scan:

![The bytes of a BlockRef](figures/blockref.svg)

A place names a transaction only through the block at that height, whose row lists the ids of its transactions.
So the store first cuts a page of places or numbers, then reads the ids from the rows of the blocks involved, each
block once (`getTxIdsAt` of `Database.Query`).

### The number of a transaction

The history of an address must answer three questions fast: which are its newest transactions, how many to skip,
and how much each moved, all without reading a transaction. So every transaction of the chain has a **number**:
how many transactions come before it. The first transaction of block 0 is number 0, and the number of
the first transaction of a block is stored with the block (`first` of its head).

- **The history of an address** is one row for each **span** of 65,536 numbers, about twenty Bitcoin blocks of
  today (`addr-tx`): the key is `0x05`, the address and the span with every bit turned, so that the newest span
  sorts first. The value is the **entries** of the address in that span, the newest first. An entry
  is the low 16 bits of the number, one byte with the lengths of two amounts, and the amount that the transaction
  pays to the address and the amount that it spends from it, each in as many bytes as it needs; an entry that
  spends adds one byte with the length of the fee of the transaction and the fee (`encodeEntries` of
  `Database.Types`). So the amounts and the fees are in the history, and the count of a span is one pass over
  the lengths. A page of the newest entries of a long row decodes only the front of the row (`newestEntries`).
- **The block of a number** is in the family `number`: the key is `0x1f` and the number of the first transaction
  of a block, with every bit turned; the value is the height and the hash. One seek to the key of any number lands
  on the block that holds it. The family has no prefix and no Bloom filter, since a seek crosses keys. It is the
  last of the families, and is the one that keeps a store of an older layout out: RocksDB refuses to open a
  database without all of its families.
- **A number names a transaction only together with a block.** A reverted block's `number` row is deleted, and
  its numbers are used again by the block that replaces it. So every reader has the block: its RocksDB view, or
  the block hash of a tree in Redis.
- **Spenders, coins and the other rows keep their places.** Only the histories and the heads use numbers.

**The history merge operator.** A block adds entries to rows that it does not read. The import gathers them in a
table, for each address and span, in the way of the balances: an entry for a row that the batch holds whole goes
into that value; otherwise it joins a list of pending entries. At the end of the batch, a pending list is sorted
by number, newest first, and written as one merge record, and RocksDB puts it in front of the row, with a
function in C (`haskoin-store-history-1`, `Database.Merge`, `cbits/haskoin_store_merge.c`). Both functions join
bytes and cannot fail. A row stays newest first, since every number of a block is above those of the blocks
before it. The import runs the transactions in the order of their dependencies, which on Bitcoin Cash is not
the order of the block, so entries are not written as they come. A revert reads the rows of the spans of the
block and writes them whole, without the entries at or after the first number of the block.

**The join.** The history of one address is read from the newest span down. The history of a wallet is the join of
many such streams, and of the pool, newest first ([xpub-indexing.md](xpub-indexing.md#the-join)). A page of 50
transactions of a wallet reads the rows of its newest spans, and the ids of 50 transactions.

### Addresses

An address in a key is a type byte and a hash. The first 22 bytes of every key of one address are the same: the
kind byte, the type byte and 20 bytes of the hash. That is the prefix that the families of addresses give to
RocksDB:

![The keys of an address](figures/address-keys.svg)

### Balances, without a read

A block changes the balance of every address that it pays or spends from. Reading each balance to change it was
most of the reads of a block. So the import writes, for each address, a **merge record** instead: a small record
that holds only the change to each of the five numbers of a balance. RocksDB adds those changes to the stored
balance later, with a function in C (`Database.Merge`, `cbits/haskoin_store_merge.c`): when the key is read, or
when it rewrites its files in the background (a **compaction**). Reading a balance is a few microseconds slower.
Taking a block back, which is rare, still reads the balance and writes it whole.

![A balance and its merge records](figures/balance-merge.svg)

### A transaction's bytes, from the node's files

The `tx` family says only where a transaction is. Its bytes, and the coins that it spends (the outputs, from its
undo record), are read in the node's files, at the places that the import of its block recorded
(`Haskoin.Store.Database.Bodies`):

![How a transaction is read from the node's files](figures/tx-read.svg)

If the node crashes before it has flushed its files to disk, it may later write other blocks over the places that
the store recorded. So the bytes are taken only if they hash to the id.

A block is taken back from the node's files too, from its block record and its undo record, at any depth: the node
keeps both for every block, on its chain or off it. The store keeps no copy of either. The one case that a copy
would serve is rare: the node crashes before it flushes, forgets the store's newest blocks, writes other blocks
over their places, and then makes a chain without them. Then the store cannot take its block back, and stops for
good, saying that only a new database mends it ([shared-files.md](shared-files.md), "A block that the files lost").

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

Words of the diagram: `bitcoin-cli`, the node's own command-line client, whose settings (data directory, port,
cookie) say where a local node listens; `DIR/NETWORK`, the store's folder for one network, locked so that two
stores never share it; a **marker**, an empty file in that folder that a previous run left to say what the next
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

The store follows a reorganisation of any depth, and never answers from a database that is half-way between two
chains.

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
        F->>F: revertBlock, from the block and undo records in the node's files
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

The store takes one block back at a time, and asks the node again after each: two questions more for each block
taken back. Reorganisations are rare, and a block taken back is never on the path of the import of a new block on
top of the tip, which is the one that must be fast. If the node's files no longer hold a block that the store must
take back (the crash above, followed by a chain of other blocks), the store stops for good with a message that says
so, and goes on answering from its own chain (`BlockNotInFiles`, [node.md, "What stops the
store"](node.md#what-stops-the-store)).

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
builds the database from the node's files directly (`Haskoin.Store.Bootstrap`), up to the node's best block when
the bootstrap starts, then follows the node from there as usual. The result is the database that importing every
block would have left, key for key.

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
  check -- "yes" --> rest["10-11. write the unspent, addr-out, block, height and number tables"]
  rest --> load["12. ingest every table into RocksDB; CashTokens families, best block"]
  load --> follow(["the store follows the node from the end"])
```

The scan writes small records of fixed size, so that sorting is sorting bytes, and each table file is written once,
from start to end:

![The records of the scan](figures/bootstrap-records.svg)

The steps, what is checked and what is trusted, what it costs, and how much disk and memory it needs:
[bootstrap.md](bootstrap.md).

## Design principles

- **Index for the questions people ask.** Every index is laid out so that an API query is one seek and a short scan
  in RocksDB, newest first, which keeps response times flat as the chain grows.
- **Never half-write.** Each block is one atomic database write, and each change of the shared pool one step of
  Redis. A crash leaves the store at the previous block, with no repair step on restart.
- **Unconfirmed transactions matter.** The mempool is one pool in Redis that every store of a fleet shares, the
  mirror of the node's mempool, indexed by address and ordered before confirmed history. A wallet sees a payment
  the moment the node takes it.
- **Extended public keys are first class.** Wallets are mostly xpubs, so the store derives their addresses up to an
  exact gap, and keeps a tree of the balances of their addresses in the Redis that the stores of a fleet share.
  Any store answers at once.
- **Bounded resources.** API limits stop one request from monopolising the server, slow event clients are dropped,
  and RocksDB memory has a budget.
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
| No copy of any block | A node that crashed, forgot the store's newest blocks, wrote over them and left them stops the store for good | A reorganisation of any depth from the node's files, and an import that writes nothing for it |
| No resumption of a bootstrap | A bootstrap killed at 90 % starts again | No progress records, no recovery paths to test |

## Where the code is

The table in "The parts and how data flows" lists the main modules. Every module under `src/` opens with a comment
that says what it is for; the Haddock of the package (`haskell-dev docs`, or Hackage) lists them all.
`haskoin-node-files map btc ~/.bitcoin/blocks --tip "$(bitcoin-cli getbestblockhash)"` builds the map of a node's
chain from its files, to compare with the node's best block. For the rest, see [README.md](README.md).

The figures of this page are SVG files in `figures/`. Edit them with any text editor, and keep the colours of [the
table above](#the-colours-of-the-figures).
