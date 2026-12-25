# The block files

How the store reads the blocks it imports in the block files of its node, why it never writes one, and what
the database records of them. Read it to know what the store needs of the node's folder, or to change the
reader. The code is `Haskoin.Store.BlockFiles` (the reader) and `Haskoin.Store.Database.BlockIndex` (what the
database says of the files). How the store finds a block in the files, and why a crash of the node cannot make
it read wrong bytes, is in [shared-files.md](shared-files.md).

## In short

A node keeps every block of its chain, and the coins each block spent, in block files: `blk*.dat` for blocks,
`rev*.dat` for the coins spent, and on Bitcoin Core an `xor.dat` key. The store keeps no block files. It reads
the node's in place and never writes there. The database says where each block and its undo record are, so a
raw block is one read of a file.

- **One type, which cannot write.** `BlockReader` reads records at their places and has no function that
  writes. `openNodeReader` opens the node's folder for reading only: it never writes, renames, truncates or
  locks anything there. No module creates, extends, cuts or removes a `blk`, `rev` or `xor.dat` file.
- **One reader for the whole program.** The follower, the request handlers, the watch of the node's files, the
  check of a folder and the bootstrap all use `openNodeReader`. The mask, the file names and the reads are
  written once.

## Words used here

The shared words (store, node, the chain, the tip) are in [README.md](README.md).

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
| The place of the records of each block | the `blocks` table of the database, in the record of the block |
| The id of each transaction, and where it starts in the two records of its block | the `txs` table, one record of 44 bytes for each transaction |
| The node's folder: its `blocks` folder and its block index, as absolute paths | the tag `block-mode` of the database's manifest |
| The first block file that the node may still write in | the tag `left-for-good` of the manifest |
| The places of the blocks that the node wrote again elsewhere after a crash | the tag `mended-places` of the manifest |
| Every index of the chain | the database ([architecture.md](architecture.md), "The database") |

The database holds no transaction: its bytes, and the coins it spends, are read in these files
(`Haskoin.Store.Database.Bodies`). The database keeps no copy of a block's records. A reorganisation takes a block
back by dropping its step, so it reads no file ([architecture.md](architecture.md#a-reorganisation)).

A block record is four bytes of magic, the length of the block, and the block. An undo record is the magic,
the length, the undo data, and a 32-byte checksum over the hash of the parent block and the undo data.
`Haskoin.Store.NodeFiles` reads the records of both nodes. They differ here:

| | Bitcoin Core 32.1 | Bitcoin Cash Node 29.2.0 |
| --- | --- | --- |
| The magic | the magic of the network | a disk magic of its own (`diskMagic`) |
| The mask | every byte, with the key of `xor.dat` | none, and no `xor.dat` |

## The records of the transactions

The `txs` table holds one record of 44 bytes for each transaction of the main chain, in the order of the chain, so
that the position of a record is the number of its transaction. A record holds the id of the transaction (32 bytes),
where it starts in its block's record in the node's files (4 bytes), where its coins start in the block's undo record
(4 bytes), and the number of its first output (4 bytes). The `blocks` record of each block names the number of its
first transaction. A transaction is read with two records, its own and the next (where it ends): the one read that
confirms its id says where it is too. The tables are in
[architecture.md](architecture.md#the-database-a-folder-of-flat-files). A block with no place in the node's files, the
genesis block, has all ones in both offsets.

The tables only grow at the end, and a block that a reorganisation takes back drops its records with its step.
A view keeps reading the records it had.

## Read, never written

The node writes, prunes and reindexes its files. A byte the store changed would be a block the node no longer
has. So the store only reads, and the reader's type says so.

**What it costs.** The node must run on the store's machine, or its `blocks` folder be mounted there
([fleet.md](fleet.md), over NFS), and the store's user must be able to read the folder. Otherwise the store and
the bootstrap do not start. They say which folder they tried and what to do: give the folder with
`--node-blocks`, and run the store as the node's user or give the store's user read access
(`describeDecision` of `Haskoin.Store.Node.Locate`; the permissions of each node are in
[shared-files.md](shared-files.md), "File permissions").

**The tests.** Tests and benchmarks that need the files of a made-up chain write them byte for byte as a node
does (`Haskoin.Store.Integration.BlockWriter`, in the test code) and read them through `BlockReader`.

## Opening the folder

`openNodeReader` takes the folder that `Haskoin.Store.Node.Locate`
checked to be the node's, and refuses:

- a folder that is not there (`FolderMissing`);
- on Bitcoin, a folder without `xor.dat` (`KeyMissing`), which every
  node of Bitcoin Core 28 or later makes;
- on Bitcoin, a key of the wrong size (`BadKey`);
- a network of Bitcoin Cash made by hand, whose disk magic is not known
  (`NoDiskMagic`).

On Bitcoin Cash the key is always zeros, which masks nothing, and an `xor.dat` in the folder is ignored, as
Bitcoin Cash Node 29.2 does. If a later Bitcoin Cash Node adopts the key, every read fails its hash or
checksum check, loudly, and `openNodeReader` is the place to change.

It opens no file at this point. A file is opened the first time a record of it is read, so files the node
makes later are read too.

## The places

The follower finds each new block in the node's files through its watch (`Haskoin.Store.Node.Watch`), reads and checks
it there ([shared-files.md](shared-files.md), "Finding a block"), and imports it with the places the watch found
(`importBlockAt` of `Haskoin.Store.Database.Logic`). The places of the block and of its undo record go into its step
with everything else it writes. So the database never names the places of a block it does not have, and has the places
of every block it imported.

The genesis block has no undo record, as in the nodes. A block taken back in a reorganisation leaves the database
with its step, and its records stay in the node's files. A block imported again gets its places again, as the node
has them.

The manifest records the node's folder in the tag `block-mode` (`settleBlockMode`). A start that would read another
folder is refused and nothing changes (`ModeChanged`), since every place belongs to the first folder. Name the
recorded folder with `--node-blocks` if it is still the node's. A folder that moved or was made again needs a new
bootstrap.

## Reading

There are two ways to read, for two kinds of work:

| | A record at its place | A walk of a whole file |
| --- | --- | --- |
| Who | the follower, the requests, the bootstrap | the watch, the check of a folder, the bootstrap's map (`Haskoin.Store.Bootstrap.Survey`) |
| The file | opened the first time, then kept and shared | opened anew for each walk, and closed after |
| Why | thousands of reads a second, from many threads | a walk must see what the name holds now: a file that the node just began, or a folder made again |
| What it gives | the bytes, unmasked | the bytes of the disk, masked: the walks of `Haskoin.Store.NodeFiles` take the key off |

The reads of a record:

- `readBlockBytes` reads the block at a place, unmasked, or nothing if
  the file does not hold all of it. It checks no hash: the caller does.
- A file that is not there, since the node pruned it or indexed its files
  again, reads as one that does not hold the record. So the reader looks
  for the block's new place, as for any record that is not at its place.
- `readUndoData` reads the undo record at a place, and checks its
  checksum against the hash of the parent of its block. It says why it
  refuses: the file is not there or ends inside the record, with the
  file's name, or the checksum differs.
- `readUndoBytes` reads a part of an undo record, such as the coins of
  one transaction (`Haskoin.Store.Database.Bodies`), or nothing if the
  file does not hold all of it.
- Before each read, the reader looks at the size of the file. A place
  that a damaged index names could be gigabytes long, and the memory
  taken for it would stop the program; such a place gives nothing.
- Any other failure of the system, such as a file that may not be read or
  too many open files, throws an error. A file that the node removed while
  the reader keeps it open is read as it was: every caller checks what it
  reads (the hash of a block, the checksum of an undo record).
- A raw block (`getRawBlock` of `Haskoin.Store.Database.BlockIndex`,
  for `/block/:hash/raw` and the other raw blocks) is one read at the
  block's place, and leaves the reader only if its header hashes to the
  block asked for. The node may have written other blocks over a place
  after a crash: the reader then asks the follower where the block is
  now, and reads it there or answers that it is not found
  ([shared-files.md](shared-files.md), "In the store"). The check costs
  a double SHA-256 of 80 bytes for each read.

**Many readers.** A reader reads with `pread` on a descriptor open for reading that every thread shares, so no
lock is held across a read of the disk. Two threads that open one file at once keep one descriptor. The store
writes no file, so no read waits for a write. The node does write them: [shared-files.md](shared-files.md)
says what that means for a place the database named.

**The limit of open files.** A descriptor stays open until the store stops: about 11,000 on mainnet, beside the
files of the database folder. The store raises its limit of open files to the most the system allows
(`raiseOpenFiles`). Once its database is open, it counts the node's block and undo files, adds 4 for each
processor and 64 for other work, and refuses to start if that does not fit under the limit beside the files
already open (`roomForFolder` of `Haskoin.Store.Settled.Build.Machine`). The message names the limit, the need
and `LimitNOFILE`.

## A database of another version

No release converts a database of another version.

**The decision.** When the store starts, before anything else opens the
database, it reads the version that the manifest records
in its tag `store-version` (`storedVersion`), and decides (`versionStep`, pure):

| The database | Without `--replace-old-database` | With it |
| --- | --- | --- |
| none (no folder, or an empty one), no version yet, or this version | kept | kept |
| an older version | refused | replaced |
| no manifest, but files: a RocksDB database, or files that the store does not know | refused | replaced |
| a newer version | refused | refused |

A refused database is left as it was, and the store stops with what to do: remove it, point the store at a new
data directory, or, for an older one, start with the setting. A database that a newer release wrote is never
deleted.

Releases before 4.0.0 look only for a RocksDB database. In the folder of 4.0.0 they find none, and build theirs
beside its files: delete the folder before going back to one
([installing.md](installing.md#going-back-to-a-version-before-400)).

**Reading the version.** The version is a tag in the manifest, a text file, so the store reads it without opening
the database, and writes nothing. A folder that is absent or empty has no database, and the store builds one. A folder
with files and no manifest counts as an older version: a file named `CURRENT` says that it is a RocksDB database.

The first line of the manifest names the version of its format. This release writes format 4,
whose sorted runs are compressed, and also reads format 3, whose runs are not: such a database opens, and its first
fold makes it one of format 4. When the format is older than those, an earlier release wrote the database, and the
store takes it for an older version without reading the tag. When it is newer, a later release wrote it: the store
refuses it, with the setting or without.

**The replacement** runs in `settleVersion` of `Haskoin.Store.Prepare`, after the marker of a bootstrap cut
short has been handled:

1. The store logs the version it found, the version it runs on, and that it deletes the database and builds it
   again from the node's files, which takes as long as a first start.
2. It renames the folder `db` to `db-replaced`: one step of the file system, after which no database is where a
   store opens one.
3. It deletes `db-replaced`.
4. It prepares as for an empty database: a bootstrap, during which `/health` says what it does, and `rebuild`
   why.

A store killed before step 2 leaves the old database whole, and the next start decides again. Killed during
step 3, it leaves part of `db-replaced`, which no store opens, and the next start deletes it first. Killed
during the bootstrap, it leaves the marker of the bootstrap, as any bootstrap cut short does. Only `db` goes:
not the folder of the network, which holds the store's lock, and not the node's files. Nothing is to be done
in Redis: a store that prepares is no member of its fleet yet and joins once the bootstrap ends.

## The benchmark

`haskoin-store-bench rawblock [TXS [READS [DIR]]]` (`bench/RawBlock.hs`) writes a block of TXS transactions
(default 7,000, about 1.6 MB) to block files as a node would, imports it with the places of its records, and
answers its raw block READS times (default 100) as the route does, from the files.
