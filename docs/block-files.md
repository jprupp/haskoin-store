# The block files of the store

How the store keeps the blocks that it imports, and why in the files of a
full node. The code is `Haskoin.Store.BlockFiles` (the files) and
`Haskoin.Store.Database.BlockIndex` (what the database says of them).
This page describes the code; it is not part of the package.

## In short

A store keeps every block that it imports, and the coins that each block
spent, in block files in the format of the full nodes, byte for byte:
`blk*.dat` for the blocks and `rev*.dat` for the coins spent, with the
`xor.dat` key of Bitcoin Core on Bitcoin. The database says where each
block is. A raw block is one read of a file.

The files are the node's own when the store follows a node on its machine
([shared-files.md](shared-files.md)): the store reads them where they
are, and keeps none. This page is about the other case, files of the
store's own: a store of peers, a store whose node is on another machine,
or one started with `--own-blocks`. Because the format is that of the
nodes, one reader serves both cases (`BlockReader`), and Bitcoin Core can
`-reindex` from the store's files. A block is written and synced to the
disk before the database names it, so a crash leaves nothing that the
database points at half written.

**Two types, so that a node's folder is never written.** `BlockFiles` is
a folder of the store's own: the code that appends, rolls, cuts, repairs
and removes files takes one. `BlockReader` reads records at their places,
and has no function that writes; `openNodeReader` opens a node's folder
as a reader only, and never writes, renames, truncates or locks anything
there. The database holds `StoreBlocks`: `OwnBlocks` with the files, or
`NodeBlocks` with a reader, and the import keeps a block only in
`OwnBlocks`.

## Words used here

The shared words (store, node, the chain, the tip) are in
[README.md](README.md).

| Word | What it means here |
| --- | --- |
| **block file** | A file `blkNNNNN.dat` of the folder: blocks, one after another. |
| **undo file** | A file `revNNNNN.dat`: for each block, the coins that it spent. |
| **record** | One block in a block file, or the coins of one block in an undo file, with the few bytes that frame it. |
| **undo data** | The coins that a block spent: for each, its amount, its script, the height of its block and whether a coinbase made it. It is what it takes to undo the block. |
| **place** | Where a record is: the number of its file, where it starts, and how long it is. |
| **the index** | The places of the records of every block, in the database. |
| **file record** | What the database keeps of a pair of files of one number: their sizes, and the heights and times of their blocks. |
| **roll** | To leave the current block file and start the next number. |
| **sync** | To make the disk hold what was written (`fdatasync`), so that a crash or a power cut cannot lose it. |
| **reserved space** | Zeros written ahead at the end of the current files, so that the file system finds room once and not at every block. |

## What is stored where

| What | Where |
| --- | --- |
| Each block, as the peer sent it | a record of a block file |
| The coins each block spent | a record of the undo file of the same number |
| The key that masks the files (Bitcoin only) | `xor.dat`, 8 bytes, made at random with the folder |
| The place of the records of each block | the database, key `0x17` and the hash, in the column family of the blocks |
| The record of each pair of files | the database, key `0x18` and the number |
| The number of the last file | the database, key `0x19` |
| Everything else of the store | the database, as before |

A block record is four bytes of magic, the length of the block, and the
block. An undo record is the magic, the length, the undo data, and a
checksum of 32 bytes over the hash of the parent block and the undo data.
The bytes come from `Haskoin.Store.NodeFiles`, which
reads and writes the records of both nodes. Where the nodes differ:

| | Bitcoin Core 32.1 | Bitcoin Cash Node 29.2.0 |
| --- | --- | --- |
| The magic | the magic of the network | a disk magic of its own (`diskMagic`) |
| The mask | every byte, with the key of `xor.dat` | none, and no `xor.dat` |

The folder is `blocks` in the folder of the network, beside `db`, or the
one that `--blocks-dir` names. It belongs to the store as its database
does: one folder, one store.

## Why the format of the nodes

The store needs its own copy of each block. Before this, a raw block was
made again from its transactions in the database, a hundred at a time,
and the undo data did not exist: undoing a block meant reading its
transactions and the transactions that they spent.

The format of the nodes was chosen over one of our own:

- It is what the tools read. Bitcoin Core rebuilds its chain from such a
  folder with `-reindex`, and the store's folder is tested that way.
- A store on the machine of a node reads the node's files, and a
  bootstrap reads them in place: no translation, and no second copy, of
  hundreds of gigabytes.
- The undo data of the nodes has all that undoing a block needs, and
  nothing more.
- Its readers and writers are the store's own (`Haskoin.Store.NodeFiles`),
  tested on the files of a real Bitcoin Core node.

What RocksDB keeps is what is the store's alone: the places, the sizes,
and every index of addresses and transactions. No block goes in RocksDB,
and the files say nothing that the store needs to find a block.

## How a block is written

1. The import reads the coins that the block spends, as it always did.
   Each is an unspent output of the database with its amount, its script,
   the height of its block and its place in it; a coinbase is the first
   transaction of its block. That is all the undo data needs.
2. The block is validated with those coins ([validation.md](validation.md)).
   Its undo data is made from the coins that validation says it spends,
   and the block (`undoFromChanges`).
3. The block record goes at the end of the current block file, and the
   undo record at the end of the undo file of the same number.
4. Both files are synced.
5. The places and the new sizes go into the batch of the block, with
   everything else that the block writes to the database. The batch is
   written.

The genesis block has no undo record, as in the nodes. A block that the
store imported before, reverted in a reorganisation and imports again is
not written again: its records are where they were.

On a reorganisation nothing in the files changes. The records of a
reverted block stay, as they stay in a node's files.

## Rolling, as the nodes do

The numbers are those of Bitcoin Core (`node/blockstorage.*`,
`flatfile.*`):

- A block file takes no block that would bring it to 128 MiB. The next
  number is started.
- Space is reserved in chunks: 16 MiB for a block file, 1 MiB for an
  undo file. Reserved space is zeros, not masked.
- When a file is left, it and its undo file are cut to their true sizes
  and synced.
- A block larger than a whole file goes alone into an empty file. Bitcoin
  Core stops there; the size limit of Bitcoin Cash grows with use, and a
  block may one day be that large.

Undo records follow their blocks at once in the store, so its undo files
are always as far as its block files, and are left with them.

## Safe through a crash

The rule: **the database never names a byte that is not on the disk.**
The files are synced before the batch that names them is written. So
the database is always behind the files, never ahead. This holds by
construction: the one function that writes the index (`keepBlock` of
`Haskoin.Store.Logic`) syncs first.

When the store starts, it opens the files with what the database says
of them, and repairs:

| What a crash left | What the store does |
| --- | --- |
| A record after the size that the database has, whole or cut short, with or without its undo record | cuts the file to its size; the block is imported again from a peer |
| Files numbered after the last one that the database knows: a roll whose batch was never written | removes them |
| Zeros reserved after the records | cuts them, without a word, and reserves again with the next block |
| A file shorter than the database says (a disk that lost what it said it had synced, or a hand) | cuts it after its last whole record, drops the places that point past that, and says so; those blocks are served from the database, as before the files |

The store refuses to start, and changes nothing, when the database is
new and the folder holds block or undo files (they are not its own: a
node's folder, or another store's), when the database names files and the
folder is gone, and on Bitcoin when the folder has files and no
`xor.dat`.

The cost of the rule is two syncs a block. A store that syncs the chain
from the start spends that much more on each block; the benchmark below
measures it.

## Many readers, one writer

The block store is the one writer. It keeps where the next record goes
under a lock. Readers do not take that lock:

- A reader is given a place by the database. A place that the database
  names was written and synced before it was named, and is never written
  again.
- A reader reads with `pread` on a descriptor that is open for reading,
  shared by every thread. No lock is held across a read of the disk.
- Cutting a file that was left, and the repairs, touch only bytes after
  every place that the database names.

## What changed for the database

The block files came with version 25 of the database; version 26 adds
the mode, own files or the node's ([shared-files.md](shared-files.md)),
and brings a database of version 25 to it as one of own files. A
database older than 25 is refused
when the store starts, with a message that says to start with an empty
database folder and an empty folder of block files. Nothing in it is
changed, and an older store can still open it. There is no migration: it
would have to write out every block of the chain again with the coins
each spent, which a sync from the peers does as well, and checks better.

## How it is tested

| Test | What it holds |
| --- | --- |
| `Haskoin.Store.BlockFilesSpec` | Every block and its undo data come back, on both chains, after many rolls and after the folder is opened again. Each file walks with the readers of `Haskoin.Store.NodeFiles` as a node's file does. Eight readers read while one writer appends 200 blocks. Each state that a crash can leave is repaired, and the next block goes right after. A block imported again after a reorganisation is not written again. A raw block from the files is the same bytes that the database gives. |
| `Haskoin.Store.IntegrationSpec` (`blockFilesTest`) | Against a real node of each chain, after blocks that spend coins and a reorganisation of the tip: every block of the main chain has the record that the node wrote for it, byte for byte, and every one but the genesis block an undo record that the node wrote too; the reverted block is in both folders; the raw-block routes give what `getblock HASH 0` gives; and a node of the same kind started on a copy of the store's folder with `-reindex` comes to the same tip. |
| `Haskoin.Store.Database.MigrateSpec` | An older database is refused and left as it was. |

## The benchmark

`haskoin-store-bench rawblock [TXS [READS]]` (`bench/RawBlock.hs`)
imports a block of TXS transactions (7,000 by default, about 1.6 MB),
with the block files and without them, and times the import of each.
Then it answers the raw block READS times (100) as the route does, from
the files and from the database, and checks that the bytes are the same.

Measured once, on four cores of an AMD Ryzen 9 3900X, built with
`stack bench`, the folders on an encrypted SSD (LUKS), a block of 7,000
transactions and 1,582,177 bytes:

| What | Without the files | With the files |
| --- | --- | --- |
| The raw block, median of 100 answers | 14.1 ms, from the database | 6.0 ms, from the files |
| The same, 90th percentile | 17.7 ms | 8.9 ms |
| The import of the block | 219 ms | 321 ms |

The answer is the same bytes either way, 3.2 MB of hexadecimal, and
making the hexadecimal is most of what is left of its time. The import
pays about 100 ms for this block: the two records, and the two syncs of
the disk. On a disk that syncs faster it pays less, and a block of a few
transactions pays the syncs alone, a few milliseconds.

## What later phases add

- **Transaction bodies out of RocksDB.** A transaction is then read from
  its block in the files, at a place that the index gives.
- **Undo from the files.** A reorganisation then undoes a block with its
  undo record, without reading the transactions that it spent. Today the
  record is read to check what the revert gives back, coin for coin
  ([validation.md](validation.md)).
- **Serving blocks to peers**, from the same files and the same readers.
