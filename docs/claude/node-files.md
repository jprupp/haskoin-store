# The files of a node: details

Moved from CLAUDE.md. Read it when you touch `Haskoin.Store.NodeFiles`, the watch, or tests of the node's files.


- `Haskoin.Store.NodeFiles` and its modules read the block and undo files
  of both nodes and map a node's chain from them. They check no rule of
  the chain: keep it so, the node is the judge.
- No module of a running store writes a `blk`, `rev` or `xor.dat` file
  (`Haskoin.Store.BlockFiles`). A test or benchmark that needs files of a
  made-up chain writes them with `Haskoin.Store.Integration.BlockWriter`
  and imports with their places (`startChainIn`, `mineIn` of `Histories`).
  The database holds no transaction (`Database.Bodies`): a test that calls
  `importBlock` itself gets `BodyMissing` on a read. Import with
  `importWritten` or `mine` of `Histories` on an `openLayered`
  database, which write the block to files of their own first.
- A node of the tests keeps its data directory in the folder of its pod,
  and a store reads it at `Node.blocks`.
- A test that drives `Node.Watch` itself must look for a block as
  `Shared.placeOf` does (an update, then `deepen` and an update): after a
  restart of the node, a block written over leftovers that a walk read is
  found only that way (`locateAll` of `SharedNodeSpec`). `HeldByNode` only
  for a block that the node has: a look for a forgotten one that moves the
  cursors hides the node's next blocks (`restartSpec` of `WatchSpec`, made
  with `rewindWriter`).
- A test of the watch on a bootstrapped chain of many block files:
  `withBootstrapped` of `SharedSpec`. Blocks written out of order with
  `writeChainBlock` make the bootstrap refuse an undo record
  (`UndoChecksum`): it pairs them by their order, so write the blocks with
  `writeRecords` and no undo, then `writeConnected` in the chain's order.
- `locate` takes an undo record only if its coins are the outputs that
  the block spends (`Spends`). Undo data made up with `writeRecords` gives
  `SpendsUnknown` or `NoUndoYet` with the coins of a chain: pass
  `madeSpends` (`WatchSpec`); for real blocks `folderSpends`, and
  `writeSiblings` of `Integration.Spends` for siblings of one parent.
- Haddock: `t'Coin'`, for a type and its constructor of one name in the
  module, was still reported ambiguous by `haskell-dev docs`; `@Coin@`
  passed. A type synonym of another module links as `'Spends'`, imported.
  `(t'TxKey')` right after a parenthesis renders as a "t" and a link to
  the constructor ("a namespace letter shows"): put a word before `t'`.
- A test of the cost of the check of a bootstrapped chain:
  `withBootstrappedOf` of `SharedSpec` takes the count of blocks, the size
  of a block file (a block of a coinbase alone: 179 bytes) and the blocks
  (`heavyBlocks`: 3,000 inputs a block). Match it without slashes.
- A probe that times a list of lazy results with `evaluate . length`
  times the spine only: time the whole path that uses them (`storeSpends`
  looked 3 times cheaper alone than inside `locate`).
- `showingLog` of `SharedNodeSpec` prints the log without `Best block`
  lines, then the last 10 lines of all: the end shows twice, which is not
  a walk done twice.
- The regtest chains of the tests have one genesis size and small blocks:
  a fixed read length passed them and refused testnet4. A reader of the
  files gets a test of each size class (`genesisSpec` of `WatchSpec`).
- Their specs read `test/data/regtest` (its README lists each case by
  height), and `Haskoin.Store.NodeFiles.ChainMapSpec` exports the loaders
  that the other specs of the files use.
- The tool `haskoin-node-files` has its logic in `tools/node-files/lib`,
  a source folder of the test suite too (`Haskoin.Store.NodeFiles.ToolSpec`).
- The map costs about 260 bytes a block, a peak of 472 MB for a million
  blocks, measured on the release build with `+RTS -s` (with `-T` too,
  the report is silent).
- In `test/data/regtest`, the main block 210 and a stale sibling have
  undo records of the same bytes, and the watch may give either: compare
  undo records by their bytes (`undoBytesAt` of `WatchSpec`), not places.
- The memory of the watch on a chain of real size: a regtest node mines
  300,000 empty blocks into one file; unload its wallet first (with it,
  33 blocks a second), and `setmocktime` 10,000 s later every 5,000
  blocks, or it refuses `time-too-new`. Read the live heap from `+RTS -hT` (each census
  is a major collection) or `-S`, never `gcdetails_live_bytes` of a minor
  collection, which counts the old generation's garbage.
- A store run by hand on a node in Podman: the store takes the node's
  ZeroMQ addresses from the node, so mount the node's data at the same
  path inside and out (`-v D:D -datadir=D`). Copy the built binary from
  `stack path --local-install-root`: the root changes with the snapshot.
- A loop of the store that wakes more often than every 0.3 s while it is
  idle keeps GHC from collecting it as an idle program, and the garbage
  of the start stays resident: count the `Gen:  1` lines of `+RTS -S`
  on an idle store (README, Memory).
