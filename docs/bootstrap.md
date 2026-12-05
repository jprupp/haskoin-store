# The bootstrap build

How does a new store get the whole chain in an hour, and how does it know
that what it got is right?

## In short

A store that starts from nothing can import every block of its node in
order, as it imports each new block ([block-import.md](block-import.md)):
one batch for each block, one block after the other. That is the slow way
to get a whole chain.

The bootstrap build takes the blocks from a node that already has them,
and never works block by block:

- the block files of the node are read where they are, and never copied
  ([shared-files.md](shared-files.md));
- every block is read twice, on every core, in no order: once for what it
  says, which goes to flat files that are sorted afterwards, and once more
  for the coins that it leaves (one pass for both would write far more
  temporary files);
- every spend is matched with the output that it spends, in no order;
- what is left unspent is the set of coins, whose count and total amount
  are compared with what the node says of its own;
- only then is anything written to the database.

The node keeps running the whole time.

**Status.** There is no bootstrap at the moment. Since 2026-12-05 the
store keeps every index of the chain in its database and follows its node
from the genesis block. The program `haskoin-store-bootstrap`, the run of
the steps one after the other, the settled files and their formats, the
markers that let a stopped bootstrap go on, and the hand-over were
deleted the same day. What stays, compiling and tested, is what a later
bootstrap that writes the tables of the database will need: the map, the
scan and the join of the spends with their kernels in C, the coins, the
flush, the check against the node and the load
(`Haskoin.Store.Bootstrap`), and the memory plans. A bootstrap that stops
will start again from nothing. This page describes the steps as they
were; the files of the steps that wrote only the settled files (the ids
and the addresses) are gone.

The bootstrap ran for both chains, from the folder of a node on the same
machine, and was tested against both nodes; those tests ran the whole
bootstrap, and went with it. The store
trusts the node for the rules of the chain: the bootstrap checks that the
files are whole and agree with each other, and that the coins are the
node's by count and amount, not that the chain obeys the rules.

## Words used here

| Word | What it means here |
| --- | --- |
| **source** | Where the blocks come from: the `blocks` folder of a node on the same machine, read in place and never written. |
| **undo record** | What a node writes beside each block that it connects: the outputs that the block spends, each with its amount, its script, the height of the block that made it and whether a coinbase made it. |
| **spent outputs** | What an undo record says of the outputs that a block spends. |
| **end height** | The height where the bootstrap ends. The best block of the source when the bootstrap first starts, less a margin (100 blocks). It never moves afterwards. |
| **settled files** | Until 2026-12-05, the flat files that held the history up to the end height. They are deleted. |
| **coin** | An output that nothing spends, up to the end height, and that can be spent. |
| **bucket** | One of a few hundred temporary files that records are thrown into by the first bits of a key, so that each can be sorted in memory. |
| **kernel** | A small part written in C, because it does most of the processor work. |
| **tip layer** | Until 2026-12-05, the part of the store that followed the node's chain from the end height, in the database. It is not part of the bootstrap. |

## Why nothing here needs the order of the blocks

An input names the output that it spends by a transaction id and an index.
It does not say how much the output held, what script locked it, nor where
it is. A store that reads blocks in order answers that from the outputs it
has seen so far, one lookup for each of four billion inputs. That lookup is
what makes a sync slow, and what forces the order.

The bootstrap removes it twice:

1. The **spent outputs** come with the block. With the undo record of a
   block, the block is complete by itself: what it spends is written next
   to it. So any core can read any block at any time.
2. **Who spends what** is found by sorting, not by looking up. Each input
   becomes a small record, each record goes to a bucket, and each bucket is
   joined in memory with the transactions that it names.

Every write is then a file written from start to end. Nothing is inserted
at a random place, in a file or in a database.

## The steps

| Step | What it does | What it reads | What it writes |
| --- | --- | --- | --- |
| 1. Files | The node's folder is read in place, and the stamp of its block index kept. | the node's block index | the stamp |
| 2. Map | Finds every block of the files, links them into chains, gives each block its undo record, and fixes the end height. | the first 97 bytes of each block, 17 of each undo record | nothing: the map is held in memory |
| 3. Scan | Reads every block with its undo record. | all the files | `txs.dat`, and temporary files: the start of each transaction id, a record for each input, for each output with an address, for each spend from an address |
| 4. Join | Matches each input with the output that it spends. | the records of the inputs, the starts of the ids | `blocks.dat`, `spenders.dat`, one bit for each output: unspent or not |
| 5. Ids | Gone: sorted the transaction ids into `txids`. | | |
| 6. Addresses | Gone: wrote one record for each address into `addresses`. | | |
| 7. Coins | Reads the unspent outputs from the block files, counts them and adds up their amounts. | the bits, `txs.dat`, the block files | temporary bucket files of coins |
| 7b. Flush | The node is still the instance that the steps read, and flushes its files. | the node's block index | nothing |
| 8. Check | Compares the count and the amount of the coins with the node's. | | |
| 9. Load | Writes the coins and the place of each block to the database. | the bucket files | the database |

Steps 2 to 6 are the first build of
[haskoin-indexer](https://github.com/jprupp/haskoin-indexer), taken into
the store: see "What comes from haskoin-indexer". Nothing runs them one
after the other now: each is a function of the library.

### 1. The files

**The node's folder** is read where it is: `--node-blocks`, or the
folder beside the log that the node's `getrpcinfo` names. The program
needs `--node-rpc`, and checks the folder as the store does
([shared-files.md](shared-files.md)): its first block file starts with
the genesis block of the network, a file holds the node's best block,
and a block index is beside it. A folder that is not found, cannot be
read, or is not the node's stops the program with the same text as the
store, which says what to do. Nothing is copied, and nothing is ever
written, renamed, truncated or locked in the node's folder; the
bootstrap makes no block file. The store that follows the node reads the
same files afterwards.

Why the node's folder, and no other source: the bootstrap needs the undo
record of each block, which holds the height and the coinbase flag of
every output that the block spends; the node's files have them, already
on the machine, and nothing has to be fetched, written or kept twice.
The cost is that the node must run on the store's machine, which the
store needs anyway ([block-files.md](block-files.md)).

The node keeps running, and a node that is killed writes again, after
it starts, the records that it had not flushed. So the steps must read
records that the node never writes over:

1. Before the steps, the caller reads the names of the manifests of the
   node's block index (its stamp). They change at each start of the
   node, and at no other time.
2. After the coins (step 7b), it reads them again: the same names, or
   the node started again while the steps read its files.
3. It asks the node to flush (`gettxoutsetinfo none`, which both nodes
   begin with a flush: `ForceFlushStateToDisk` in `gettxoutsetinfo` of
   `src/rpc/blockchain.cpp` of Bitcoin Core, `FlushStateToDisk` there in
   Bitcoin Cash Node, before its index of coin statistics is asked; a node
   that refuses it while that index is behind is asked again without the
   index). The flush is its own call: nothing of the answer is read, and
   it does not depend on what the check compares.
4. The log of the block index must have grown, in the same manifest: the
   node wrote its block index after its files, and every record that the
   steps read is on the drive where the node keeps it.

Anything else stops the bootstrap before the database is written, and
says to remove the folder of the temporary files and to run it again:
what the steps built from the files must be built again.

The load then names, for the store, the places of the blocks of the
chain up to the end height, in the node's files.

### 2. Map, and the end height

The files hold the blocks in the order in which they arrived, with stale
blocks among them. The map
(`Haskoin.Store.NodeFiles.ChainMap`) links the blocks
by the hash of the block before, and pairs each with its undo record.

The chain of the bootstrap was the chain of the node's best block, which
the program asked the node first, and the end height that chain's tip
less the margin, written down by the first start. That choice was part of
the run of the steps, and is deleted with it.

### 3. Scan

One task for each block file, on every core. A task reads a block file and
its undo file whole. The scanner kernel steps over the fields of each
transaction without building a value, computes its id, and fills arrays of
small records. A second kernel routes each record to the buffer of its
bucket.

The merkle root of the ids of a block must be the one of its header. That
proves every byte of the block that an id covers.

**How the files are read.** Threads that do nothing else read the files,
each whole in one piece of memory outside the heap of the runtime, ahead
of the tasks, through the descriptor (`readStart` of
`Settled.Build.Drive`). The system is told that the file is read from
start to end, and, once it is read, that its pages are not needed: 1.6 TB
pass through a bootstrap of Bitcoin, each byte once in a pass, and the
memory of the system is better kept for the files that the steps write
and read again. A file is unmasked where it is, a piece of 1 MiB at a
time, as soon as the piece is read and while it is in the caches of the
processor (`readStartWith`): unmasked whole after the read, it was one
more pass over 128 MiB of memory for each file. A folder without a key
is not unmasked.

**How the hashes are computed.** A block of Bitcoin costs the scan some
twenty compressions of SHA-256 for each transaction, by the sizes of the
chain: its id twice hashed, its place in the merkle tree, the address keys
of its outputs and of the outputs it spends. A processor with the SHA
instructions does one in 40 ns. Without them, as on the owner's server,
the same core takes 230 ns in plain C (measured here with
`cbits/check/sha256_check.c bench`), and the scan is then mostly SHA-256:
2.6 times the processor time. So the kernel does not hash where it
reads. The transactions of a block wait in a window of 64 for their ids,
a whole window is a subtree of the merkle tree and is hashed level by
level, the address keys of the records wait in a list; and each batch is
hashed eight messages at once with AVX2 (`haskoin_store_sha256d_many`,
`_pairs`, `haskoin_store_sha256_padded` of `cbits/haskoin_store_sha256.h`),
at 54 ns a compression: 4 times faster than one at a time. The checksum
of the undo data of a block is one long message; the scan checks those
of the next 32 blocks together, and keeps the answers from one call of
the kernel to the next (`checked`). With the SHA instructions the
batches change nothing. `HASKOIN_STORE_SHA256=portable`, `avx2` or
`shani` in the environment forces one implementation, for measures.

### 4. Join

The record of an input holds the height of the block that made the output
(from the undo record), the first 8 bytes of the id of the transaction that
made it, the index of the output, and the number of the spending
transaction. The records are grouped by range of height. A task takes one
range, loads the ids of the transactions of that range, and writes the
spender of each output at its place.

The join refuses, and names the spend:

- an input whose block holds no transaction with that id: a **missing
  output**, or a wrong height in the undo record;
- an input whose transaction has no such output;
- an output that has a spender already: a **double spend**;
- a height above the one of the spending block: a **spend before its
  creation** (the scanner refuses it).

What it leaves is one bit for each output of the chain: set when nothing
spends it.

Inside one block, a transaction of Bitcoin Cash may spend an output of a
later transaction: its blocks are sorted by id. The join does not care.

### 5 and 6. Ids and addresses

Both were bucket sorts of hashes, which wrote the settled files `txids`
and `addresses`, and are deleted with them. The id kernel
(`Settled.Kernel.Ids`), the mark kernel of the unspent outputs
(`Settled.Kernel.Mark`) and the plans of their memory stay, for the
tables that a later bootstrap writes.

### 7. Coins

The bits of step 4 say which outputs are unspent. This step needs them,
`txs.dat` and `blocks.dat`, and nothing else of what the steps before it
wrote.

This step reads the
block files once more, one task for each file, read ahead as the scan
reads them. For a block it reads the places of its transactions in
`txs.dat` and gives them with the bits to the coins kernel
(`cbits/haskoin_store_coins.h`). A transaction with no unspent output is
stepped over with no look at its bytes. One with an unspent output is
read, its id is hashed with those of its neighbours, and each such output
becomes a coin.

A coin is what a node holds in its own set: not an output that can never
be spent (`OP_RETURN`, or a script over 10,000 bytes), nothing of the
first block, and not the two coinbases of Bitcoin that later coinbases
with the same id replaced (blocks 91,722 and 91,812).

Each task counts its coins and adds up their amounts; the counts and the
amounts of the tasks add up to those of the set, whatever the order in
which the tasks finish. Nothing of a coin is hashed for the check: see
step 8 for why a count and an amount.

The alternative was to write every output during the scan: four billion
of them for the 160 million that are left. That is about 160 GB written,
on a machine that writes six times slower than it reads: 5.7 minutes of
the drive of the owner's server, against 4.6 minutes to read the 766 GB
of block files again, and the scan is the step that has no time to give.
The scan cannot keep the unspent ones only: it reads the files in no
order, and what is unspent is known after the join. So the block files
are read twice, and the second time must cost its reads and little more.

### 8. Check

The count of the coins and their amount in satoshis are compared with what
the node answers to `gettxoutsetinfo none HEIGHT` (`nodeCoinsOf` and
`coinsAnswer` of `Haskoin.Store.Bootstrap.Node`), when `--node-rpc` is
given. The hash type `none` asks for no hash; the answer's `txouts` and
`total_amount` are the node's count and amount, the amount taken exactly
in satoshis (an amount with more than eight places is refused). The node
needs `-coinstatsindex=1`: without it, it cannot answer for a height of
the past. Its answer names its block at that height (`bestblock`), which
must be the block of the bootstrap: a node on another branch at that
height would count other coins.

A difference stops the bootstrap (`CoinsDiffer`), naming the height, the
node's count and amount and the files' own. Nothing has been written to
the database yet, and every file is kept for a look. A node that does not
answer, or answers with no count, stops it too (`NodeFailed`).

**Why a count and an amount, and not a hash of every coin.** A hash would
say more: two sets with the same count and amount may differ. But the
coins come from the node's own files, and the coins step checks every
spent output against its undo record on the way (see "What is checked,
and what is trusted"): a coin that is lost, doubled or mangled shows in one
of the two numbers. A hash (MuHash3072 on Bitcoin, the EC multiset hash
on Bitcoin Cash) would need the code of both in the store, to say what
the node says for itself, and the node is the judge of its chain here.

A caller that gives no way to ask the node (`nodeCoins` of `Settings`)
gets `Unconfirmed`: the coins are those of the files, and nobody else
agreed.

### 9. Load

The coins are in a few hundred bucket files, by the first bytes of the
transaction id, which is the order of the keys of the database. A bucket
is read whole, sorted, and written as one table file of RocksDB, several
buckets at once. The database then takes the files in as they are, all or
none. The buckets share no key, so each file goes to the last level: no
log, no memtable, no compaction. Each coin is written once.

The key and the value are those of the coins that the import writes:
`UnspentKey` (the outpoint) and `UnspentVal` (the height of the block, the
position of the transaction in it, the amount, the script). The position
says whether a coinbase made the coin: it is 0. So the tip layer, which
spends and restores coins as the import of a block does, finds the coins
of the bootstrap as it finds its own.

The same step writes where each block is (`BlockFileKey`), and the size of
each file (`FileInfoKey`), for every block of the files: those above the
end height too.

### Tokens (Bitcoin Cash)

After the index of the blocks, the same step fills the four token
indexes of the database, which the routes of the tokens and the tip layer
already use: the transactions of each category, its unspent outputs, and
the tokens of each category at each address, under both keys
(`Haskoin.Store.Bootstrap.Tokens`). Only the blocks from the first where
an output may hold tokens are read (`firstTokenHeight` of haskoin-core),
decoded with their undo records (`Haskoin.Store.NodeFiles`), many at once; the bits
of the join say which outputs are unspent. The numbers are those that the
import of the same blocks leaves (`addChainTx` of `Haskoin.Store.Logic`).

Why the database and not settled files: the tokens are a few million
outputs, not billions, and the routes and the tip layer read and write
these indexes today. Why not the blocks before: no block could spend
tokens before, and the node refuses to spend an output with a token
prefix made before (`bad-txns-vin-token-created-pre-activation`); the
import of blocks by the store would index such an output, the bootstrap
does not.

Tested by unit tests of each number (`TokensSpec`).

## What is checked, and what is trusted

How each claim is known, with the words of [README.md](README.md).

| Claim | Source: files of a node | How |
| --- | --- | --- |
| The transactions of a block are those of its header | checked for every block | the merkle root of the ids, in the scanner; tested with a changed byte |
| Every input spends an output that exists, once, made no later than its block | checked for every input | the join; tested on the regtest chains |
| An undo record is the one of its block | checked for every block | its checksum covers the hash of the block before; tested with a changed byte |
| The coins are the node's coins at that height, by count and amount | checked when the node is asked (`--node-rpc`) | `gettxoutsetinfo none HEIGHT`; its tests against both nodes ran the whole bootstrap, and went with it |
| The amount, the script and the coinbase flag of each **spent** output are those of the output | checked for every input | a keyed digest of every output made, spent and left, summed by range of height (`Settled.Kernel.Digest`); a planted false record was named in the tests of the whole bootstrap, which went with it |
| The headers have their proof of work; the scripts, amounts, sizes and lock times of the blocks obey the rules | **not checked, by decision** | the node judged every block: the store does not repeat it |

The undo records are not trusted. The scan adds a keyed digest of each
output that a block makes, and of each output that an undo record
describes, to a sum for the range of heights where the output was made.
The coins step adds the outputs that nothing spends. For each range the
first sum must be the two others. When one is not, the spenders of the
outputs of that range are read again, and the bootstrap stops with the
transaction and the input whose record is false, and what it said. A
script that pays to a public key of 65 bytes is compared by the x of the
key and the parity of its y: that is all the undo data stores of it.

## Measured

These runs measured the program of before, whose steps wrote the settled
files; the program is deleted, and the figures are kept for the steps
that stay.

On the development machine: an AMD Ryzen 9 3900X (12 cores, 24 threads),
31 GB of memory, one encrypted NVMe drive. Release build. The chain is
made up (`bootstrap-chain FOLDER 3000 6000`, in `bench-bootstrap/`): 3,001
blocks of regtest, 7.12 GB of block files and 0.99 GB of undo files in 54
pairs of files, 16.8 million transactions, 33.6 million inputs, 51.0
million outputs to as many addresses, 17.4 million coins at the end.
Every transaction has an unspent output, where one in ten has on a main
network: the coins step works harder here than there. The files were in
the memory of the system, so no step waited for the drive.

The machine was not idle: other builds and test runs shared it, with a
load average of 18 to 28 during these runs, and the four threads of the
second run were not kept for it. Read the times as upper bounds.

The coins were the same in every run, before and after the changes
below: they did not change, only their cost.

**What these runs measured.** They were taken while the coins step hashed
every coin into MuHash3072 (the EC multiset hash on Bitcoin Cash), and
while a step passed the headers through the header chain of haskoin-core.
The store does neither any more, so the figures of the coins step and of
the whole run include work that is no longer done: read them as upper
bounds. The whole-run figures include the step of headers (0.6 s on the
made-up chain, 45 s on the server). The scan, the join, the ids, the
addresses and the load were not measured again.

| Step | 24 threads, 6 GB allowed | 4 cores (`taskset -c 0-3`), 5 GB allowed | Read | Written |
| --- | --- | --- | --- | --- |
| Scan, with the digests | 6.4 s | 12.4 s | 7.47 GB | 2.77 GB |
| Join | 0.6 s | 0.7 s | 0.90 GB | 0.20 GB |
| Ids | 0.5 s | 0.5 s | 0.26 GB | 0.19 GB |
| Addresses | 2.3 s | 3.8 s | 1.88 GB | 1.49 GB |
| Coins | 60.9 s (183.6 at first) | 91.8 s (137 to 244 at first) | 6.71 GB | 1.34 GB |
| Load, table files | 11.4 s (80.0 in batches) | 16.6 s (61 to 128 in batches) | 1.35 GB | 1.13 GB |
| Block index | under 0.1 s | under 0.1 s | | |
| Whole run | 85 s (278 at first) | 128 s (389 at first) | | |
| Most memory of the process | 6.56 GB | 2.49 GB | | |

The 24 threads went over the 6 GB allowed by 9 %: the coins step plans
its tasks from `--memory`, and keeps more than it plans.

The same, as rates inside 4 cores:

| Step | Rate |
| --- | --- |
| Scan | 0.65 GB of block and undo files a second; 1.4 million transactions and 4.1 million outputs a second |
| Join | 48 million inputs a second |
| Addresses | 13 million outputs a second |
| Coins | 189,000 coins a second, 21 µs of one core for each coin; 73 MB of block files a second |
| Load | 1.05 million coins a second; 68 MB written a second |

**What made the coins three times faster.** Three changes, in this order:

1. The load writes one table file of RocksDB for each bucket, sorted by
   the sort kernel, and the database takes them in whole: no log, no
   memtable, no compaction (80 s to 49 s, then 11 s once the sort was no
   longer one of Haskell lists).
2. The coins step reads the id and the outputs of a transaction from its
   bytes, and no longer decodes the inputs with haskoin-core.
3. **No builder for a small byte string.** `+RTS -s` showed 38 kB
   allocated for each coin, and the step no faster with 24 threads than
   with 4. Each `S.encode`, `runPutS` or `toLazyByteString` starts with a
   buffer of about 4 kB, which the runtime takes as a large object, under
   one lock for all the cores: several for each coin, and the cores
   queued there. The bytes of a coin and of its value in the database
   are now made at their size
   (`coinRecordBytes`, `unspentValBytes` of
   `Haskoin.Store.Bootstrap.Coins`; a property checks each against the
   encoder that it replaces). The step went from 129 s to 61 s with 24
   threads, and the load from 49 s to 11 s.

24 threads are only 1.5 times faster than 4 cores in the coins step:
they are 12 cores, the machine was busy, and 6 GB let 12 tasks run at
once.

**Three faults of memory were found by the cap, and fixed.** Each time a
result that was not evaluated kept a whole file alive: the count of the
bytes of a block file (128 MB for each file read), the count of the coins
of a bucket (200 MB for each bucket loaded), and each small record of a
coin as a pinned `ByteString` (4 kB for each coin). No test of this
package runs the steps of this page under a small heap: these three were
found by hand.

### The first bootstrap of Bitcoin, and what it changed

**Measured, 1 December 2026, on the owner's server**: an Intel i5-6500
(4 cores, no SHA instructions, AVX2), 62 GB of memory, one NVMe drive
under LUKS and btrfs that reads 2.75 to 3.4 GB and writes about 470 MB a
second. The machine was not idle: four stores, and two nodes that built
their index of the coin statistics, shared the four cores, and the
bootstrap ran at a low weight. It took 1.74 cores on average.

| Step | Seconds | Read | Written |
| --- | --- | --- | --- |
| Scan | 5,728 | 856 GB | 246 GB |
| Join | 269 | 91 GB | 16 GB |
| Ids | 86 | 34 GB | 17 GB |
| Addresses | 722 | 155 GB | 47 GB |
| Coins | 2,898 | 766 GB | 13 GB |
| Load | 218 | 13 GB | 10 GB |
| Block index | 12 | | |
| **Whole** | **10,110 (2 h 48 min)** | 1,915 GB | 349 GB |

The scan wrote funding records of 28 bytes then. They hold 20 bytes more
since (step 5 and 6): with the 3.7 billion funding records of the chain,
some 74 GB more written by the scan and read by the addresses, an
estimate that no run has measured yet.

The end was block 978,277 with 162,320,628 coins, and their hash was the
one that the node gave for that block (the check then compared a hash;
it now compares the count and the amount). The scan read 150 MB a second and
the coins step 265 MB, from a drive that gives ten times more: the drive
was never what they waited for.

**Why, measured on the development machine** (the chain of 7.5 GB above,
inside 4 cores, every file read from the drive: the pages of the chain
and of the output are dropped before a run with `posix_fadvise`):

- The drive gives 2.6 GB a second to one reader and 3.5 GB to four,
  through the memory of the system or past it (`O_DIRECT`): the same
  rate and the same time of the system, 0.2 s of a core for each GB.
- The scan reads well: 128 MB at a time, through descriptors, ahead of
  its tasks. Its time is its kernel, and without the SHA instructions
  the kernel takes 2.6 times the processor: 87 seconds of processor
  against 34 for the same chain. The server has no SHA instructions.
- The coins step kept 2.5 of its 4 cores busy. It read each block file
  with `Data.ByteString.readFile`: one call of the system that the
  runtime of GHC cannot interrupt, so the next collection, and every
  core with it, waits until the file is read. It gave the coins of a
  whole block to the hash of the set in one call of the same kind, 20 ms
  long. It walked every transaction through lists in Haskell. And it made the
  bytes of each number of a coin from a list: 9 kB of heap for each coin.

**What changed**, each with the same coins before and after:

1. SHA-256 for eight messages at once with AVX2, and a scan kernel that
   hashes in batches (step 3 above).
2. The coins step reads its files ahead as the scan does, into memory
   outside the heap; a C kernel walks the transactions and hashes the
   ids in batches; the bytes of a coin are written where they go.
3. `--bench` shows the seconds of processor and the heap of each step,
   which is how the two above were found.

Inside 4 cores, from the drive, seconds on the clock and of processor:

| Step | Before | After | Before, no SHA instructions | After, AVX2 |
| --- | --- | --- | --- | --- |
| Scan | 10.2 s, 36.3 | 9.5 s, 33.9 | 22.7 s, 87.1 | 12.3 to 16.4 s, 46.0 |
| Join | 0.7 s, 2.3 | 0.5 s, 1.4 | | 0.6 s, 1.5 |
| Ids | 0.5 s, 1.4 | 0.4 s, 1.1 | | 0.4 s, 1.1 |
| Addresses | 3.7 s, 12.9 | 3.2 s, 10.3 | | 3.3 s, 10.4 |
| Coins | 70.1 s, 171 | 28.9 s, 85.5 | | 28.1 s, 86.6 |
| Load | 12.1 s, 37.1 | 5.7 s, 16.1 | | 5.3 s, 15.9 |
| Whole run | 97 s | 50 s | 106 s | 55 s |

As megabytes of block and undo files a second: the scan went from 329 to
between 455 and 607 without the SHA instructions (732 to 786 with them),
and the coins step from 96 to 232. The machine was shared during every
run, so the seconds of processor are the figures to trust. The columns
without the SHA instructions are this machine told not to use them
(`HASKOIN_STORE_SHA256`): its cores are otherwise not those of the
server. Of the processor time of the coins step, three quarters were
then the hash of the coins, which the step no longer computes.

### What this says of the owner's server

**Extrapolated, not measured.** The run of 1 December gives the size of
the work on that machine: 1.74 cores for 5,728 seconds is about 10,000
seconds of processor for the scan, which is also what 87 seconds for 7.5
GB here make of 856 GB. Each line below is that work, changed by what
was measured here, on 4 cores that do nothing else.

| Step | Server, 4 cores to itself | From |
| --- | --- | --- |
| Scan | 22 to 25 minutes | 10,000 s of processor times 46/87 with AVX2, on 4 cores; the drive alone needs 9 minutes for the 246 GB written |
| Join, ids, addresses | 8 to 18 minutes | 1,077 s on 1 December, unchanged; less by as much as they waited for a core |
| Coins | 6 to 9 minutes, less now | 162 million coins, the ids of their transactions, 766 GB read at 2.75 GB a second: 4.6 minutes of the drive at least; the estimate counted the hash of the coins |
| Load | 1 to 2 minutes | 218 s on 1 December, half the processor time since |
| The decryption of the drive | 3 minutes | 2,264 GB through AES-XTS on the same cores, at a guessed 3 GB a second for a core; the figures above do not count it |
| **Whole** | **41 to 58 minutes** | |

**So one hour holds on the server only when the bootstrap has the four
cores**, and then with little room at the worst of these figures. With
the load of 1 December, at 1.74 cores, the same work takes about an hour
and a half: the scan 50 minutes, the coins 13, the rest as it was.

What would give room: the scan is still half SHA-256 on that processor
and half the walk over the bytes, and neither was profiled there; the
join and the addresses were not looked at.

What is not known at all: Bitcoin Cash at scale (its blocks are 220 GB,
its coin set smaller); the node
writing to the same drive during the bootstrap.

### The second round

**Measured, 2 December 2026, on the owner's server**, with the changes
above: 1 h 07 min 33 s, and the coins EQUAL to the node's at block
978,376. The bootstrap had the four cores at a normal weight, beside
the live stores (a load average of 8.9). It used 2.76 cores on average.

| Step | Seconds | Seconds of processor |
| --- | --- | --- |
| Scan | 1,972 | 5,722 |
| Join | 209 | 547 |
| Ids | 75 | 161 |
| Addresses | 458 | 1,358 |
| Coins | 1,112 | 3,055 |
| Load | 71 | 201 |
| Block index | 12 | 13 |

The times of the threads of the scan that `--bench` prints are seconds
on the clock, summed over the threads, and not seconds of processor:
"read 2,442 s" is the time that the readers waited for their reads,
which includes the decryption of the drive by the system; "kernel 7,222
s" is more than the processor time of the whole step, because the
threads waited for a core.

**Where the scan kernel spends its time**, measured on one thread here
(`HASKOIN_STORE_SHA256=avx2`, four files of the made-up chain, the
cycles of each SHA-256 function counted apart): the ids 27%, the
digests of the outputs 23%, the address keys 17%, the merkle tree 12%,
the checksums of the undo records 9%, the walk over the bytes 11%.
No transaction is hashed twice: an id is hashed once, the merkle tree
takes the ids, and no witness id is computed. Each level of the tree under a window of 64 ids is
one batch of AVX2; the few levels above are hashed one pair at a time.

**What changed**, each with the same coins before and after
and the same files (`Settled` and `Store.Bootstrap` specs):

1. SHA-256 with AVX2: the words of the eight blocks are loaded with one
   load for each block and a transposition in registers, where they were
   gathered 4 bytes at a time through memory; the round constants are
   read from a table, where the compiler built each in a register; the
   majority takes one operation less. 66 to 54 ns a compression.
2. The checksums of the undo records, 32 at a time with the batch
   functions, where each was one long hash with the code for one message.
3. The numbers of the files read and written with one load or store:
   GCC compiled the byte loops of `little_endian` to loops of bytes. The
   digest of an output went from 81 to 47 ns.
4. The block files unmasked a piece of 1 MiB at a time as they are read,
   in the caches of the processor (`readStartWith`), and not at all when
   the folder has no key. A cached file of 128 MiB is read and unmasked
   in 30 ms, against 41.
5. The coins step grouped its blocks by file by appending each to the
   end of a list: quadratic. 30,000 blocks took 6 seconds and 40 GB of
   heap; the first block file of Bitcoin holds 120,000 blocks, which
   makes about 100 seconds and 640 GB, close to the 1,100 GB of heap that
   the coins step allocated on the server beyond what its coins explain.

The scan kernel alone, on one thread: 2.66 to 1.90 seconds with AVX2
(29% less), 5.93 to 5.63 with plain C, 1.87 to 1.57 with the SHA
instructions. Inside 4 cores, from the drive, the scan of the made-up
chain (seconds on the clock, then of processor):

| Step | Before, AVX2 | After, AVX2 | Before, plain C | After, plain C |
| --- | --- | --- | --- | --- |
| Scan | 18.7 s, 48.3 | 13.8 s, 37.8 | 25.2 s, 92.7 | 27.3 s, 88.6 |
| Coins | 35.0 s, 98.1 | 34.9 s, 92.3 | 42.0 s, 123.2 | 40.2 s, 122.2 |

The made-up chain has no key in `xor.dat` and early files of 55 blocks:
neither the unmasking of the server nor the quadratic grouping show
here. The machine was shared during the runs.

**Extrapolated, not measured.** The server picks AVX2. A fifth less
processor for the scan is about 1,250 seconds of processor there, 7
minutes at the 2.9 cores that the scan had; the unmasking in the caches
and the linear grouping take 1 to 2 minutes off the scan and the coins.
So the same run should take 57 to 59 minutes: under the hour, with
little margin.

**Not changed, and why:**

- The join and the addresses: their kernels already ask for memory
  ahead (join) or sort in place (addresses); neither was profiled on the
  real chain, which this machine does not have. The addresses step took
  2.5 times as long on the server as haskoin-indexer measured for it
  inside 4 cores of another machine: its sort, which moves records in
  place at places that the caches do not hold, is the first suspect.
- The reads: their time is the time of the drive and of its decryption,
  which the system does on threads outside the unit.

### The third round

The second round left an estimate of 57 to 59 minutes on the owner's
server, too close to the hour. This round looked at the steps after the
scan: the addresses (1,358 seconds of processor), the join (547) and the
ids (161), then at what can run at once. Each change gave the same coins
and the same settled files, byte for byte, on the made-up chain.

**Where the steps after the scan spend their time.** `--bench` now prints
the threads of the join, the ids and the addresses, as it did those of
the scan, and `--keep` keeps the files of each step, so that one step can
be run again alone, from a cold cache. On the made-up chain inside 4
cores, in seconds on the clock summed over the threads: the addresses
read 2.2, mark 0.3, sort 3.2, pack 5.2; the join reads 3.9, indexes 0.5,
joins 0.8; the ids sort 0.6. The join is the time of the drive and, on
the server, of the memory: its kernel takes about 34 ns a spend on one
core here, 47 with four at once, each a miss in a table of 456 MB that
no cache holds.

**What changed:**

1. The sort kernel (`cbits/haskoin_store_sort.c`) starts its digits
   after the bits that every key shares, where the first byte of a bucket
   of the addresses split it in two only; sorts out of place, in a spare
   of 1 MiB that each task holds, every group that fits in it; and sorts
   the groups of 32 records or fewer of those by the first 8 bytes of
   their keys and their ranks, then copies each record once. Four sorts
   at once on four cores: the funding records of the addresses 55 to 49
   ns a record, the records of the ids 38 to 33, the history records 44
   unchanged. The ids plan the spares in their memory
   (`TxidsPlan.planMemory`).
2. The coins run beside the addresses when the memory holds both (step
   7): on the made-up chain inside 4 cores, the addresses and the coins
   took 31.8 seconds one after the other and 31.3 at once (`--memory
   8G`, in a run that held 2.1 GB at most). On the server, the addresses and the
   coins took 1,570 seconds and 4,413 seconds of processor: four cores
   cannot do that in less than 1,103.

`--bench` counts the processor and the heap of the whole process: when
the coins run beside the addresses, the cost that it prints for each
includes the other.

**Tried, and not kept:**

- A spare of 8 MiB, or as large as the bucket: faster for one sort alone,
  no faster with four at once, and memory that a task of the addresses
  does not have.
- Huge pages (`MADV_HUGEPAGE`) for the table of the join, and a pipeline
  of prefetches in its kernel: no gain on this machine, where the table
  misses the caches either way. The server is another processor
  (Skylake, with fewer entries for pages): its setting of transparent
  huge pages is to be read in its next run.
- The join and the ids at once: the ids would have less memory, so more
  passes over their input, and the file of ids, 13 GB on Bitcoin, would
  be on the drive before the records of the join are deleted. With the
  cores already busy on the server, it would gain at most a minute.

**Extrapolated, not measured.** The sorts take some 20 to 30 seconds off
the addresses and the ids; the coins beside the addresses 2 to 6
minutes, as the cores and the drive allow. So the run of the second
round, estimated at 57 to 59 minutes, should take 52 to 56.

**The next suspects:** the packing of the addresses, in Haskell, is the
largest share of their threads (5.2 of 11 seconds); and the join on the
server took four times what its kernel takes here for each spend.

## What comes from haskoin-indexer

haskoin-indexer is prior work of the same authors, under the MIT licence.
Its first build was copied into `Haskoin.Store.Settled` and `cbits/`, not
taken as a dependency.

| Part | State |
| --- | --- |
| The kernels in C (`cbits/haskoin_store_scan`, `route`, `sort`, `spend`, `ids`, `mark`, `sha256`, `room`, `memory`) | as they were, renamed; the address key now reads the token prefix of Bitcoin Cash; the one arena of `malloc`, in a file that only the bootstrap program linked, went with the program |
| `Settled.Build`, `Settled.Files`, `Settled.Kernel`, `Settled.Scan` | as they were, renamed, on the readers of `Haskoin.Store.NodeFiles`; the formats of the settled files, the markers and the address and id steps deleted on 2026-12-05 |
| `Settled.Node.BlocksFolder` | adapted: the walks, the map and the undo data are those of `Haskoin.Store.NodeFiles`, and a folder has the disk magic of its network, so that the files of Bitcoin Cash Node are read |
| The readers of the node's files, the map of the chain (`Haskoin.Store.NodeFiles`) | ported, adapted to both chains |
| `Haskoin.Store.Bootstrap` and its modules | new |

The kernels stay because of the budget of one hour. haskoin-indexer
measured its scan at 1.9 GB a second inside 4 cores, on the whole chain of
Bitcoin. The coins step of this page, which decodes with the pure readers
of haskoin-core, read 29 to 52 MB a second inside 4 cores when it was
measured, with the hash of each coin besides: forty to sixty times less. It can afford that only because it
decodes one transaction in ten on a main network, and "Measured" says
what it still costs.
