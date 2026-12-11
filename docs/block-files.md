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

**One reader for the whole program.** The follower, the request
handlers, the watch of the node's files, the check of a folder and the
bootstrap all open the folder with `openNodeReader`. So the mask, the
names of the files and the reads are written once, and a change of the
files of a node is a change of one module.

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
| Where each transaction of a block starts in its two records | the database, key `0x1b` (`TxPlacesKey`), in the column family of the blocks |
| The ids of the transactions of each block, 256 to a chunk | the database, key `0x1e` (`BlockTxsKey`), in the column family of the blocks |
| The node's folder: its `blocks` folder and its block index, as absolute paths | the database, key `0x1a` (`BlockModeKey`) |
| The first block file that the node may still write in | the database, key `0x1d` (`LeftForGoodKey`) |
| Every index of the chain | the database ([architecture.md](architecture.md), "The database") |

The database holds no transaction: its bytes, and the coins that it
spends, are read in these files (`Haskoin.Store.Database.Bodies`). So is a
block that a reorganisation takes back, at any depth: the database keeps
no copy of a block's records ([shared-files.md](shared-files.md), "A block
that the files lost").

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

**Why not the blocks in RocksDB.** A database that held the blocks, or
their transactions, would hold the chain twice, as a copy would: the
transactions alone were 895 GiB of a database of 2.2.0 for Bitcoin of
1,521 GiB (5 December 2026). The database holds none now.

**What it costs.** The node must run on the store's machine, or its
`blocks` folder be mounted there ([fleet.md](fleet.md), over NFS), and
the folder must be readable by the store's user. Otherwise the store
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
  node of Bitcoin Core 28 or later makes;
- on Bitcoin, a key of the wrong size (`BadKey`);
- a network of Bitcoin Cash made by hand, whose disk magic is not known
  (`NoDiskMagic`).

On Bitcoin Cash the key is always zeros, which masks nothing, and an
`xor.dat` in the folder is ignored. The store reads the files as the node
does, and Bitcoin Cash Node 29.2 does not know the file: it writes and
reads its files unmasked whatever lies in the folder. If a later Bitcoin
Cash Node adopts the key, every read fails its check of a hash or of a
checksum, loudly, and `openNodeReader` is the place to change.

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

The database records the folder
(`settleBlockMode`): a start that would read another is refused, and
nothing is changed (`ModeChanged`), since every place is of the first
folder. Name the recorded folder with `--node-blocks` if it is still the
node's; a folder that moved, or was made again, needs a new bootstrap.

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
- `readUndoData` reads the undo record at a place, and checks its
  checksum against the hash of the parent of its block. It says why it
  refuses: the file ends inside the record, or the checksum differs.
- `readUndoBytes` reads a part of an undo record, such as the coins of
  one transaction (`Haskoin.Store.Database.Bodies`), or nothing if the
  file does not hold all of it.
- Before each read, the reader looks at the size of the file. A place
  that a damaged index names could be gigabytes long, and the memory
  taken for it would stop the program; such a place gives nothing.
- A failure of the system, such as a file that is not there, throws an
  error, as any other. A file that the node removed while the reader
  keeps it open is read as it was: every caller checks what it reads (the
  hash of a block, the checksum of an undo record).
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

**The limit of open files.** A descriptor, once open, stays open until
the store stops: about 11,000 on mainnet, beside the table files of the
database. The store raises its limit of open files to the most that the
system allows when it starts, before it opens anything
(`raiseOpenFiles`). Once its database is open, a store that follows its
node counts the node's block and undo files, adds 4 for each processor
and 64 more for its other work, as the plan of the bootstrap keeps them,
and refuses to start if that does not fit under the limit beside the
files already open (`roomForFolder` of
`Haskoin.Store.Settled.Build.Machine`). The message names the limit,
the need and `LimitNOFILE`.

## A database of another version

No release converts a database of another version yet. What each
version changed is in the header of `Haskoin.Store.Database.Version`.

**The decision.** When the store starts, before anything else opens the
database, it reads the version that the database records
(`storedVersion`), and decides (`versionStep`, pure):

| The database | Without `--replace-old-database` | With it |
| --- | --- | --- |
| none, no version yet, or this version | kept | kept |
| an older version | refused | replaced |
| a newer version | refused | refused |

A refused database is left as it was, and the store stops with what to
do: remove it, point the store at a new data directory, or, for an older
one, start with the setting. A database that a newer release wrote is
never deleted. A conversion, once a release has one, is chosen in the
same place, before the replacement: convert if a migration exists, else
replace if the setting is on, else refuse.

**Reading the version without opening the database.** The store opens
its database with the column families of its own layout. RocksDB refuses
a database that has families it is not given, such as the `mempool` of
2.2.0, and an open adds the families that are missing. So the version is
read with a read-only open of every family that RocksDB lists, whatever
they are: nothing of the data is written. A read-only open of only some
families deleted the table files of the others when it closed, in a test
with RocksDB 11.1, which is why every family is opened.

**The replacement.** It runs in `settleVersion` of
`Haskoin.Store.Prepare`, after the marker of a bootstrap cut short has
been handled:

1. The store says in its log the version that it found, the one that it
   runs on, and that it deletes the database and builds it again from the
   node's files, which takes as long as a first start.
2. It renames the folder `db` to `db-replaced`: one step of the file
   system, after which no database is where a store opens one.
3. It deletes `db-replaced`.
4. It prepares as for an empty database: a bootstrap, during which
   `/health` says what it does, and `rebuild` why.

A store killed during step 3 leaves part of `db-replaced`, which no store
opens, and the next start deletes it first. Killed before step 2, it
leaves the old database whole, and the next start decides again. Killed
during the bootstrap, it leaves the marker of the bootstrap, as any
bootstrap cut short does.

Only `db` goes: not the folder of the network, which holds the store's
lock, not the data directory, not the node's files. The temporary files
of a bootstrap exist only with its marker, which the start deletes first.

**Nothing to do in Redis.** A store that prepares is no member of its
fleet yet, and takes no turn. Once the bootstrap ends, it joins as a store
that started on an empty data directory does. The keys of a fleet start
with a prefix that names the way the fleet keeps its state
(`cachePrefix`), not the version of a database.

## How it is tested

| Test | What it holds |
| --- | --- |
| `Haskoin.Store.BlockFilesSpec` | On both chains, in a folder written as a node writes it, over several files: every block and its undo data come back. The rest runs on Bitcoin alone, whose files are masked, as the reader differs between the chains in the key alone: eight threads read at once and share the descriptors. A folder that the test made read-only is read, and nothing in it changes: its names, and the sizes, the bytes and the times of its files. A folder that is gone is refused, and on Bitcoin one without its key; on Bitcoin a key of 5 bytes is refused and a key of its own is taken off; on Bitcoin Cash an `xor.dat` of any size is ignored and the files are read unmasked. A block that its file does not hold whole, a place a terabyte long and a negative offset give nothing, and the blocks before still read. An undo record with a byte changed, read against another parent, or cut inside its checksum is refused. A file that is not there throws. A walk reads the bytes of the disk, and a file made again under the same name, even when a read of a record kept the old one open; the files of each kind are listed in order. In a store, every block that it imports is served from its places, the same after a reorganisation, whose reverted block keeps its places. |
| `Haskoin.Store.IntegrationSpec` (`blockFilesTest`) | Against a real node of each chain, after blocks that spend coins and a reorganisation of the tip: every block of the main chain has the place of the record that the node wrote for it, every one but the genesis block that of its undo record, which reads back with its checksum; the reverted block keeps its places; and the raw-block routes give what `getblock HASH 0` gives. |
| `Haskoin.Store.Database.VersionSpec` | A database of another version is refused and left as it was; the decision for each case of version and setting, and what the refusal says; the version is read from a database of this layout with data in table files, which stay, and from one with the column families of 2.2.0, whose files do not change; the folder is recorded for a new database, and a change of it is refused, untouched. |
| `Haskoin.Store.PrepareSpec` (`settleVersion`) | An older database is deleted with the setting and the lock of the folder stays; an older one without it, and a newer one with it or without, are refused and every file stays as it was, for the column families of 2.2.0 too; what a replacement killed in the middle left is deleted, and the old database left whole by a kill before the rename is decided again. |
| `Haskoin.Store.StartSpec` (a database of an older version) | Against a real node: a database of an older version is refused without the setting, every file as it was; with it, the store bootstraps a new one, of the current version, to the node's best block, and every report of the preparation says why. |

## The benchmark

`haskoin-store-bench rawblock [TXS [READS [DIR]]]` (`bench/RawBlock.hs`)
writes a block of TXS transactions (7,000 by default, about 1.6 MB) to
block files as a node would, imports it with the places of its records,
and answers its raw block READS times (100) as the route does, from the
files.

Measured on 7 December 2026, on the development machine (AMD Ryzen 9
3900X), release build, `+RTS -N4`, load average about 11, a block of
7,000 transactions and 1,582,177 bytes, 300 answers: the raw block took
3.9 ms at the median and 6.4 ms at the 90th percentile. The answer is
3.2 MB of hexadecimal. The reader takes the mask off in C, in the buffer
that it read into. Taking it off in Haskell, with a copy of the mask as
long as the block, took 14.0 ms at the median, run back to back. On 6
December the import of the same block took 396 ms.
