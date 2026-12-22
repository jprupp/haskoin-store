# The bootstrap

How a new store gets the whole chain from its node quickly, and what it needs to do so. Read it before starting
a store on an empty database, or to change the build.

## In short

A store with an empty database could import every block of its node in order, as it imports each new block
([block-import.md](block-import.md)). On Bitcoin that takes days. The bootstrap builds the same database from
the node's block and undo files, and never works block by block:

- it reads the node's files in place and never copies them ([shared-files.md](shared-files.md));
- it reads every block, on every core, in no order, and throws what each block says into temporary files that
  are sorted afterwards;
- it matches every spend with the output it spends, in no order;
- what is left unspent is the set of coins, whose count and amount it compares with what the node says of its
  own;
- only then does it write the table files of the database, each from start to end, and the database takes them
  in as they are: no log, no memtable, no compaction.

The node keeps running throughout. The store trusts the node for the rules of the chain: the bootstrap checks
that the files are whole and agree with each other, and that the coins match the node's by count and amount.

The result is the database that importing every block from genesis would leave, key for key, up to the node's
best block when the bootstrap starts. The store then follows the node from there, and can take back any block
the bootstrap wrote, from the node's files, as it takes back a block it imported.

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

`Haskoin.Store.Prepare` decides before the store follows its node. Meanwhile `/health` shows a failing check of
type `preparation`, with a `phase` for each line below but the first (`waiting-for-download`,
`waiting-for-index`, `bootstrap`; `asking` before the node has answered, `waiting-for-node` while it does not):

| The database | The node | What the store does |
| --- | --- | --- |
| has data | any | follows its node from its best block |
| empty | in its initial download | waits for the download to end |
| empty | the genesis block alone | follows from the genesis block |
| empty | a block or more after it, index of coin statistics built | **bootstraps** |
| empty | index of coin statistics being built | waits for the index |
| empty | no index of coin statistics, regtest | follows from the genesis block (seconds there) |
| empty | no index of coin statistics, any other network | stops at once, naming the line `coinstatsindex=1` |

Before this, the store reads the version of its database. A database of another version is refused and the
store stops. One of an older version is deleted when `--replace-old-database` is given, and the store goes on
with an empty database, which is a bootstrap ([block-files.md](block-files.md#a-database-of-another-version)).

The index of coin statistics (`coinstatsindex=1`, in both nodes) lets the node count its coins after a past
block, which the check of the coins needs. The node's `hashblock` over ZeroMQ wakes the waits; they have no
timer.

A bootstrap of Bitcoin takes hours. `/health` shows each step as `step` of the check `preparation`, and the log
has one line as each begins ("The bootstrap is scanning the blocks"). After a bootstrap that did not end,
`rebuild` says why the database is built again. A call that the node refuses, such as `getindexinfo` left out
of its `-rpcwhitelist`, is named with the method in `problem`, and the store asks again every second
(`untilAnswered` of `Haskoin.Store.Node.Rpc`). The whitelist is in the
[README](../README.md#the-nodes-rpc-methods).

**No resumption.** A bootstrap writes the marker `bootstrap-started` in the folder of its network and deletes
it at its end. A bootstrap that stops, or a process killed in the middle of one, leaves the marker. The next
start deletes the database and the temporary files and bootstraps again from nothing.

**A reorganisation deeper than the store keeps.** A store takes back at most 100 blocks. When its node's chain
leaves the store's further below the highest block that the store has been at, its follower writes the marker
`rebuild` in the folder of the network (why, the block and the time), syncs it, and the store stops with status
75. The next start moves the database aside, deletes it, and builds it from nothing as above; `rebuild` of the
check `preparation` says why, and `/health` answers 503 until the store is ready.

**No margin.** The bootstrap ends at the node's best block, not some blocks below it. The store takes back a
block that the bootstrap wrote like one it imported, from the node's files at the places the bootstrap
recorded, so a reorganisation of the end is followed as any other. The check of the coins (step 9) names the
end by its hash, not its height: both nodes keep the statistics of a block their best chain left, and a height
would name another block after such a reorganisation.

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
   transactions), and the fee of each transaction by its number, 8 bytes
   each, which the history rows of the addresses carry.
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
   `addr-tx` and `balance`. The step knows how many transactions the chain has before each block, so it turns
   the place of each funding and of each spend into a transaction number. For each address it sums what each
   number paid and spent, and writes one row for each span of 65,536 numbers, the newest span first, with the
   entries and their amounts ([architecture.md](architecture.md#the-number-of-a-transaction)).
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
   end, whose `bestblock` must be the end. A difference stops the bootstrap,
   with both counts and both amounts, before anything is written to the
   database.
10. **The tables of the coins**: `unspent`, and `addr-out` (the unspent
    outputs of each address), from buckets of the coins sorted in memory.
11. **The blocks**: the rows of each block (its data with the number of its first transaction, its places in
    the node's files, the places of its transactions), of each height, and the table of numbers (`number`: the
    block that holds each first number) (`Haskoin.Store.Bootstrap.Blocks`).
12. **The load**: every table file into its family, then the indexes of
    the tokens of Bitcoin Cash (`Haskoin.Store.Bootstrap.Tokens`, from the
    blocks where tokens may exist, a few million rows written through
    batches), the best block, and the first block file that the follower
    must watch (`LeftForGoodKey`), so that the store's watch of the node's
    files and its check of the chain start there, not at the genesis
    block.

The files of a family share no key and follow each other in key order, so the database puts each at its last
level. A table file is written with the options of its family (`familyTable` of
`Haskoin.Store.Bootstrap.Table`): its prefix, Bloom filter, partitioned index, and RocksDB's default
compression, which the database uses too.

**Why the large tables are written in C.** A Bitcoin bootstrap writes billions of rows, most of them of
`addr-tx` and `spender`. Written one by one from Haskell, each would cost a foreign call and two pinned
strings. The C writer makes each row where its record is, and Haskell works once for each file. The coins and
the blocks, a few hundred million rows, are written row by row from Haskell, with their bytes made at their
size (`unspentValBytes`, `addrOutRowBytes`).

**The genesis block.** The import indexes an output of the genesis block that pays an address. No network has
one (their genesis blocks pay to a public key). A network that had one would stop the bootstrap rather than
give a database that differs from the import's.

## What is checked, and what is trusted

| Claim | Checked by |
| --- | --- |
| The transactions of a block are those of its header | the merkle root of the ids, in the scanner, for every block |
| An undo record is the one of its block | its checksum covers the hash of the block before, for every block; two undo records that the checksum does not tell apart are settled by the content of the block (`Haskoin.Store.Settled.Build.Doubt`) |
| Every input spends an output that exists, once, made no later than its block | the join, for every input |
| The coins are the node's at the end, by count and amount | `gettxoutsetinfo none HASH` of the node's index |
| The headers have their proof of work; the scripts and amounts obey the rules | **not checked, by decision**: the node judged every block |

The check compares a count and an amount, not a hash of every coin: a hash would need each node's own hash
(MuHash3072 on Bitcoin, the EC multiset hash on Bitcoin Cash) in the store. The coins come from the node's own
files, so a coin lost, doubled or mangled shows in one of the two numbers.

`Haskoin.Store.Bootstrap.EqualSpec` builds a database both ways from made-up chains of both networks and
compares every key and value, which proves the C writer of the histories against the merge operator of the
import. `haskoin-store-bench bootstrap 2000 500 4 4096` (`bench/Bootstrap.hs`) times
each step on a made-up chain. The database comes out near 37 bytes a row.

## What it needs

**Disk.** The database at the end, and the temporary files in the folder `bootstrap` beside it. The temporary
files are largest after the join: some 520 GB on Bitcoin (24 bytes for each of 3.7 billion spends,
40 for each of 1.3 billion transactions, 68 for each of 4.2 billion
outputs with an address, 40 for each transaction in the facts of the
blocks, 8 for each output in the flat file of the spenders). Each later
step deletes the files it has read, and writes table files about as large
as their buckets or smaller. The database of Bitcoin, at the 37 bytes a
row measured here, is some 500 to 700 GB; with the files that stay to the
last step (the facts, the spenders and the places of the transactions,
some 90 GB, and the fee of each transaction, which the history of each
address keeps with a spend: 8 bytes for each, some 10 GB), **the peak is
some 0.6 to 0.8 TB on Bitcoin**, beside the node's own files.

**Memory.** The bootstrap plans every step within a budget: half the
memory that the system has available when it starts, or half of what the
limit of the process's control group (a systemd `MemoryMax`) leaves,
whichever is less (`readMachine` of `Haskoin.Store.Settled.Build.Machine`).
**The peak is that budget and about a tenth more.** The fixed share on Bitcoin is about 1 GB (a bit for each
output, and some 100 bytes for each block); a budget of 4 GB or more is advised there.

**What the store keeps afterwards.** The steps take their buffers with
`malloc` on many threads, and the C library keeps much of what is freed. So
the bootstrap ends with a call that gives back to the system every free
page that `malloc` holds (`giveBackFreeMemory` of
`Haskoin.Store.Settled.Build.Machine`), after the build has let go of its
tables and files, and before the store follows its node. Inside the store,
whose threads have arenas of their own, what a thread freed at the end of an
arena other than the main one stays, up to 32 MiB an arena.

## Credit

The first build is ported from haskoin-indexer (MIT licence, (c) Haskoin Developers).
