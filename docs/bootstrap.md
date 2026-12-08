# The bootstrap

How does a new store get the whole chain from its node quickly, and how
does it know that what it got is right?

## In short

A store that starts with an empty database could import every block of
its node in order, as it imports each new block
([block-import.md](block-import.md)): one batch for each block, one block
after the other. On Bitcoin that takes days.

The bootstrap builds the same database from the node's block and undo
files, and never works block by block:

- the node's files are read where they are, and never copied
  ([shared-files.md](shared-files.md));
- every block is read, on every core, in no order, and what it says goes
  to temporary files that are sorted afterwards;
- every spend is matched with the output that it spends, in no order;
- what is left unspent is the set of coins, whose count and amount are
  compared with what the node says of its own;
- only then are the table files of the database written, each from start
  to end, and the database takes them in as they are: no log, no
  memtable, no compaction.

The node keeps running the whole time. The store trusts the node for the
rules of the chain: the bootstrap checks that the files are whole and
agree with each other, and that the coins are the node's by count and
amount, not that the chain obeys the rules.

The result is the database that the import of every block from the
genesis block would leave, key for key, up to the node's best block when
the bootstrap starts. The store then follows the node from there, and
can take back any block that the bootstrap wrote, from the node's files,
as it takes back a block that it imported. A property test builds both databases from the same
made-up chains of Bitcoin and of Bitcoin Cash and compares every key and
every value (`Haskoin.Store.Bootstrap.EqualSpec`).

## Words used here

| Word | What it means here |
| --- | --- |
| **undo record** | What a node writes beside each block that it connects: the outputs that the block spends, each with its amount, its script, the height of the block that made it and whether a coinbase made it. |
| **end** | The block where the bootstrap ends: the node's best block when the bootstrap starts. |
| **coin** | An output that nothing spends up to the end, and that can be spent. |
| **bucket** | One of a few hundred temporary files that records are thrown into by the first bits of a key, so that each can be sorted in memory and becomes one table file. |
| **table file** | A file of RocksDB's own format (SST), written outside the database and then taken in by it whole (`ingestFilesCF`). |
| **kernel** | A small part written in C, because it does most of the processor work. |

## When a store bootstraps

`Haskoin.Store.Prepare` decides, before the store follows its node, and
says what it does on `/health` meanwhile, in a check of type
`preparation` that fails, with a `phase` for each line below but the
first (`waiting-for-download`, `waiting-for-index`, `bootstrap`; `asking`
before the node has answered, `waiting-for-node` while it does not):

| The database | The node | What the store does |
| --- | --- | --- |
| has data | any | follows its node from its best block |
| empty | in its initial download | waits for the download to end |
| empty | the genesis block alone | follows from the genesis block |
| empty | a block or more after it, index of coin statistics built | **bootstraps** |
| empty | index of coin statistics being built | waits for the index |
| empty | no index of coin statistics, regtest | follows from the genesis block (seconds there) |
| empty | no index of coin statistics, any other network | stops at once, naming the line `coinstatsindex=1` |

Before this table, the store reads the version of its database. A
database of another version is refused, and the store stops; one of an
older version, with `--replace-old-database`, is deleted, and the store
goes on with an empty database, which is a bootstrap
([block-files.md](block-files.md#a-database-of-another-version)).

The index of coin statistics (`coinstatsindex=1`, in both nodes) lets the
node count its coins after a block of the past, which the check of the
coins needs. The waits are woken by the node's `hashblock` over ZeroMQ,
with no timer of their own.

A bootstrap of Bitcoin takes hours. Each of its steps (below) is said on
`/health`, as `step` of the check `preparation`, and in the log, one line
as it begins ("The bootstrap is scanning the blocks"), so that an
operator who reads only the log sees how far it is. A database built
again, after a bootstrap that did not end, says why in `rebuild`. A
node that refuses a call of the preparation, such as `getindexinfo` left
out of its `-rpcwhitelist`, is named with the method refused, in
`problem`, and the store asks again every second.

**No resumption.** A bootstrap writes the marker `bootstrap-started` in
the folder of its network before it starts, and deletes it at its end. A
bootstrap that stops, or a process killed in the middle of one, leaves
the marker; the next start deletes the database and the temporary files,
and bootstraps again from nothing.

**No margin.** The bootstrap ends at the node's best block, not some
blocks below it. A block that the bootstrap wrote is taken back as one
that the store imported, from the node's files at the places that the
bootstrap recorded, so a reorganisation of the end, during the bootstrap
or after it, is followed as any other. The check of the coins (step 9)
names the end by its hash, not its height: Bitcoin Core and Bitcoin Cash
Node keep the statistics of a block that their best chain left, and a
height would name another block after such a reorganisation.

## The steps

`Haskoin.Store.Bootstrap` runs them in this order. The temporary files are
in the folder `bootstrap` of the network, which is deleted at the end.

1. **The end.** The node's best block, and a flush of the node's
   files to the drive (`gettxoutsetinfo none`, which both nodes begin with
   a flush; `nodeFlush` of `Haskoin.Store.Bootstrap.Node`). The blocks up
   to the end are then on the drive, and a node writes later blocks after
   them, never over them.
2. **The map** of the node's files up to the end
   (`Haskoin.Store.NodeFiles.ChainMap`): the blocks are in the files in the
   order in which they arrived, with stale blocks among them, linked by
   the hash of the block before, and each paired with its undo record.
3. **The scan** (`Haskoin.Store.Settled.Build.Scan`), one task for each
   block file, on every core. The scanner kernel
   (`cbits/haskoin_store_scan.c`) steps over the fields of each
   transaction without building a value, computes its id, checks the
   merkle root of each block and the checksum of each undo record, and
   fills arrays of small records: the spends, by the height of the output
   they spend; the row of each transaction, by its id; for each block
   file, the outputs that pay an address (the fundings) and the facts of
   each block (its size, weight, fees, the ids and places of its
   transactions).
4. **The join** (`Haskoin.Store.Settled.Build.Spenders`): each spend is
   placed at its output, which gives the spender of every output in one
   flat file, 8 bytes an output, and one bit for each output that nothing
   spends. It refuses a spend of an output that does not exist, an output
   spent twice, and a spend before its output.
5. **The transactions**: each bucket of transaction rows is sorted and
   written as a table file of `tx` (`Haskoin.Store.Bootstrap.Rows`, C in
   `cbits/haskoin_store_table.c`).
6. **The addresses**: the fundings of each block file are spread, each
   with its spender read from the flat file, to the buckets of their
   addresses; each bucket is sorted and written as table files of
   `addr-tx` (the history of each address) and `balance`.
7. **The spenders**: the flat file of the join, by range of heights, as
   table files of `spender`.
8. **The coins** (`Haskoin.Store.Bootstrap.Coins`): the block files are
   read once more; the coins kernel (`cbits/haskoin_store_coins.c`) steps
   over each transaction with no unspent output, nine in ten on a main
   network, and gives the others' coins. A coin is what a node holds in
   its own set: not an output that can never be spent (`OP_RETURN`, or a
   script over 10,000 bytes), nothing of the genesis block, and not the
   two coinbases of Bitcoin that later coinbases with the same ids
   replaced (blocks 91,722 and 91,812).
9. **The check**: the count of the coins and their amount in satoshis
   against what the node answers to `gettxoutsetinfo none HASH`, of the
   end, whose `bestblock` must be the end. A difference stops the bootstrap, with
   both counts and both amounts, before anything is written to the
   database.
10. **The tables of the coins**: `unspent`, and `addr-out` (the unspent
    outputs of each address), from buckets of the coins sorted in memory.
11. **The blocks**: the rows of each block (its data, its places in the
    node's files, the places of its transactions) and of each height
    (`Haskoin.Store.Bootstrap.Blocks`).
12. **The load**: every table file into its family, then the indexes of
    the tokens of Bitcoin Cash (`Haskoin.Store.Bootstrap.Tokens`, from the
    blocks where tokens may exist, a few million rows written through
    batches), the best block, and the first block file that the follower
    must watch (`LeftForGoodKey`), so that the store's watch of the node's
    files and its check of the chain start there, not at the genesis
    block.

The files of a family share no key and follow each other in the order of
the keys, so the database puts each at its last level. A table file is
written with the options of its family (`familyTable` of
`Haskoin.Store.Bootstrap.Table`): its prefix, its Bloom filter and its
partitioned index, and RocksDB's default compression, which is the
database's too.

**Why the large tables are written in C.** A bootstrap of Bitcoin writes
some 13 billion rows (estimated in `Haskoin.Store.Bootstrap.Table`: 6.5
billion of `addr-tx`, 3.8 billion of `spender`, 1.3 billion of `tx`, 1.1
billion of `balance`, and some 165 million of each of `unspent` and
`addr-out`). Written one by one from Haskell, each costs a foreign call
and two pinned strings. The C writer makes each row where its record is,
and Haskell works once for each file. The coins and the blocks, a few
hundred million rows, are written row by row from Haskell, with their
bytes made at their size: each `encode` starts a buffer of 4 kB, which the
runtime takes under one lock for every core (`unspentValBytes`,
`addrOutRowBytes`; a property checks each against its encoder).

**What is not in the table files.** The import indexes an output of the
genesis block that pays an address; no network has one (their genesis
blocks pay to a public key), and a network that had one would stop the
bootstrap at once rather than give a database that differs from the
import's.

## What is checked, and what is trusted

| Claim | How it is known |
| --- | --- |
| The transactions of a block are those of its header | the merkle root of the ids, in the scanner, for every block |
| An undo record is the one of its block | its checksum covers the hash of the block before, for every block; two undo records that the checksum does not tell apart are settled by the content of the block (`Haskoin.Store.Settled.Build.Doubt`) |
| Every input spends an output that exists, once, made no later than its block | the join, for every input |
| The coins are the node's at the end, by count and amount | `gettxoutsetinfo none HASH` of the node's index; tested against both nodes (`StartSpec`) |
| The database is the one that the import would leave | the property of `EqualSpec`, on made-up chains of both networks, every family compared key for key |
| The headers have their proof of work; the scripts and amounts obey the rules | **not checked, by decision**: the node judged every block |

Why a count and an amount, and not a hash of every coin: a hash would say
more, but would need the hash of each node (MuHash3072 on Bitcoin, the EC
multiset hash on Bitcoin Cash) in the store, and the coins come from the
node's own files: a coin lost, doubled or mangled shows in one of the two
numbers.

## What it costs

**Measured, 6 December 2026**, on the development machine (AMD Ryzen 9
3900X, NVMe drive), release build (`haskoin-store-bench bootstrap 2000
500 4 4096`, `bench/Bootstrap.hs`), inside four cores (`AllowedCPUs=0-3`),
load average 1.2. The chain is made up: 2,000 blocks of 501 transactions,
one input and two outputs each, to a million addresses; every transaction
leaves an unspent output, where one in ten does on a main network. The
files were in the memory of the system.

| Step | Seconds | Rows | Rows a second |
| --- | --- | --- | --- |
| Map | 0.01 | | |
| Scan | 1.17 | | 0.86 million transactions |
| Join | 0.03 | | 33 million spends |
| `tx` | 0.10 | 995,000 | 10 million |
| `addr-tx` and `balance`, with the spread | 0.48 | 3,981,000 | 8.3 million |
| `spender` | 0.09 | 993,000 | 11 million |
| Coins, read again | 0.60 | | 1.7 million coins |
| `unspent` and `addr-out` | 2.67 | 1,990,000 | 0.75 million |
| Blocks | 0.17 | 7,985 | |
| Load | 0.26 | 7,967,000 | (a few files: not a rate of rows) |
| **Whole** | **5.6** | 7,967,000 | |

The process held 4.5 GB of memory in all for a budget of 4 GB, with the
bench's own made-up chain in the same process. The database was 295 MB:
37 bytes a row.

**Estimated beforehand: a bootstrap of Bitcoin on the owner's server.**
The scan, the join and the coins read again are kernels that ran there
on 2 December 2026, inside four shared cores: 1,972, 209 and 1,112
seconds. The tables are the rows estimated above at the rates
measured here, and that server is assumed 1.5 times slower than this
machine:

| Step | Minutes |
| --- | --- |
| Scan | 30 to 35 |
| Join | 3 to 4 |
| `tx` | 2 to 4 |
| `addr-tx` and `balance` | 15 to 25 |
| `spender` | 6 to 9 |
| Coins, read again | 17 to 19 |
| `unspent` and `addr-out` | 6 to 11 |
| Blocks | 3 to 6 |
| Load | 1 to 3 |
| **Whole** | **85 to 115** |

So the bootstrap misses the hour by this estimate. The three largest
costs are the scan, the history of the addresses and the coins read
again; the first and the third were measured on the server, the second
only here, from a made-up chain.

**Measured, 7 December 2026: the main networks, on the owner's server.**
The server has four cores and 62 GB of memory, and other stores and nodes
ran on it meanwhile; systemd held the store to 16 GB of memory and two
and a half cores, with a low weight for its disk reads and writes.

| | Bitcoin | Bitcoin Cash |
| --- | --- | --- |
| Up to block | 979,151 | 980,655 |
| Coins left unspent | 161,596,061 | 58,786,760 |
| Time | 2 hours 54 minutes | 51 minutes |
| Memory of the process, at most | 5.9 GB | 7.1 GB |
| Disk beside the node's files, at the peak | 569 GB | not measured |
| Disk afterwards | 352 GB | not measured |
| Healthy after the end | 3 minutes | 31 seconds |

So Bitcoin took half as long again as the estimate above, on a machine
that it shared and under those limits, and less disk than estimated
below: the database is 352 GB, where 37 bytes a row gave 500 to 700 GB.
The steps were not timed apart.

## What it needs

**Disk** (estimated; the run above measured 569 GB at the peak and 352 GB
afterwards on Bitcoin). The database at the end, and the temporary files in
the folder `bootstrap` beside it. The temporary files are largest after
the join: some 520 GB on Bitcoin (24 bytes for each of 3.7 billion spends,
40 for each of 1.3 billion transactions, 68 for each of 4.2 billion
outputs with an address, 40 for each transaction in the facts of the
blocks, 8 for each output in the flat file of the spenders). Each later
step deletes the files it has read, and writes table files about as large
as their buckets or smaller. The database of Bitcoin, at the 37 bytes a
row measured here, is some 500 to 700 GB; with the files that stay to the
last step (the facts, the spenders and the places of the transactions,
some 90 GB), **the peak is some 0.6 to 0.8 TB on Bitcoin**, beside the
node's own files.

**Memory.** The bootstrap plans every step within a budget: half the
memory that the system has available when it starts, or half of what the
limit of the process's control group (a systemd `MemoryMax`) leaves,
whichever is less (`readMachine` of `Haskoin.Store.Settled.Build.Machine`).
**The peak is that budget and about a tenth more**: measured, 4.5 GB in
all for a budget of 4 GB, above. The fixed share on Bitcoin is about 1 GB
(a bit for each output, and some 100 bytes for each block); a budget of 4
GB or more is advised there.

**What the store keeps afterwards.** The steps take their buffers with
`malloc` on many threads and free them at the end of each task, and the C
library keeps much of what is freed: a store that served after a
bootstrap would hold it as long as it ran. So the bootstrap ends with a
call that gives back to the system every free page that `malloc` holds
(`giveBackFreeMemory` of `Haskoin.Store.Settled.Build.Machine`, called
at the end of `bootstrap`, after the build has let go of its tables and
files, and before the store follows its node). The bootstrap run as a
program by itself, with one arena of `malloc` (an arena is a pool of
memory; the C library gives each thread its own by default), held 1,414
MiB after a whole build of testnet4 on 24 cores without the call, and
375 MiB with it, against 329 MiB for a start on the built database.
Inside the store, whose threads have arenas of their own, the call gives
back less: what a thread freed at the end of an arena other than the
main one stays, up to 32 MiB an arena. That was not measured inside the
store.

## What is still to measure

- The minutes of each step of a bootstrap of Bitcoin (the store says each
  step on `/health` and in its log): the run above timed the whole only.
- The disk of a bootstrap of Bitcoin Cash, at its peak and afterwards.
- A bootstrap on a machine that the store has to itself.

## What comes from haskoin-indexer

haskoin-indexer is prior work of the same authors, under the MIT licence.
Its first build was copied into `Haskoin.Store.Settled` and `cbits/`, not
taken as a dependency: the scanner, the router, the sort, the join and
the coins kernels, the plans of the memory, and the readers of the node's
files (`Haskoin.Store.NodeFiles`), adapted to both chains. Its SHA-256
kernel moved to haskoin-core (`Haskoin.Crypto.Hash.Kernel`, the header
`haskoin_sha256.h` that the kernels here include);
`HASKOIN_SHA256=portable`, `avx2` or `shani` in the environment forces one
implementation, for measures. The table writer
(`Haskoin.Store.Bootstrap.Table`) and the steps after the join are new.
