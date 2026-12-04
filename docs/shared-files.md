# Shared files

How a store on the machine of its node reads the node's block files
instead of keeping its own, and why a crash of the node cannot make it
read the wrong bytes.

## In short

A node keeps every block of the chain in its block files: hundreds of
gigabytes. A store on the same machine reads them where they are. It
finds each new block in the node's files, records where it is, and reads
it from there whenever a request needs it.

The node never moves a block while it runs. After a crash it can write
other blocks over the last ones. So the store records a place for good
only once the node has flushed it to disk, and it checks the places that
it holds at each event of the node.

The code is in `Haskoin.Store.Node.Locate` (whether to share, and where)
and `Haskoin.Store.Node.Watch` (finding a block, and knowing when its place
is safe).

## Words used here

- **The node**: the Bitcoin Core or Bitcoin Cash Node that the store
  follows.
- **A record**: a block, or the undo record of a block (the coins that it
  spends), as the node writes it in its files. Its **place** is the
  number of its file, its offset and its size.
- **A flush**: the node writes its block index to disk. It writes its block
  and undo files to disk first.
- **Durable**: a place that a flush covers. The node never writes over it.
- **Left for good**: a block file that the node will never add a block to.
- **An instance**: one run of the node, from its start to its stop.
- **Leftovers**: records that a crashed instance wrote after its last flush.
  The next instance no longer knows them, and writes over them.

The words of the whole store are in [README.md](README.md).

## Sharing or not

The owner's rule: a node and a store on one machine keep the chain once.
If the node runs on this machine and the store cannot read its block
files, the store does not start. The option `--own-blocks` overrides
this, and the store then keeps files of its own.

The first rule that applies decides:

1. `--own-blocks`: own files.
2. `--node-blocks DIR`: that folder is checked.
3. The node is on another machine: own files.
4. The node is on this machine: the folder beside its log is checked.
5. The node is on this machine and gives no log path: the store stops.

The node is on this machine when the store reaches its RPC through a Unix
socket or a loopback address. Both nodes give the path of their log
(`getrpcinfo`). The log is in the data directory, beside `blocks`. The
options `-debuglogfile` and `-blocksdir` can move one or the other, so a
folder is shared only after a check:

- its first block file starts with the genesis block of the network;
- a block file holds the node's best block;
- a block index is beside it.

A folder that is missing, unreadable, or not the node's stops the store
with what the user can do. By default the node makes its files readable
by its own user only (umask 077), so the usual fix is to run the store
as the node's user.

The decision is made at the first start and recorded. A change needs a
new bootstrap.

## Finding a block

When the node announces a new best block:

1. The store **updates its watch**. It walks the node's last block file,
   and the files after it, from where the durable records end. It reads
   about 100 bytes a record: at the tip, a few records.
2. It **locates** the block: its first copy in the order of the files, and
   the first undo record of the same file whose checksum fits the block.
3. If the block or its undo record is not there yet, the store is told
   why. It tries again at the next event of the node. Nothing waits on a
   clock.

A block is the bytes whose header has its hash and whose transactions
hash to the header's merkle root. An undo record is the bytes whose
checksum fits the block's parent. Nothing else is checked: the node is
the judge of the chain.

The node's files are masked on Bitcoin Core (`blocks/xor.dat`, a key that
turns with the offset), and framed with a magic of their own on Bitcoin
Cash Node, whose undo data carries token prefixes. The readers of
`Haskoin.Store.NodeFiles` handle both.

## What a crash does

Seen with both nodes, killed with `SIGKILL` in
`Haskoin.Store.Node.WatchNodeSpec`, and read in their sources:

1. The node starts again at the best block of its last flush. It forgets
   every block that came after.
2. It writes the next block where its last flush said its last file
   ended, over what it wrote after that flush.
3. That file is the last one of the flush, even when the node had moved
   on to later files. Those later files are written again from their
   first byte. So a file that the node left is not left for good until a
   flush follows.
4. Undo records are written again the same way.

On regtest the forgotten blocks never come back. On a real network the
node downloads them again, perhaps in another order, so the same block
can then be in the files twice: its new copy, and a leftover.

## How the store stays right

**The first copy.** A new instance writes each file in order from the
end of its flush, and cuts a file to its size when it leaves it. So every
leftover lies after what the present instance wrote. The node's own copy
of a block that it has is the first copy in the files.

**Seeing a flush.** The block index of the node is a LevelDB folder,
`blocks/index` in the data directory. The node writes to it only at a
flush once it runs. LevelDB appends each write to its log, and makes a
new manifest only when the database opens, at each start of the node. So
the store compares the names of the manifests and the sizes of the logs:

| Manifest | Logs | Meaning |
| --- | --- | --- |
| same | same | nothing happened |
| same | other | the node flushed |
| other | any | the node started again |

**Becoming durable.** At each update the store reads again every place
that is not durable yet, then reads the block index. A place becomes
durable when the next update sees a flush of the same instance. Its bytes
were on disk before the node wrote its index, so the index covers them.
A place given before the node started again never becomes durable: the
store asks for that block again once the node announces it again.

**Stale places.** Each update reports the places that no longer hold their
block: another first copy, other bytes, or no block at all. A durable
place that changes stops the store. Either the folder was replaced, or
the reasoning above is wrong. The store must not go on in silence.

**Folding.** The store folds into its settled files only blocks whose
places are durable. Every block file below the last file of a durable
place is left for good.

**A replaced folder.** At start, the store checks that the first file
starts with the genesis block, and that the settled blocks it is given
are still at their places. A file shorter than its durable records stops
the store. A reindexed or replaced folder is reported. It is never
repaired in silence: it needs a new bootstrap.

## How it is known

| Claim | How |
| --- | --- |
| Every block of a masked folder of five files is found at its place | tested on the regtest data (`WatchSpec`) |
| A record cut at any byte, with or without reserved zeros, is never given | sampled (`WatchSpec`, properties) |
| A folder caught at any moment of its writing gives no wrong place | sampled (`WatchSpec`, properties) |
| Nothing is durable before a confirmed answer and a flush of the same instance | tested (`WatchSpec`) |
| After `SIGKILL`, both nodes start at their flush and write over what followed | tested (`WatchNodeSpec`) |
| After `SIGKILL`, every block of the new chain is found and every stale place reported | tested (`WatchNodeSpec`) |
| The index is written only at a flush once the node runs | read in the sources; tested while blocks are made |
| Leftovers lie after what the present instance wrote | read in the sources; not tested on a real network |
| Every rule of sharing or not | tested (`LocateSpec`) |

## What is left to the caller

- The store must call `locate` only for blocks that the node has: a
  block that the node forgot may be a leftover.
- At every start and reconnection, the store checks each place that it
  recorded and the watch does not hold (`checkBlockAt`, `checkUndoAt`).
- A bootstrap from a running node must leave in the tip layer the blocks
  whose places are not durable yet, or check them as above.
- Re-placing a stale place is not done. A forgotten block is reverted by
  the follower, since the node no longer knows it.
