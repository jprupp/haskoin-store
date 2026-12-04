# The block files

How the store reads the blocks that it imports in the block files of its
node, why it never writes one, and what the database says of them. The
code is `Haskoin.Store.BlockFiles` (the reader) and
`Haskoin.Store.Database.BlockIndex` (what the database says of the
files). How the store finds a block in the node's files, and why a crash
of the node cannot make it read the wrong bytes, is in
[shared-files.md](shared-files.md). This page describes the code; it is
not part of the package.

## In short

A node keeps every block of its chain, and the coins that each block
spent, in block files: `blk*.dat` for the blocks and `rev*.dat` for the
coins spent, with an `xor.dat` key on Bitcoin Core. The store keeps no
block files: it reads the node's where they are, and never writes there.
The database says where each block and its undo record are in them, and
a raw block is one read of a file.

**One type, which cannot write.** `BlockReader` reads records at their
places and has no function that writes; `openNodeReader` opens a node's
folder for reading only, and never writes, renames, truncates or locks
anything there. No module of the program creates, extends, cuts or
removes a `blk`, `rev` or `xor.dat` file.

## Words used here

The shared words (store, node, the chain, the tip) are in
[README.md](README.md).

| Word | What it means here |
| --- | --- |
| **block file** | A file `blkNNNNN.dat` of the node's folder: blocks, one after another, in the order in which the node wrote them. |
| **undo file** | A file `revNNNNN.dat`: for each block, the coins that it spent. |
| **record** | One block in a block file, or the coins of one block in an undo file, with the few bytes that frame it. |
| **undo data** | The coins that a block spent: for each, its amount, its script, the height of its block and whether a coinbase made it. It is what it takes to undo the block. |
| **place** | Where a record is: the number of its file, where it starts, and how long it is. |
| **the index** | The places of the records of every block, in the database. |

## What is stored where

| What | Where |
| --- | --- |
| Each block, as the node wrote it | a record of a block file of the node |
| The coins each block spent | a record of the undo file of the same number, in the node's folder |
| The key that masks the files (Bitcoin only) | the node's `xor.dat`, 8 bytes |
| The place of the records of each block | the database, key `0x17` and the hash, in the column family of the blocks |
| The node's folder: its `blocks` folder and its block index, as absolute paths | the database, key `0x1a` (`BlockModeKey`) |
| Everything else of the store | the database, as before |

A block record is four bytes of magic, the length of the block, and the
block. An undo record is the magic, the length, the undo data, and a
checksum of 32 bytes over the hash of the parent block and the undo data.
The bytes are read by `Haskoin.Store.NodeFiles`, which knows the records
of both nodes. Where the nodes differ:

| | Bitcoin Core 32.1 | Bitcoin Cash Node 29.2.0 |
| --- | --- | --- |
| The magic | the magic of the network | a disk magic of its own (`diskMagic`) |
| The mask | every byte, with the key of `xor.dat` | none, and no `xor.dat` |

## Read, never written

The node's files are the node's. It writes them, prunes them and
reindexes them, and a byte that the store changed would be a block that
the node no longer has, or a chain that it cannot start from. So the
store only reads, and the type of the reader says so: there is nothing
in `Haskoin.Store.BlockFiles` that a writer could call.

**Why not a copy of the store's own.** A store could take each block over
the node's RPC and keep it in files of its own, so that it would not
need the node's. That was rejected:

- it keeps the chain twice on one machine: hundreds of gigabytes, for
  bytes that the node already has;
- it has to sync its files to the disk before the database names them,
  two syncs for each block, and to repair at its start what a crash left
  half written;
- the node's files hold all that the store needs, in the format that the
  bootstrap reads anyway ([bootstrap.md](bootstrap.md)).

**Why not the blocks in RocksDB.** A raw block made again from its
transactions in the database is slower than one read of a file (see
"The benchmark"), and a database that held the undo data too would hold
the chain twice, as a copy would.

**What it costs.** The node must run on the store's machine, and its
`blocks` folder must be readable by the store's user. Otherwise the store
and the bootstrap do not start, and say which folder they tried and what
the operator can do: give the folder with `--node-blocks`, and run the
store as the node's user or give the store's user read access
(`describeDecision` of `Haskoin.Store.Node.Locate`; the permissions of
each node are in [shared-files.md](shared-files.md), "File
permissions"). A node on another machine meets the same refusal.

**The tests.** Tests and benchmarks that need the files of a made-up
chain write them with a writer of their own, in the code of the tests
(`Haskoin.Store.Integration.BlockWriter`), byte for byte as a node writes
them, and read them through `BlockReader`, as the store reads a node's.
That writer syncs nothing and repairs nothing: nothing there has to
survive a crash.

## Opening the folder

`openNodeReader` takes the folder that `Haskoin.Store.Node.Locate`
checked to be the node's, and refuses:

- a folder that is not there (`FolderMissing`);
- on Bitcoin, a folder without `xor.dat` (`KeyMissing`), which every
  node of Bitcoin Core 28 or later makes, or with a key of the wrong size
  (`BadKey`);
- a network of Bitcoin Cash made by hand, whose disk magic is not known
  (`NoDiskMagic`).

It opens no file then. A file is opened for reading the first time that
a record of it is read, so the files that the node makes later are read
as well as those that it had.

## The places

The follower finds each new block in the node's files through its watch
(`Haskoin.Store.Node.Watch`), reads it there and checks it
([shared-files.md](shared-files.md), "Finding a block"). It then imports
the block with the places that the watch found (`importBlockAt` of
`Haskoin.Store.Logic`), and the places of the block and of its undo
record (`blockFileOps`) go into the batch of the block, with everything
else that the block writes. So the database never names the places of a
block that it does not have, and has the places of every block that it
imported: both are in one write.

The genesis block has no undo record, as in the nodes. On a
reorganisation nothing changes: the records of a reverted block stay in
the node's files, and its places in the database; a block imported again
is given its places again, as the node has them.

A bootstrap writes the places of the blocks up to its end height in the
same index, and those of the settled files (`blocks.dat`) name the same
folder ([bootstrap.md](bootstrap.md)). The database records that folder
(`settleBlockMode`): a start that would read another is refused, and
nothing is changed (`ModeChanged`), since every place is of the first
folder. Name the recorded folder with `--node-blocks` if it is still the
node's; a folder that moved, or was made again, needs a new bootstrap.

## Reading

- `readBlockBytes` reads the block at a place, unmasked, or nothing if
  the file does not hold all of it. It checks no hash: the caller does.
- `readUndoData` reads the undo record at a place, and checks its
  checksum against the hash of the parent of its block.
- A raw block (`getRawBlock` of `Haskoin.Store.Database.BlockIndex`,
  for `/block/:hash/raw` and the other raw blocks) is one read at the
  block's place, and leaves the reader only if its header hashes to the
  block asked for. The node may have written other blocks over a place
  after a crash: the reader then asks the follower where the block is
  now, and reads it there or answers that it is not found
  ([shared-files.md](shared-files.md), "In the store"). The check costs
  a double SHA-256 of 80 bytes for each read.

**Many readers.** A reader reads with `pread` on a descriptor open for
reading, which every thread shares, so no lock is held across a read of
the disk; two threads that open one file at once keep one descriptor.
Nothing in the store writes the files, so no read of the store waits for
a write of the store. The node does write them, and what that means for a
place that the database named is in [shared-files.md](shared-files.md).

## What changed for the database

Version 25 of the database brought the places of the blocks in block
files; version 26 records the node's folder that they are in
([shared-files.md](shared-files.md)). The store converts no database of
another version: it refuses one when it starts, says to remove it or to
point the store at a new data directory, and changes nothing in it
(`Haskoin.Store.Database.Version`).

## How it is tested

| Test | What it holds |
| --- | --- |
| `Haskoin.Store.BlockFilesSpec` | On both chains, in a folder written as a node writes it, over several files: every block and its undo data come back. Eight threads read at once and share the descriptors. A folder that the test made read-only is read, and nothing in it changes: its names, and the sizes, the bytes and the times of its files. A folder that is gone is refused, and on Bitcoin one without its key. In a store, every block that it imports is served from its places, the same after a reorganisation, whose reverted block keeps its places. |
| `Haskoin.Store.IntegrationSpec` (`blockFilesTest`) | Against a real node of each chain, after blocks that spend coins and a reorganisation of the tip: every block of the main chain has the place of the record that the node wrote for it, every one but the genesis block that of its undo record, which reads back with its checksum; the reverted block keeps its places; and the raw-block routes give what `getblock HASH 0` gives. |
| `Haskoin.Store.Database.VersionSpec` | A database of another version is refused and left as it was; the folder is recorded for a new database, and a change of it is refused, untouched. |

## The benchmark

`haskoin-store-bench rawblock [TXS [READS [DIR]]]` (`bench/RawBlock.hs`)
imports a block of TXS transactions (7,000 by default, about 1.6 MB)
into two databases: one that reads block files, written first by the
writer of the tests as a node would write them, and whose import records
the places of the records; and one without them. It times each import.
Then it answers the raw block READS times (100) as the route does, from
the files and from the database, and checks that the bytes are the same.

Measured once, on four cores of an AMD Ryzen 9 3900X, built with
`stack bench`, the folders on an encrypted SSD (LUKS), a block of 7,000
transactions and 1,582,177 bytes, with an earlier version of the
benchmark whose read of the raw block was the same:

| What | From the database | From the files |
| --- | --- | --- |
| The raw block, median of 100 answers | 14.1 ms | 6.0 ms |
| The same, 90th percentile | 17.7 ms | 8.9 ms |

The answer is the same bytes either way, 3.2 MB of hexadecimal, and
making the hexadecimal is most of what is left of its time. The import
writes only the places of the records now, and has not been measured
since.

## What later phases add

- **Transaction bodies out of RocksDB.** A transaction is then read from
  its block in the node's files, at a place that the index gives.
- **Undo from the files.** A reorganisation then undoes a block with its
  undo record, without reading the transactions that it spent. Today a
  revert reads the transactions of the block, and the coins that it had
  spent, from the database; it reads no undo record.
