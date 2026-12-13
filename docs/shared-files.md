# Shared files

How a store reads the block files of its node, on the node's machine,
when it refuses to start, and why a crash of the node cannot make it read
the wrong bytes.

## In short

A node keeps every block of the chain in its block files: hundreds of
gigabytes. The store, on the same machine, reads them where they are,
and keeps no block files of its own. It finds each new block in the
node's files, records where it is, and reads it from there whenever a
request needs it.

The node never moves a block while it runs. After a crash it can write
other blocks over the last ones. So the store checks the places of the
blocks of its chain whenever the node may have started again.

The code:

- `Haskoin.Store.Node.Locate`: where the node's files are, and whether
  the store can read them;
- `Haskoin.Store.Manager.Files`: the decision at the start of a store, and
  the start of the watch;
- `Haskoin.Store.Node.Watch`: finding a block, and knowing when its place
  is safe;
- `Haskoin.Store.Node.Shared`: the watch as the follower holds it, and a
  block read and checked at its place;
- `Haskoin.Store.Node.Spends`: the coins that a block spends, which tell
  its undo record from a sibling's;
- `Haskoin.Store.Follower`: the walk, and the check of the store's chain;
- `Haskoin.Store.BlockFiles`: `BlockReader`, the only way to read a node's
  folder, for the watch and the bootstrap as for the follower, which has
  no function that writes ([block-files.md](block-files.md));
- `Haskoin.Store.Database.Bodies`: the bytes of a transaction and its coins,
  read at their places in the node's files.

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
- **Vouched for**: a place that the present instance of the node wrote, or
  that is durable. The node writes nothing over it until it starts again.
- **The follower**: the part of the store that follows the node's chain
  and takes its blocks in or back ([node.md](node.md)).
- **The watch**: what the store knows of the node's files: the records
  that it found and has not used yet, and where it stopped reading each
  file (`Haskoin.Store.Node.Watch`).
- **A walk**: a read of a file record by record, from a point to its end.
- **A cursor**: in each file, the end of the last record that the store
  took in this instance of the node ("How the store stays right").

The words of the whole store are in [README.md](README.md).

## Finding the folder

A node and a store on one machine keep the chain once. The store reads the
node's block files and keeps none of its own, so the node must run on the
store's machine, or its `blocks` folder be mounted there
([fleet.md](fleet.md), over NFS, given with `--node-blocks`), with files
that the store's user can read. If the store cannot find or read them, it
does not start.

The first rule that applies decides:

1. `--node-blocks DIR`: that folder is checked.
2. The node gives its log path: the folder beside its log is checked.
3. The node gives no log path: the store stops.

Both nodes give the path of their log (`getrpcinfo`). The log is in the
data directory, beside `blocks`. The options `-debuglogfile` and
`-blocksdir` can move one or the other, so a folder is read only after a
check:

- its first block file starts with the genesis block of the network:
  the magic and the 80-byte header of its first record are read through
  the mask, and nothing else, so neither the size of the genesis block
  (285 bytes on mainnet and regtest, 261 on testnet4) nor what follows it
  changes the answer. A refusal says which of the two differs, with what
  was read and what the network expects (`checkFirstRecord`, the one
  check of the watch and of this choice);
- a block file holds the node's best block;
- a block index is beside it.

A folder that is missing, unreadable, or not the node's stops the store
with what the user can do (`describeDecision` of
`Haskoin.Store.Node.Locate`): the node must run on this machine, or its
blocks folder be mounted here; give the folder with `--node-blocks DIR`,
and run the store as the node's user, or give the store's user read access
("File permissions" below). The store does not ask whether the node is on
this machine: a node on another one gives a log path that names a folder
of its own machine, which is missing here or holds no block file with the
node's best block, and the store stops the same way.

## File permissions

The store reads files that the node creates, so who can read them is the
node's choice, and the two nodes choose differently:

| Node | Permissions of the files it creates | Source |
| --- | --- | --- |
| Bitcoin Core 32.1 | owner only, always: it sets `umask(0077)` at its start, and has no option to turn it off | `SetupEnvironment` of `src/common/system.cpp` |
| Bitcoin Cash Node 29.2.0 | owner only by default; `-sysperms` keeps the system's default permissions instead | `AppInitBasicSetup` of `src/init.cpp` |

So the user that runs the store must be able to read the node's files:

- **Run the store as the node's user.** The simplest way, for either
  node.
- **Give the store's user entries in the access control lists of the
  node's files** (POSIX ACLs, on a file system that has them), below.
- **Bitcoin Cash Node with `-sysperms`**: new files then take the
  permissions that the system's umask gives them, which another user can
  read when the umask lets it (the usual 022 does), if the node's data
  directory lets that user in.

### A node that runs as another user

When the node runs as another user than the store, the operator gives the
store's user read access by ACL, as root, with no restart of the node. For
a store's user `haskoin` and a Bitcoin Core whose blocks folder is
`/srv/nodes-blocks/btc/blocks`:

```sh
setfacl -m u:haskoin:--x /srv/nodes-blocks/btc
setfacl -m u:haskoin:r-x,d:u::rwx,d:g::---,d:u:haskoin:r-x,d:m::r-x,d:o::--- /srv/nodes-blocks/btc/blocks
find /srv/nodes-blocks/btc/blocks -maxdepth 1 -type f \( -name 'blk*.dat' -o -name 'rev*.dat' -o -name xor.dat \) \
  -print0 | xargs -0 setfacl -m u:haskoin:r--
```

- **The first command** gives search (`x`) on a parent folder, which lets
  the store's user reach `blocks/` without listing what else is there.
  Every parent folder that the store's user cannot already enter needs
  it: on a testnet, the node's folder and its `testnet4` folder too.
- **The second** gives read and search on `blocks/` itself, and sets its
  *default* entries, which every file that the node creates there later
  inherits. The default is what makes the new files readable in spite of
  Bitcoin Core's fixed umask 0077: both nodes create their files with a
  plain `fopen` and never change their mode afterwards. Each default
  entry keeps what the node's own files have (the owner `rwx`, nobody
  else), and adds the store's user, with a mask that lets it read.
- **The third** gives read on the files that exist already: `blk*.dat`,
  `rev*.dat` and, on Bitcoin Core, `xor.dat`.

None gives write access. For Bitcoin Cash Node the commands are the
same with `d:g::r-x` in place of `d:g::---` in the second, which keeps
the group's read access that the node's files have with `-sysperms`.

The block index, `blocks/index`, is a folder that exists already, so the
default entries of `blocks/` do not reach it. The store needs to list it
and nothing more:

```sh
setfacl -m u:haskoin:r-x /srv/nodes-blocks/btc/blocks/index
```

That is all the store does there, in a bootstrap as well: it lists the
folder, and reads the sizes of its `*.log` files from the folder's entries
(`readIndexStamp` of `Haskoin.Store.Node.Watch`). The names of the manifests
and the sizes of the logs tell a flush and a start of the node. It never
opens a file of the folder (not the LevelDB database, which only the node
opens), so its files need no entry. What the bootstrap and the store read
are the block and undo files of `blocks/`, which the three commands above
cover. If the block index is elsewhere (`-blocksdir` moves the block files
and leaves the index in the data directory), the same command goes on that
folder, and the first command on each of its parents.

It works with both nodes, also on files that the node creates afterwards:
`ls` shows such a file as `-rw-r-----+`. A plain group read on the data
directory does not last for Bitcoin Core: each new file is created with
mode 0600, whatever the directory allows; the default entry is what lasts.

Two cautions:

- A tool that copies the folders must keep the ACLs (`rsync -A`), or the
  copy is readable by the node's user only.
- `test -r` of that system's coreutils wrongly says that such a file is
  not readable. Check with the store itself, or by reading a file:
  `sudo -u haskoin head -c1 /srv/nodes-blocks/btc/blocks/blk00000.dat`.

The store decides whether it can read the folder by reading it: it lists
the folder, opens and reads the first block file and the one that holds the
node's best block, and reads the block index (`probeFolder` of
`Haskoin.Store.Node.Locate`). It never judges from the mode bits, the owner
or the group of a file, which say nothing of an access control list entry.
A folder that the store cannot read stops it (`CannotRead`), with the folder
and the error of the system. So does a folder of Bitcoin without `xor.dat`
or with a key of the wrong size ([block-files.md](block-files.md), "Opening
the folder").

The folder is found at the first start and recorded in the database
(`BlockModeKey`): the node's blocks folder and block index, as absolute
paths. A start that would read another folder is refused, and nothing is
changed, because every place in the database is of the first folder. The
program ends with the code 1 (`ModeChanged`): name the recorded folder with
`--node-blocks`, if it is still the node's; to read another, build a new
database.

## Finding a block

When the node announces a new best block:

1. The store **updates its watch**. It walks the node's last block file,
   and the files after it, from where the last walk stopped, and the undo
   files from the same number. It reads about 100 bytes a record, and each
   record once while the node runs: at the tip, one record.
2. It **locates** the block: its first copy in the order of the files, and
   the first undo record of the same file that is the block's: its
   checksum fits the block's parent, and its coins are the outputs that
   the block spends (see "Which undo record" below). A copy past what the
   node is known to have written in this instance is walked again from
   there first (see below).
3. If the block or its undo record is not there yet, the store is told
   why. A block that the node has on its chain is written before the node
   says so, so the follower stops, and looks again once the node's files
   or its best block change ([node.md](node.md), "What stops the
   store"). Nothing waits on a clock.

A block is the bytes whose header has its hash and whose transactions
hash to the header's merkle root. An undo record is the bytes whose
checksum fits the block's parent and whose coins are the outputs that the
block spends. Nothing else is checked: the node is the judge of the chain.

### Which undo record

The checksum of an undo record is the hash of the parent's hash and of the
undo data (`WriteBlockUndo` of both nodes). It names the parent, not the
block: every block of one parent has a record whose checksum fits it, as
long as it has as many transactions. After a reorganisation between two such
blocks, the node wrote the stale one's record first, and both records lie in
the same file. The first record that fits is not always the block's: if the
store did not take the stale block in (it came and went between two walks,
or the store started again in between), the block of the chain would get its
sibling's record, and the reads of its transactions would give the sibling's
coins as the outputs spent.

So a record is the block's only if every one of its coins is the output
that its input spends: the amount and the script, and the height and whether
a coinbase made it, as the store holds them (`firstFit` of
`Haskoin.Store.Node.Watch`). The outputs come from the store's database, as
of the block's parent (`Haskoin.Store.Node.Spends`), and from the block
itself for those that it makes:

- **Taking a block in.** The follower takes back the blocks of the branch
  that the node left before it looks for a block of the new one, and looks
  for each block when its parent is the store's best block
  (`Haskoin.Store.Follow`). So the unspent coins are those of the parent's
  chain, and every output that the block spends is among them, in one read of
  the database.
- **The check of a block of the store's chain**, at a start of the store or
  to find a block that moved: the outputs that the block spends are already
  spent. The input that spends an output is in the spenders of the chain
  (`storeSpends` of `Haskoin.Store.Node.Spends`), and counts if its
  transaction is in the block itself. The spending transaction is read in the
  node's files at its place, with the coins of its undo record, compared by
  amount and script only.

**The check at a start does not ask the database.** The coins that
`storeSpends` gives for a block are read in the block's recorded undo record
itself, so the check finds the record by its own bytes (`copyOfRecorded` of
`Haskoin.Store.Node.Watch`):

1. It reads the recorded record, and takes it only if its checksum fits the
   block's parent and it has the block's shape: as many coins for each
   transaction as it has inputs, and for an output that the block makes and
   spends itself, that output.
2. It finds the copies of that record among the records that the watch holds
   by the first 8 bytes of the checksum. The first copy in the order of the
   file is the answer: the recorded record, or a twin before it.
3. If the recorded record does not fit, or the watch holds no copy of it, the
   look tries every record of the block's count of entries, with the coins of
   the database, as above.

An output that neither gives is unknown, and nothing stands in for it: the
record is not told (`SpendsUnknown`), and the follower stops as for an undo
record that is not written yet, and looks again only when the node's files or
its best block change ([node.md](node.md), "What stops the store"). A store
whose database lacks an output of its own chain is broken, and stays stopped
with the reason on `/health` until it is built again.

Two records of the same bytes, as those of two blocks of a coinbase only on a
test network, are twins: either is the undo data of both, and the store takes
the first copy, which lies before any leftover of a past instance of the
node. At a start of the store, a recorded record that is the twin of the one
found is mended without a word (`Twin` of `Haskoin.Store.Node.Shared`).

The bootstrap does not need this look: it checks the coins of every undo
record against the outputs made ([bootstrap.md](bootstrap.md), "What is
checked, and what is trusted").

### One look, one read of each thing

A block on the tip always lies past what the watch vouches for: the node has
just written it. So its look answers twice: the first answer finds the
places, then the store walks the gaps from the cursors, in case the node
wrote an earlier copy over a leftover, and the look answers again on what the
walk found (step 2 above). Each answer reading everything anew would cost
more than the import of the block, so a look keeps what it read whole
(`locate` and its `Memo` in `Haskoin.Store.Node.Watch`): the block read at a
place with its hash and merkle root checked, the coins that the block spends
(the database does not change during a look), and whether the undo record at
a place fits the block. The look gives the block that it read to `fetchBlock`,
which reads it no more.

The trade-off: the second answer does not see bytes that the node writes over
a place in the milliseconds between the two answers. They could as well
change right after the look; what a look finds is true when it read it, and
the check of the store's chain at its next start reads every place again.
Only what was read whole is kept: a block or an undo record that the node had
not finished writing is read again.

The node's files are masked on Bitcoin Core (`blocks/xor.dat`, a key that
turns with the offset), and framed with a magic of their own on Bitcoin Cash
Node, whose undo data carries token prefixes. The readers of
`Haskoin.Store.NodeFiles` handle both.

## What a crash does

Seen with both nodes killed with `SIGKILL`, and read in their sources:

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

## What a node does while it runs

Read in the sources of both nodes (`FindNextBlockPos`, `FindUndoPos`,
`FlatFileSeq::Allocate` and `FlatFileSeq::Flush` of Bitcoin Core;
`FindBlockPos`, `FindUndoPos` and `FlushBlockFile` of Bitcoin Cash Node):
within one instance, a node only appends to its block and undo files, and
never writes over a record.

- A block goes at the used size of the last block file, which grows by
  the record. A new file takes the next number. A block that the node has
  is not written again.
- An undo record goes at the used size of the undo file of the block's own
  number. That can be an older file than the last block file: blocks
  arrive out of order and are connected in order.
- Room reserved ahead lies after the used size. A file is cut, when the
  node leaves it or stops, to its used size only. Bitcoin Cash Node cuts
  an undo file that later grows again, at its end.
- Bitcoin Core with an assumeutxo snapshot appends to two block files at
  once: blocks below the snapshot's height to one, the others to the other.
  Each is still only appended to. The store does not refuse such a node: it
  waits for the blocks below the snapshot as for any block that the node does
  not have.

## How the store stays right

**The first copy.** A new instance writes each file in order from the
end of its flush, and cuts a file to its size when it leaves it. So every
leftover lies after what the present instance wrote. The node's own copy
of a block that it has is the first copy in the files.

**Cursors.** In each file, the end of the last record that the store
took in this instance of the node, of a block that the node has, is a
cursor. Below it, only this instance wrote, or the records are durable,
and the node writes nothing there until it starts again. A place below
the cursors is vouched for: a check of its frame and header is enough to
take it again, with no walk, as when the store takes back a block and
then takes it again. Above the cursors, records may be leftovers.

**Only a block that the node has moves a cursor.** The store asks the
node whether it has a block on its best chain before it looks for it in
the files, and only after an update of the watch: if no update has seen
a start of the node since, the first copy is the node's own and the
cursors move past it (`HeldByNode` of `locate`). A block that the node
forgot has only leftovers, and is not looked for at all; one that the
node said it had before a start that an update saw since may have been
forgotten (`MaybeForgotten`), and its look moves no cursor. A cursor
moved past a leftover would hide from every later walk the blocks that
the node writes below it, since walks start at the cursors, and the next
flush would make durable bytes that the node writes over.

**Each record read once.** Each update walks each file from where the
last walk stopped. Before the store takes a place above the cursors, the
watch walks again from the cursors up to it: the node may have written
its own copy of the block over a leftover that the earlier walk had read,
before the leftover's copy. The cursors then move past those bytes, which
are not read again. A block that no look finds makes the watch walk again
from the cursors. The watch forgets every block that it gives: the
database keeps its places. It holds only the records that it found and
did not give, the blocks ahead of the store, and the cursors and floors.
So a block costs the same work and memory whatever the blocks before it
since the last flush (`Haskoin.Store.Node.WatchCostSpec`).

**The files from the first not left for good.** The first walk reads
every block and undo file from its first byte, from the first file that
may not be left for good (`LeftForGoodKey` of the database): in its first
download a node stores the blocks as they come, out of order, so a block
can lie before its parent in the file. A store that bootstrapped starts from the first file of the last 1,025
blocks up to the end of its bootstrap, and the follower moves it up as the
node flushes and leaves files for good (`recordLeftForGood` of
`Haskoin.Store.Follower`); so on a main network the watch walks and holds a
few files, whatever the length of the chain, and the check of the chain at a
start (`checkChain`) looks only at the blocks that may be in them, and at a
download window of 1,024 blocks below those. A database that followed
from the genesis block has no such key, and every file is walked.

**A block in a file left for good.** The watch walks no such file, so
it holds none of its blocks. The check of the chain still meets them: the
window below the blocks that may be in the files walked, and on a node
that downloads out of order, blocks among those. For such a block the
look takes the place that the database recorded (`leftForGoodCopy` of
`Haskoin.Store.Node.Watch`). That place is durable, and it is the node's
own copy: a node never writes a block that it has a second time. Its undo
record is another matter. It is in the undo file of the same number, and
that file is not left for good: the node appends the undo record of a
block of that file whenever it connects it, which can come after the
node has moved to later block files. So the look walks that undo file
from its start, once in a check: the watch then holds its records, and
finds the block's own among them by the checksum of the record that the
database recorded ("The check at a start does not ask the database",
above). Without the recorded place, every store that bootstrapped on a main network
would stop at its first check.

**Seeing a flush.** The block index of the node is a LevelDB folder,
`blocks/index` in the data directory. The node writes to it only at a
flush once it runs. LevelDB appends each write to its log, and makes a
new manifest each time the database opens, at each start of the node:
neither node sets `reuse_logs`, without which LevelDB never reuses a
manifest, and a new manifest has a larger number than the last. So the
store compares the names of the manifests and the sizes of the logs:

| Manifest | Logs | Meaning |
| --- | --- | --- |
| same | same | nothing happened |
| same | other | the node flushed |
| other | any | the node started again |

A start of the node cannot be missed: an update during which the manifest
changed keeps what it was before, so that the next update sees the start.

**Becoming durable.** Each update ends with the cursors as they are, then
reads the block index. When the next update sees a flush of the same
instance, the places below those cursors become durable: their bytes were on
disk before the node wrote its index, so the index covers them.

**A start of the node.** An update that sees the node started again goes back
to the durable places. The node vouches for nothing above them, and
everything above them is walked again: a place recorded before the start can
now hold other bytes, or the same bytes that the node is about to write over.
Until the store has checked every place of its chain again (see below), no
place is durable.

**A durable place that changes** stops the store, found when the store's
chain is checked: either the folder was replaced, or the reasoning above is
wrong, and the store must not go on in silence. So does a first file that
does not start with the genesis block, and a file shorter than its durable
records. A reindexed or replaced folder is never repaired: it needs a new
database.

## How it is checked

Most of the rules above are checked against the regtest data and a test
writer that writes files as a node does, in `WatchSpec`, `SharedSpec`,
`SpendsSpec`, `WatchCostSpec` and `LocateSpec`: every block of a masked folder
is found at its place; a record cut at any byte is never given; nothing is
durable before a flush of the same instance; a leftover that the node wrote
its own copy over is walked again; blocks of one parent of the same shape
each get their own undo record; following blocks that no flush covers costs
time linear in their count; and every refusal says what to do.

Against real nodes (`Haskoin.Store.SharedNodeSpec`, Bitcoin Core, Bitcoin
Cash Node where the files differ): a store that shares the folder of a
running node follows blocks and a reorganisation from the genesis block; after
`SIGKILL` the new instance vouches only for what the flush covered, every
block of the new chain is found, and a store that followed through the crash
answers as one started after it. A raw block read at a place that holds
another block is the block, or not found, never the other bytes. Read in the
sources of both nodes, not tested on a real network: within an instance a node
only appends and truncates only unused room, and leftovers lie after what the
present instance wrote. [testing.md](testing.md) says how to run the tests.

## In the store

**At its start.** Before the database is opened, the store decides where
its blocks are (`decideFiles`). That needs the node's log path and its best
block, so the store asks the node, again every second while it does not
answer. The database checks the folder (`settleBlockMode`), and the store
opens it with `openNodeReader`. The watch starts from the first block file:
a first block of another network (`GenesisDiffers`) stops the start.

**At the tip.** Before each walk the follower updates the watch. For each
block that it takes in, it takes the places that the database recorded for it
if the node vouches for them and they hold the block (a block taken back and
taken again), or else locates the block in the node's files (once more after
another update, and once more after a walk again from the cursors). It reads
the block at its place and checks it, and its places, block and undo record,
are written in the batch of its import. The node writes a block and its undo
record before it makes the block part of its chain, so a block that the node
has and three looks do not find is a fault of the files, not a wait.

**Checking the store's chain.** At the first walk of the store, after each
new session of the link, and after the node started again (another manifest),
the follower looks at the blocks of its chain that may be in the files from
the first not left for good, and at the 1,024 blocks below them ("The files
from the first not left for good", above): on a main network about two
thousand blocks; on a database that followed from the genesis block, every
block. The first check of a run reads each block whole, and its recorded undo
record, and asks the database nothing for it ("Which undo record", above). It
logs how far it has gone every 500 blocks, and how long it took at its end.
Until it ends, the check `node` of `/health` fails with `following` false and
a `checking` of `{"done": 500, "total": 2100}`
([node.md](node.md), "What `/health` says"), and the check `blocks` fails
too, as the node's best block is not asked for until the check is done
(`followerChecking` of `Haskoin.Store.Follower`). A check after a new session
of the link alone finds the places where they were, with two short reads a
block, and says nothing. Each block costs the read of the block and of its
undo record, and a look in a map, whatever the records before it: linear in
the bytes read, and each undo file is walked once in a check.

It asks the node first, in one batch of `getblockhash`, which blocks are on
its best chain at those heights: a block that the node no longer has is not
looked at, and the walk takes it back, which reads nothing of the files. For
a block that the node has, a place that
the node vouches for is checked where it is, from its frame and header
and the checksum of its undo record, with no walk; a durable place that
fails that check stops the store (`DurableMoved`), once a check has
passed since the node started. Any other block is located:

| The node's files hold the block | What the store does |
| --- | --- |
| at its recorded places | nothing |
| and the database recorded no places for it: the genesis block of a new database, which the store writes itself | reads it there, checks it, writes its places, and logs them |
| at other places | reads it there, checks it, writes its new places, and logs a warning that names the block, its old places and its new ones |
| at its recorded block place, with an undo record that holds the same bytes as the recorded one (twins, "Which undo record") | writes its new places, and says nothing |
| nowhere | stops following, until a walk finds the files right |

The database holds only the places of a block and of its transactions
(`BlockFileKey`, `TxPlacesKey`), so a block that moved needs only its
places written again. Until a check
passes with no start of the node in the middle, no block is durable.

**Reading a block to answer a request.** Between a crash of the node
and the check above, and for ever for the blocks that the store took
back, the database holds places where the node may have written other
blocks. So no bytes read at a recorded place leave the reader unless
they are the block asked for. A raw block (`getRawBlock` of
`Haskoin.Store.Database.BlockIndex`, which serves `/block/:hash/raw`,
the other raw blocks and the raw transactions of a block) must start with
a header that hashes to the block's hash. The transactions of a block
(`blockTxData` of `Haskoin.Store.Database.Bodies`) need that
header, the block's number of transactions, and an undo record whose
checksum over the hash of the parent holds. If the bytes are not the
block, the reader asks the follower where the block is now
(`followerRelocate`): this wakes the follower to check its chain at
once, an event and not a clock. If the block is still on the store's
chain and the node says it has it on its best chain, the follower
locates it in the node's files, checks it, and the reader reads it
there. A block off the store's chain, or one that the node forgot and
the store has not taken back yet, is not looked for: the node has it
nowhere, or has it on its chain again, where the store takes it in
anew. When the files do not hold the block, a raw block is not found
(the error for a block that the files do not hold), and a transaction of
the chain is an error (`BodyMissing`): the database keeps no copy of
it. A request is never answered with other bytes.

A raw block costs one double SHA-256 of its 80-byte header for each read. A
transaction read by itself is taken only if its bytes hash to its id, and its
coins only if there are as many as it has inputs
(`Haskoin.Store.Database.Bodies`). The check is made at every place, durable
or not, because the reader does not know which places are durable. The
importer reads its blocks through the watch, which checks the hash and the
Merkle root (`fetchBlock`).

### A block that the files lost

A revert reads the block and its undo record in the node's files, at the
places that the import recorded, with the same checks as any read: the
header must hash to the block, and the undo record's checksum over the
parent's hash must hold. The node keeps both records of every block that
it connected, on its best chain or off it, so a reorganisation of any
depth reads them there; the store keeps no copy of its own.

The accepted cost is one sequence of events. A node killed before it
flushed forgets its newest blocks, writes others over their places, and
makes a chain without them. While the node is behind the store, the store
waits for it and takes nothing back (`Behind` of `Haskoin.Store.Follow`):
the node may well be given the same blocks again. Once its best chain
holds another block at the height of the store's tip, the store must take
its block back, and the files no longer hold it: the revert changes
nothing and fails (`BlockNotInFiles`), and the store stops for good
(`Gone`), naming its block, the node's block at that height and why. Only
a new database mends it: the operator deletes the store's database and
starts the store again, which bootstraps or follows from the genesis
block.

## What stops the store

Nothing found wrong in the node's files is repaired in silence. Each cause
stops the following, logs an error, and fails `/health` by its `node` check
(`following` is false, and `stop` says why). The causes, and how each ends,
are in the table of [node.md, "What stops the store"](node.md#what-stops-the-store).
Those of the files are: a first block file that does not start with the
genesis block (`GenesisDiffers`), a durable place that no longer holds its
block (`DurableMoved`), and a file shorter than its durable records
(`FileShrank`). These three are for good (`filesStopKind`): the node was
reindexed, or its folder was replaced or cut, and the places that the store
recorded are of another folder; only a new database mends them. The others
(bytes that are not the block, no undo record, a block of the store's chain
missing from the files, files that cannot be read) end by a walk once the
files or the node's best block change. A node that started again
(`Reopened`) stops nothing: the store's chain is checked again.
