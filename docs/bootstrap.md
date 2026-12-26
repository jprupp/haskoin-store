# The bootstrap

How a new store gets the whole chain from its node quickly, and what it needs to do so. Read it before starting
a store on an empty database, or to change the build.

## In short

A store with an empty database could import every block of its node in order, as it imports each new block
([block-import.md](block-import.md)). On Bitcoin that takes days. The bootstrap builds the same database from
the node's block and undo files, and never works block by block:

- it reads the node's files in place and never copies them ([shared-files.md](shared-files.md));
- it reads every block once, on every core, in no order, and throws
  what each block says into temporary files that are sorted afterwards;
- it matches every spend with the output it spends, in no order;
- what is left unspent is the set of coins, whose count and amount it compares with what the node says of its
  own;
- only then does it write the files of the folder, each once, and last the manifest that names them: no log, and
  nothing to compact.

The node keeps running throughout. The store trusts the node for the rules of the chain: the bootstrap checks
that the files are whole and agree with each other, and that the coins match the node's by count and amount.

The result is the database that importing every block from genesis would leave, up to the block 100 below the node's
best block when the bootstrap starts. The store then imports those last 100 blocks one by one, as it imports any new
block, and follows the node from there. Those 100 blocks make its recent layer
([architecture.md](architecture.md#the-database-a-folder-of-flat-files)), which is what lets it take back a block.

## Words used here

| Word | What it means here |
| --- | --- |
| **undo record** | What a node writes beside each block that it connects: the outputs that the block spends, each with its amount, its script, the height of the block that made it and whether a coinbase made it. |
| **end** | The block where the bootstrap ends: the block 100 below the node's best block when the bootstrap starts. |
| **coin** | An output that nothing spends up to the end, and that can be spent. |
| **bucket** | One of many temporary files that records are thrown into by the first bits of a key, so that each can be sorted in memory and written, in the order of the keys, to a table of the folder. |
| **manifest** | The text file of the folder that names its files. A folder has a database only once its manifest is written. |
| **kernel** | A small part written in C, because it does most of the processor work. |

## When a store bootstraps

`Haskoin.Store.Prepare` decides before the store follows its node. Meanwhile `/health` shows a failing check of
type `preparation`, with a `phase` for each line below but the first (`waiting-for-download`,
`waiting-for-index`, `bootstrap`; `asking` before the node has answered, `waiting-for-node` while it does not):

| The database | The node | What the store does |
| --- | --- | --- |
| has data | any | follows its node from its best block |
| empty | in its initial download | waits for the download to end |
| empty | at most 100 blocks after the genesis block, with or without the index of coin statistics | follows from the genesis block |
| empty | more than 100 blocks, index of coin statistics built | **bootstraps** |
| empty | more than 100 blocks, index of coin statistics being built | waits for the index |
| empty | more than 100 blocks, no index of coin statistics, regtest | follows from the genesis block (seconds there) |
| empty | more than 100 blocks, no index of coin statistics, any other network | stops at once, naming the line `coinstatsindex=1` |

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

**A reorganisation deeper than the store keeps.** A store takes back at most 100 blocks, the ones of its recent
layer. When its node's chain leaves the store's more than 100 blocks below the highest block that the store has been
at, its follower writes the marker `rebuild` in the folder of the network (why, the block and the time), syncs it,
and the store stops with status 75. The next start moves the database aside, deletes it, and builds it from nothing
as above; `rebuild` of the check `preparation` says why, and `/health` answers 503 until the store is ready.

**The margin of 100 blocks.** The bootstrap ends 100 blocks below the node's best block, so that the store holds a
recent layer of 100 blocks before it serves, and can take back a block with no file to read. The 100 blocks above are
imported one by one when the bootstrap ends. The check of the coins (step 9) names the end by its hash, not its height:
both nodes keep the statistics of a block their best chain left, and a height would name another block after a
reorganisation.

## The steps

`Haskoin.Store.Bootstrap` runs them in this order. The temporary files are
in the folder `bootstrap` of the network, which is deleted at the end. The folder of the database, `db`, has no
manifest until the last step, so a bootstrap that stops leaves no database.

1. **The end.** The block 100 below the node's best block, and a flush of the node's
   files to the drive (`gettxoutsetinfo none`, which both nodes begin with
   a flush; `nodeFlush` of `Haskoin.Store.Bootstrap.Node`). The blocks up
   to the end are then on the drive, and a node writes later blocks after
   them, never over them.
2. **The map** of the node's files up to the end
   (`Haskoin.Store.NodeFiles.ChainMap`): the blocks are in the files in the
   order in which they arrived, with stale blocks among them, linked by
   the hash of the block before, and each paired with its undo record.
3. **The scan** (`Haskoin.Store.Settled.Build.Scan`), one task for each block file, on every core. The scanner kernel
   (`cbits/haskoin_store_scan.c`) steps over the fields of each transaction without building a value, computes its id,
   checks the checksum of each undo record, and fills arrays of small records: the
   spends, by the height of the output they spend, each with the transaction that spends; the row of each transaction,
   by its id; the address records, one for each output that pays an address and one for each input that spends such an
   output, which the undo record gives; and the counts of each block
   (its size, fees and outputs). The map says how many transactions the chain has before each block, so the scan
   also writes the `txs` table of the database as it goes, the id and the place of each transaction at the place of
   its number, and the records that the index of the ids is made of. Each scan writes the spends that it finds
   to one file of its own, from start to end, in pieces of one range of heights each; where the pieces of a
   range are stays in memory for the join. Each task reads its own files, past the cache of the system where the
   file system allows it, so that they do not push the temporary files out of it.
   An address record has all that the history of its address needs, in 28 bytes: the key that stands for the
   address in the database, which the kernel makes with the seed of the table, chosen before the scan; the tx
   number; the amount; and, for an output, its position among the outputs of its block. The scans put the
   records in buckets of keys, one file for each bucket, which all of them share. There is a bucket for each
   share of the memory that one task of step 6 has, as far as the limit of open files allows.
   No later step reads the blocks for the addresses or the coins, so the scan also keeps what the address records
   lack: the outputs with a token prefix of Bitcoin Cash, with their scripts, and the others that a node holds as
   coins and that pay no address.
4. **The join** (`Haskoin.Store.Settled.Build.Spenders`), one range of heights for each task: each spend is
   placed at its output, which gives the spender of every output in one flat file, 8 bytes an output, and one
   bit for each output that nothing spends. It refuses a spend of an output that does not exist, an output spent
   twice, and a spend before its output.
5. **The blocks, transactions and spenders** (`Haskoin.Store.Bootstrap.Blocks`): the `blocks` table, one record
   for each height, from the counts of the scan, with the places of the block and its undo record in the node's
   files; the `txs` table, which is the file of the scan, moved to the folder of the database; the `txids` index,
   made on every core from the records that the scan wrote, at the same time as the `blocks` table; and the `spenders`
   table, which is the file of the join, moved too.
6. **The addresses** (`Haskoin.Store.Bootstrap.Rows`), one bucket of address records for each task: a bucket waits
   until the memory that the tasks share has room for it. The records of a bucket are put in their order while they are
   unpacked (`Haskoin.Store.Settled.Kernel.Addresses`): each goes to a small group by the first bits of its key, then a
   table finds the address of each record of a group, so that only the addresses are sorted, not the records. The
   records of one address mostly come in the order of the chain, as the scan wrote them; where they do not, their
   runs are merged. For each address the step then sums what each number paid and spent, and makes one balance record
   and one history row for each span of 65,536 numbers, the newest span first, with the entries and their amounts
   ([architecture.md](architecture.md#the-number-of-a-transaction)).
   The buckets are in the order of the keys, and each is a part of the `addresses` table: the tasks write their parts
   at the same time, each at its place in the file. Every file is read from start to end; nothing is looked up for
   one record.
7. **The coins** (`Haskoin.Store.Bootstrap.Coins`): step 6 also finds the coins, since it sees every output that pays
   an address, and the join left one bit for each output that nothing spends. A coin is what a node holds in its own
   set: not an output that can never be spent (`OP_RETURN`, or
   a script over 10,000 bytes), nothing of the genesis block, and not the two coinbases of Bitcoin that later
   coinbases with the same ids replaced (blocks 91,722 and 91,812). The tasks of step 6 write each coin to a file of
   its range of tx numbers. Then one task for each range reads its piece of the `txs` table and writes the records of
   its coins to buckets by their keys; the coins that pay no address are only counted, for the check:

   | What the record of a coin has | Where it comes from |
   | --- | --- |
   | The key of the address, the tx number, the amount | the address record of step 3 |
   | The transaction id | the `txs` table of step 5, read in one piece for each range |
   | The index of the output in its transaction | its position in the block, less that of the transaction's first output, which `txs` has |
   | The script, when it says more than the address | the scripts that the scan kept |

   Each bucket is then sorted in memory (`Haskoin.Store.Bootstrap.KeyBuckets`) and is a part of the `coins` table,
   written like those of the addresses. There is no table of unspent outputs: an output is unspent if its slot in
   `spenders` is empty.
8. **The tokens** (`Haskoin.Store.Bootstrap.Tokens`, Bitcoin Cash only): from the outputs with a token prefix that
   the scan kept, and the transaction that spends each, which the `spenders` table has. They are counted by category
   and address in step 7, one block file at a time, so that the outputs are not in memory together. This step writes
   the counts to the `tokens` table, in the order of the keys. The ids of the transactions that the rows carry
   are read from `txs`. No block is read again.
9. **The check**: the count of the coins and their amount in satoshis
   against what the node answers to `gettxoutsetinfo none HASH`, of the
   end, whose `bestblock` must be the end. A difference stops the bootstrap,
   with both counts and both amounts, before the manifest is written.
10. **The manifest**: the end block as the step of the folder, the count of each table, the bound of `spenders`, and
    the tags: the version of the layout, the node's folders, and the first block file that the follower must watch
    (`left-for-good`), so that the store's watch of the node's files and its check of the chain start there, not at
    the genesis block. Writing it commits the folder. The temporary files are then deleted.

Every table is written once, in the order of its keys.

**The genesis block.** The import indexes an output of the genesis block that pays an address. No network has
one (their genesis blocks pay to a public key). A network that had one would stop the bootstrap rather than
give a database that differs from the import's.

## What is checked, and what is trusted

| Claim | Checked by |
| --- | --- |
| An undo record is the one of its block | its checksum covers the hash of the block before, for every block; two undo records that the checksum does not tell apart are settled by the content of the block (`Haskoin.Store.Settled.Build.Doubt`) |
| Every input spends an output that exists, once, made no later than its block | the join, for every input |
| The coins are the node's at the end, by count and amount | `gettxoutsetinfo none HASH` of the node's index |
| The headers have their proof of work, and the merkle root of their transactions; the scripts and amounts obey the rules | **not checked, by decision**: the node judged every block |

The check compares a count and an amount, not a hash of every coin: a hash would need each node's own hash
(MuHash3072 on Bitcoin, the EC multiset hash on Bitcoin Cash) in the store. The coins come from the node's own
files, so a coin lost, doubled or mangled shows in one of the two numbers.

`Haskoin.Store.Bootstrap.EqualSpec` builds a database both ways from made-up chains of both networks and
compares every record, which proves the records of the bootstrap against the steps of the import.
`haskoin-store-bench bootstrap 2000 500 4 4096` (`bench/Bootstrap.hs`) times each step on a made-up chain.

## Checking the files of the database

`haskoin-store --check-database` reads the files of the database and compares each with the checksum that the
manifest holds of it. It prints a line for each damaged file and a last line with the result: the files and size
checked, or that the database must be built again. It exits 0 when every file is sound and 1 otherwise. It starts no
node, Redis or web server and needs none of their settings; it only reads, so it is safe beside a running store.
Give `--dir` and, for one network, `--net`; without `--net` it checks the database of each network in `--dir`.

A running store makes the same comparison only when it merges files: each file is checked before it is read to be
written anew. If one is damaged, the store writes nothing, says which file it is, and stops with status 78, which
systemd does not start again. It checks nothing when it starts or answers a request.

A damaged file is not repaired. Stop the store, delete the `db` folder of the network, and start the store, which
builds the database again from the node's files, as above.

The check covers the files that are written once and never changed (`.idx`, `.dir`, `.run`, `.keys`). It does not
cover a file that is changed in place (the arrays, the slots and the undo list): a damage there is not found. It
checks the files as they are now, and says nothing of what the store read before.

## What it needs

**Disk.** The database at the end, and the temporary files in the folder `bootstrap` beside it. The temporary files
are largest when the join ends. Measured on Bitcoin at block 981,298 (December 2026): 296 GB at the most, read once
a minute, and 193 GB for the finished database. The temporary files take about 14 bytes for each of 3.7 billion
spends, about 20 for each of 7.9 billion address records, 55 for each of 1.3 billion transactions in its table and
the records of the index, and 8 for each output in the flat file of the join; these counts are rounded up. The
spends and the address records are packed on the drive
(`Haskoin.Store.Settled.Build.Packed`): a number is written as its step from the one of the record before, in as
few bytes as it needs. Each step deletes the files that no later step reads, and writes table files about as
large as their buckets or smaller.
The peak is the temporary files at their largest, beside the node's own files.

**Memory.** The bootstrap plans every step within a budget: half the
memory that the system has available when it starts, or half of what the
limit of the process's control group (a systemd `MemoryMax`) leaves,
whichever is less (`readMachine` of `Haskoin.Store.Settled.Build.Machine`).
A build plans with no more than 1 GiB and 320 MiB for each core (`folderMemory`), 8.5 GiB on 24 cores, or 4 GiB with
fewer than 10 cores: more would not keep the cores busier.
**The peak is that budget and about a tenth more**, in the scan and the join; the later steps plan with less
(`Haskoin.Store.Bootstrap` has the formula of each). The fixed share on Bitcoin is about 1 GB (a bit for each
output, and some 100 bytes for each block); a budget of 4 GB or more is advised there.
No step looks up single records in a large file, so none depends on a page cache that holds one.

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
