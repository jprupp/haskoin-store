# Shared files

How a store reads the block files of its node on the node's machine, when it refuses to start, and why a crash
of the node cannot make it read wrong bytes. Read it to set up file access between a node and a store, or to
change the watch.

## In short

A node keeps every block of the chain in its block files: hundreds of gigabytes. The store, on the same
machine, reads them in place and keeps no block files of its own. It finds each new block in the node's files,
records where it is, and reads it from there whenever a request needs it.

Within one run the node never moves a block. After a crash it can write other blocks over the last ones. So the
store checks the places of its chain's blocks whenever the node may have restarted.

The code:

- `Haskoin.Store.Node.Locate`: where the node's files are, and whether the store can read them;
- `Haskoin.Store.Manager.Files`: the decision at the start of a store, and the start of the watch;
- `Haskoin.Store.Node.Watch`: finding a block, and knowing when its place is safe;
- `Haskoin.Store.Node.Shared`: the watch as the follower holds it, and a block read and checked at its place;
- `Haskoin.Store.Node.Spends`: the coins a block spends, which tell its undo record from a sibling's;
- `Haskoin.Store.Follower`: the walk, and the check of the store's chain;
- `Haskoin.Store.BlockFiles`: `BlockReader`, the only way to read a node's folder, with no function that
  writes ([block-files.md](block-files.md));
- `Haskoin.Store.Database.Bodies`: the bytes of a transaction and its coins, read at their places.

## Words used here

The words of the whole store are in [README.md](README.md). The node is the one the store follows.

- **A record**: a block, or the undo record of a block (the coins it spends), as the node writes it in its
  files. Its **place** is its file number, offset and size.
- **A flush**: the node writes its block index to disk, after writing its block and undo files.
- **Durable**: a place that a flush covers. The node never writes over it.
- **Left for good**: a block file that the node will never add a block to.
- **An instance**: one run of the node, from its start to its stop.
- **Leftovers**: records that a crashed instance wrote after its last flush. The next instance no longer
  knows them and writes over them.
- **Vouched for**: a place that the present instance wrote, or that is durable. The node writes nothing over
  it until it restarts.
- **The follower**: the part of the store that follows the node's chain ([node.md](node.md)).
- **The watch**: what the store knows of the node's files: the records found and not yet used, and where it
  stopped reading each file (`Haskoin.Store.Node.Watch`).
- **A walk**: a read of a file record by record, from a point to its end.
- **A cursor**: in each file, the end of the last record the store took in this instance ("How the store
  stays right").

## Finding the folder

A node and a store on one machine keep the chain once. The node must run on the store's machine, or its
`blocks` folder be mounted there ([fleet.md](fleet.md), over NFS, given with `--node-blocks`), with files the
store's user can read. If the store cannot find or read them, it does not start.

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

A folder that is missing, unreadable, or not the node's stops the store with what the user can do
(`describeDecision` of `Haskoin.Store.Node.Locate`): run the node on this machine or mount its blocks folder
here, give the folder with `--node-blocks DIR`, and run the store as the node's user or give the store's user
read access ("File permissions" below). The store does not ask whether the node is on this machine: a node on
another one gives a log path that names a folder of its own machine, which is missing here or holds no block
file with the node's best block, and the store stops the same way.

## File permissions

The node creates the files the store reads, so the node decides who can read them, and the two nodes differ:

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
- **The second** gives read and search on `blocks/` itself, and sets its *default* entries, which every file the
  node creates there later inherits. That is what makes new files readable despite Bitcoin Core's fixed umask
  0077: both nodes create files with a plain `fopen` and never change their mode afterwards. Each default entry
  keeps what the node's own files have (the owner `rwx`, nobody else) and adds the store's user, with a mask
  that lets it read.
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

That is all the store does there, in a bootstrap as well: it lists the folder and reads the sizes of its
`*.log` files from the folder's entries (`readIndexStamp` of `Haskoin.Store.Node.Watch`). The manifest names
and log sizes tell a flush and a start of the node. It never opens a file of the folder (the LevelDB database
is the node's alone), so those files need no entry. The files the store and the bootstrap read are the block
and undo files of `blocks/`, which the three commands above cover. If the block index is elsewhere
(`-blocksdir` moves the block files and leaves the index in the data directory), the same command goes on that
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

The first start records the folder in the manifest of the database (the tag `block-mode`): the node's blocks folder
and block index, as absolute paths. A start that would read another folder is refused with exit code 1 (`ModeChanged`)
and nothing changes, since every place in the database belongs to the first folder. Name the recorded folder with
`--node-blocks` if it is still the node's; to read another, build a new database.

## Finding a block

When the node announces a new best block:

1. The store **updates its watch**. It walks the node's last block file,
   and the files after it, from where the last walk stopped, and the undo
   files from the same number. It reads about 100 bytes a record, and each
   record once while the node runs: at the tip, one record.
2. It **locates** the block: its first copy in the order of the files, and
   the undo record of the same file that is the block's: the only one that
   can be, or else the first whose coins are the outputs that the block
   spends (see "Which undo record" below). A copy past what the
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
block spends, or the only ones that can be the block's. Nothing else is checked: the node is the judge of the chain.

### Which undo record

The checksum of an undo record is the hash of the parent's hash and of the undo data (`WriteBlockUndo` of both
nodes). It names the parent, not the block: every block of one parent has a record whose checksum fits it, as
long as it has as many transactions. After a reorganisation between two such blocks, the node wrote the stale
one's record first, and both records lie in the same file. If the store did not take the stale block in (it
came and went between two walks, or the store restarted in between), the block of the chain would get its
sibling's record, and reads of its transactions would give the sibling's coins as the outputs spent.

**The only one that fits.** Nothing in an undo record names its block: the node leaves the coinbase, whose id
would, out of it. But the node writes a block's undo record before it puts the block on its chain. So once the
node has the block, a walk of the undo file from the cursor to its end finds the block's own record. The store
then takes the records whose checksum fits the parent and that have the block's shape: as many coins for each
transaction as it has inputs. If there is only one, or all are the same bytes, that is the block's record, and
nothing else is asked (`ownUndo` of `Haskoin.Store.Node.Watch`). This is nearly every block. It holds only for
a block that the running node has: if the node started again since the last update of the watch, or may have
forgotten the block, the coins tell. They also tell for a block with fewer inputs than the watch holds undo
records in its file, so that a file of very many small blocks is not walked for each of them.

**The coins.** When records of two blocks fit, a record is the block's only if every one of its coins is the
output its input spends: the amount, the script, the height, and whether a coinbase made it, as the store
holds them (`firstFit` of `Haskoin.Store.Node.Watch`). The outputs come from the store's database as of the
block's parent (`Haskoin.Store.Node.Spends`), and from the block itself for those it makes:

- **Taking a block in.** The follower takes back the blocks of the branch the node left before it looks for a
  block of the new one, and looks for each block when its parent is the store's best block
  (`Haskoin.Store.Follow`). So the unspent coins are those of the parent's chain, and every output the block
  spends is among them, in one read of the database.
- **The check of a block of the store's chain**, at a start of the store or to find a block that moved: the
  outputs the block spends are already spent. The input that spends an output is in the spenders of the chain
  (`storeSpends` of `Haskoin.Store.Node.Spends`), and counts if its transaction is in the block itself. The
  spending transaction is read in the node's files at its place, with the coins of its undo record, compared by
  amount and script only.

**The check at a start does not ask the database.** The coins `storeSpends` gives for a block are read in the
block's recorded undo record itself, so the check finds the record by its own bytes (`copyOfRecorded` of
`Haskoin.Store.Node.Watch`):

1. It reads the recorded record and takes it only if its checksum fits the block's parent and it has the
   block's shape: as many coins for each transaction as it has inputs, and for an output the block makes and
   spends itself, that output.
2. It finds the copies of that record among the records the watch holds, by the first 8 bytes of the checksum.
   The first copy in file order is the answer: the recorded record, or a twin before it.
3. If the recorded record does not fit, or the watch holds no copy of it, the look tries every record of the
   block's count of entries, as above.

An output that neither gives is unknown, and nothing stands in for it: the record is not told
(`SpendsUnknown`), and the follower stops as for an undo record that is not written yet and looks again when
the node's files or best block change ([node.md](node.md), "What stops the store"). A store whose database
lacks an output of its own chain is broken, and stays stopped with the reason on `/health` until it is built
again.

Two records of the same bytes, as those of two blocks of a coinbase only on a test network, are twins: either
is the undo data of both, and the store takes the first copy, which lies before any leftover of a past
instance. At a start of the store, a recorded record that is the twin of the one found is mended without a
word (`Twin` of `Haskoin.Store.Node.Shared`).

The bootstrap does not need this look: it checks the coins of every undo record against the outputs made
([bootstrap.md](bootstrap.md), "What is checked, and what is trusted").

### One look, one read of each thing

A block on the tip always lies past what the watch vouches for: the node has just written it. So its look
answers twice: the first answer finds the places, then the store walks the gaps from the cursors, in case the
node wrote an earlier copy over a leftover, and the look answers again on what the walk found (step 2 above).
Reading everything anew each time would cost more than the import, so a look keeps what it read whole
(`locate` and its `Memo` in `Haskoin.Store.Node.Watch`): the block read at a place with its hash and merkle
root checked, the undo records of the block's shape, and, if they were needed, the coins the block spends (the
database does not change during a look) and whether the undo record at a place holds them. The look gives the
block it read to `fetchBlock`, which reads it no more.

The second answer does not see bytes that the node writes over a place in the milliseconds between the two
answers. They could change right after the look anyway: what a look finds was true when it read it, and every
place is read again after the node starts again, which is when it may write over a record. A block or undo record
that the node had not finished writing is not kept: it is read again.

The node's files are masked on Bitcoin Core (`blocks/xor.dat`, a key that turns with the offset) and framed
with a magic of their own on Bitcoin Cash Node, whose undo data carries token prefixes. The readers of
`Haskoin.Store.NodeFiles` handle both.

## What a crash does

Both nodes were killed with `SIGKILL` and their sources read:

1. The node restarts at the best block of its last flush and forgets every block after it.
2. It writes the next block where its last flush said its last file ended, over what it wrote after that flush.
3. That file is the last one of the flush, even when the node had moved on to later files. The later files are
   written again from their first byte. So a file the node left is not left for good until a flush follows.
4. Undo records are written again the same way.

On regtest the forgotten blocks never return. On a real network the node downloads them again, perhaps in
another order, so a block can be in the files twice: its new copy, and a leftover.

## What a node does while it runs

From the sources of both nodes (`FindNextBlockPos`, `FindUndoPos`, `FlatFileSeq::Allocate` and
`FlatFileSeq::Flush` of Bitcoin Core; `FindBlockPos`, `FindUndoPos` and `FlushBlockFile` of Bitcoin Cash Node):
within one instance, a node only appends to its block and undo files and never writes over a record.

- A block goes at the used size of the last block file, which grows by the record. A new file takes the next
  number. A block the node has is not written again.
- An undo record goes at the used size of the undo file of the block's own number. That can be an older file
  than the last block file: blocks arrive out of order and are connected in order.
- Room reserved ahead lies after the used size. The node cuts a file to its used size when it leaves the file
  or stops. Bitcoin Cash Node cuts an undo file that later grows again, at its end.
- Bitcoin Core with an assumeutxo snapshot appends to two block files at once: blocks below the snapshot's
  height to one, the others to the other. Each is still only appended to. The store follows such a node and
  waits for the blocks below the snapshot as for any block the node does not have.

## How the store stays right

**The first copy.** A new instance writes each file in order from the end of its flush, and cuts a file to its
size when it leaves it. So every leftover lies after what the present instance wrote, and the node's own copy
of a block it has is the first copy in the files.

**Cursors.** In each file, the end of the last record that the store took in this instance, of a block the node
has, is a cursor. Below it, only this instance wrote or the records are durable, and the node writes nothing
there until it restarts. A place below the cursors is vouched for: a check of its frame and header is enough to
take it again, with no walk, as when the store takes back a block and then takes it again. Above the cursors,
records may be leftovers.

**Only a block that the node has moves a cursor.** The store asks the node whether it has a block on its best
chain before it looks for it in the files, and only after an update of the watch. If no update has seen a
restart of the node since, the first copy is the node's own and the cursors move past it (`HeldByNode` of
`locate`). A block the node forgot has only leftovers and is not looked for. One that the node said it had
before a restart that an update saw since may have been forgotten (`MaybeForgotten`), and its look moves no
cursor. A cursor moved past a leftover would hide from every later walk the blocks the node writes below it,
since walks start at the cursors, and the next flush would make durable bytes that the node writes over.

**Each record read once.** Each update walks each file from where the last walk stopped. Before the store
takes a place above the cursors, the watch walks again from the cursors up to it: the node may have written its
own copy of the block over a leftover that the earlier walk had read. The cursors then move past those bytes,
which are not read again. A block that no look finds makes the watch walk again from the cursors. The watch
forgets every block it gives, since the database keeps its places. It holds only the records it found and did
not give, the blocks ahead of the store, and the cursors and floors. So a block costs the same work and memory
whatever the blocks before it since the last flush. `Haskoin.Store.Node.WatchCostSpec` counts the reads
that the store asks for, and checks that the records already read are not needed again.

**The files from the first not left for good.** The first walk reads every block and undo file from its first
byte, starting at the first file that may not be left for good (the tag `left-for-good` of the manifest). A store
that knows the places of its chain already ("What a restart remembers", below) walks only the bytes between them
and after them. In its
first download a node stores blocks as they come, out of order, so a block can lie before its parent in the
file. A store that bootstrapped starts from the first file of the last 1,025 blocks up to the end of its
bootstrap, and the follower moves it up as the node flushes and leaves files for good (`recordLeftForGood` of
`Haskoin.Store.Follower`). So on a main network the watch walks and holds a few files whatever the length of
the chain, and the check of the chain at a start (`checkChain`) looks only at the blocks that may be in them
and at a download window of 1,024 blocks below those. A database that followed from the genesis block has no
such key, and every file is walked.

**A block in a file left for good.** The watch walks no such file, so it holds none of its blocks. The check of
the chain still meets them: the window below the blocks that may be in the files walked, and on a node that
downloads out of order, blocks among those. For such a block the look takes the place that the database
recorded (`leftForGoodCopy` of `Haskoin.Store.Node.Watch`). That place is durable and is the node's own copy,
since a node never writes a block it has a second time. Its undo record is another matter. It is in the undo
file of the same number, which is not left for good: the node appends the undo record of a block of that file
whenever it connects it, which can come after the node moved to later block files. So the look walks that undo
file from its start, once in a check. The watch then holds its records and finds the block's own among them by
the checksum of the record that the database recorded ("The check at a start does not ask the database",
above). Without the recorded place, every store that bootstrapped on a main network would stop at its first
check.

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

The names of the manifests and the time at which the file `CURRENT` was
written, which each start of the node writes anew, name one instance of
the node (`NodeRun` of `Haskoin.Store.Node.Watch`). The time tells a node
that began its block index again from the first number.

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

## In the store

**At its start.** Before the database is opened, the store decides where its blocks are (`decideFiles`). That
needs the node's log path and its best block, so the store asks the node (`untilAnswered` of
`Haskoin.Store.Node.Rpc`: again every second until the node answers). The database checks the folder
(`settleBlockMode`) and the store opens it with `openNodeReader`. The watch starts from the first block file: a
first block of another network (`GenesisDiffers`) stops the start.

**At the tip.** Before each walk the follower updates the watch. For each block it takes in, it uses the places
the database recorded for it if the node vouches for them and they hold the block (a block taken back and taken
again). Otherwise it locates the block in the node's files (once more after another update, and once more after
a walk again from the cursors). It reads and checks the block at its place, and writes its places, block and
undo record, in the step of its import. The node writes a block and its undo record before it makes the block
part of its chain, so a block that the node has and three looks do not find is a fault of the files, not a wait.

**Checking the store's chain.** At the first walk of the store, unless it remembers a check in this instance of
the node ("What a restart remembers", below), and after the node restarted (another manifest), the follower looks
at the blocks of its chain that may be in the files from the first not left for good, and at the 1,024 blocks
below them ("The files from the first not left for good", above): on a main network about two thousand blocks; on
a database that followed from the genesis block, every block. The first check in an instance of the node reads each
block whole, and its recorded undo record, and asks the database nothing for it ("Which undo record", above). It
logs its progress every 500 blocks and its duration at the end. Until it ends, the check `node` of `/health` fails
with `following` false and a `checking` of `{"done": 500, "total": 2100}` ([node.md](node.md), "What `/health`
says"), and the check `blocks` fails too, as the node's best block is not asked for until the check is done
(`followerChecking` of `Haskoin.Store.Follower`). A new session of the link alone asks for no check: a node that
runs on only appends to its files. Each block costs the read of the block and of its undo record and a look in a
map, whatever the records before it, and each undo file is walked once in a check.

It asks the node first, in one batch of `getblockhash`, which blocks are on its best chain at those heights. A
block that the node no longer has is not looked at, and the walk takes it back, reading nothing of the files.
For a block the node has, a place the node vouches for is checked where it is, from its frame and header and the
checksum of its undo record, with no walk. A durable place that fails that check stops the store
(`DurableMoved`), once a check has passed since the node started. Any other block is located:

| The node's files hold the block | What the store does |
| --- | --- |
| at its recorded places | nothing |
| and the database recorded no places for it: the genesis block of a new database, which the store writes itself | reads it there, checks it, keeps its places, and logs them |
| at other places | reads it there, checks it, keeps its new places, and logs a warning that names the block, its old places and its new ones |
| at its recorded block place, with an undo record that holds the same bytes as the recorded one (twins, "Which undo record") | keeps its new places, and says nothing |
| nowhere | stops following, until a walk finds the files right |

The database holds only the places of a block and of its transactions (the `blocks` and `txs` tables,
[block-files.md](block-files.md)), so a block that moved needs only its new places. The files of the database never
change, so the new places are kept beside the record of the block, in the tag `mended-places` of the manifest
(`Haskoin.Store.Database.Mended`).
Until a check passes with no restart of the node in the middle, no block is durable.

**What a restart remembers.** While one instance of the node runs, it only appends to its files, so a place that
was right stays right, and a store that starts again under the same instance has nothing to check. The file
`checked` in the folder of the network says so (`Haskoin.Store.Node.Checked`): the instance of the node, the name
of the database, and a block that the files of the database hold, with its height.

- It is written after a walk that ended at the node's best block, once the files of the database hold every place
  that the check mended (`settledPlaces` of `Haskoin.Store.Database.BlockIndex`). A block that is still in memory
  counts too: its step has the old place in its record, and a fold may write that step before one that carries the
  new place. So after a check that mended a place, the file is written once a fold took a step from after the
  check, some hundred blocks later. A store that starts again before that checks its chain again.
- It is removed before a check begins, and synced, so a check that is cut short leaves no word of the last one.
- At a start, the store takes it only if the node runs in that instance, and the database has that name and holds
  that block at that height in its files. A database that was built again has another name, and an older copy put
  back in its place lacks the block. A file that is missing or does not read is no error: the places are checked.

The watch then takes the recorded places as the ones that it gave itself, reads none of the blocks, and walks only
the bytes between them and after them, where the blocks that the store does not have yet lie. It still compares the
length of each file with the places in it: a file that is missing or shorter than they need makes the store check
its chain. What the node did to its chain while the store was down needs none of this: the walk to the node's best
block takes back what the node left.

**The new places and a crash of the store.** The next start walks no file left for good, and trusts the places
recorded in those files. So `left-for-good` must never be on disk without the new places of the blocks that moved
before it rose. The follower mends the blocks first and raises `left-for-good` after, on the thread that imports.
Each step carries both tags as they are when it is made, and a fold writes the tags of its newest step in one
manifest. The steps that were not folded come back at the next start from files of their own, each with the tags it
was made with ([architecture.md](architecture.md#the-database-a-folder-of-flat-files)). What was mended after the
last block is lost, and a power loss may lose the newest steps, with the tags that only they carried. If the new
place of a block was among those, `checked` was not written yet ("What a restart remembers", above): the next start
walks the files from the older `left-for-good`, which hold the blocks that moved, and mends them again.

The tag has room for 8,192 blocks, about 1 MB. A node that crashes moves the few blocks that it had not flushed. If
more blocks moved than there is room for, the rest are kept in memory only, and `left-for-good` stays as it is until
a start of the store finds room for them all. The log says so. A block leaves the tag when a reorganisation takes it
back, or when it is imported again.

**Reading a block to answer a request.** Between a crash of the node and the check above, and for ever for the
blocks the store took back, the database holds places where the node may have written other blocks. So no
bytes read at a recorded place leave the reader unless they are the block asked for. A raw block
(`getRawBlock` of `Haskoin.Store.Database.BlockIndex`, which serves `/block/:hash/raw`, the other raw blocks
and the raw transactions of a block) must start with a header that hashes to the block's hash. The
transactions of a block (`blockTxData` of `Haskoin.Store.Database.Bodies`) need that header, the block's
number of transactions, and an undo record whose checksum over the parent's hash holds. If the bytes are not
the block, the reader asks the follower where the block is now (`followerRelocate`), which wakes the follower
to check its chain at once: an event, not a clock. If the block is still on the store's chain and the node has
it on its best chain, the follower locates it in the node's files, checks it, and the reader reads it there. The
reader notes the place in memory only (`noteMoved`): `left-for-good` rises only after a check, and the check keeps
the place in the manifest. A
block off the store's chain, or one the node forgot and the store has not taken back yet, is not looked for:
the node has it nowhere, or has it on its chain again, where the store takes it in anew. When the files do not
hold the block, a raw block is not found, and a transaction of the chain is an error (`BodyMissing`): the
database keeps no copy. A request is never answered with other bytes.

A raw block costs one double SHA-256 of its 80-byte header for each read. A transaction read by itself is
taken only if its bytes hash to its id, and its coins only if there are as many as it has inputs
(`Haskoin.Store.Database.Bodies`). The check is made at every place, durable or not, because the reader does
not know which places are durable. The importer reads its blocks through the watch, which checks the hash and
the Merkle root (`fetchBlock`).

### A block that the files lost

The store keeps no copy of a block's records, but it keeps the step of each of its 100 newest blocks in memory. A
reorganisation takes a block back by dropping its step: it reads no file, so it does not matter that the node
forgot the block, wrote others over its places, or reindexed ([architecture.md](architecture.md#a-reorganisation)).
A node killed before it flushed may forget its newest blocks while the store has taken them in. While the node is
behind the store, the store waits and takes nothing back (`Behind` of `Haskoin.Store.Follow`): the node may be
given the same blocks again. A reorganisation deeper than 100 blocks needs steps that the store no longer holds,
so the store builds its database again ([bootstrap.md](bootstrap.md)).

## What stops the store

Nothing found wrong in the node's files is repaired in silence. Each cause stops the following, logs an error,
and fails `/health` by its `node` check (`following` false, `stop` says why). The table in
[node.md, "What stops the store"](node.md#what-stops-the-store) lists the causes and how each ends. Those of
the files are a first block file that does not start with the genesis block (`GenesisDiffers`), a durable place
that no longer holds its block (`DurableMoved`), and a file shorter than its durable records (`FileShrank`).
These three are for good (`filesStopKind`): the node was reindexed, or its folder was replaced or cut, and the
places the store recorded belong to another folder. Only a new database mends them. The others (bytes that are
not the block, no undo record, a block of the store's chain missing from the files, files that cannot be read)
end by a walk once the files or the node's best block change. A node that restarted (`Reopened`) stops
nothing: the store's chain is checked again.
