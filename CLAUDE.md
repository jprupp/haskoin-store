# Instructions for Claude

## Build and test

- Build: `haskell-dev build`
- All tests: `haskell-dev test`
- One spec: `haskell-dev test Fleet.Redis` (a word of the module name;
  `--match "/Haskoin.Store.Integration/Regtest Bitcoin Core/"` narrows it)
- Documentation: `haskell-dev docs`
- `haskell-dev` is a script of [jprupp/tools](https://github.com/jprupp/tools),
  shared with the other packages, and not a file of this repository. It must
  be on the `PATH`. Its settings for this package are in `haskell-dev.toml`.
  A change to the script itself is a change to jprupp/tools.
- `stack build`, `stack test`, `stack haddock` and `stack bench` are the
  release build. Do not mix them with `haskell-dev` in one session. With
  no source changed, Stack keeps the objects of the other flags, so a
  `stack build` or `stack test` right after `haskell-dev build` runs code
  without optimisation; the next change to a source compiles everything
  again, and `stack bench` compiles with optimisation.
- `haskell-dev` builds without optimisation. Never time the store with it:
  the benchmarks run with `stack bench`, as the README says.
- `haskell-dev test --release` takes 62 to 77 seconds with 12 processes
  on a quiet machine (12 cores, 2026-12-08), 77 to 92 with 8; the sum of
  its shares is 600 to 900 s, and its longest shares 20 to 25 s each
  (`Integration` "the web server and the files", the worlds of
  `Fleet.Keeping`, `MirrorNodeSpec` "rounds of many transactions"). With
  another agent's work beside, the same run took 135 s. The run doubles
  when another suite runs at once, and the virtual machines of the local
  CI add half: compare two runs only back to back, the old binary beside.
  `taskset` does not pin the tests' containers: Podman gives them every
  processor, so a run on 8 processors cannot be had that way.
- A property runs 10 cases: the default of the suite is in `test/Main.hs`,
  and `--qc-max-success N` of the binary `spec` (not of `haskell-dev`)
  raises it for one run. A count above it needs a comment that says what
  the volume finds. Put the edges (boundaries, each branch, overflow, the
  orders of a few events) in an enumeration or an example beside the
  property, as `everyThree` of `MergeSpec` and `smallReorgs` of
  `Fleet.RedisSpec` do: breaks of the code at a boundary passed the old
  random counts of `CongestionSpec` and `ScanRecordsSpec`.
- A test that waits for something waits for its sign: a message of
  ZeroMQ, an RPC of the node that blocks, an STM variable, the rests of
  the mirrors (`lookUntil` of `MempoolSpec`), a pong of a WebSocket, a
  client that `CLIENT LIST` shows blocked. Only where none exists does it
  look again and again, with `holdsWithin` of `Integration.Wait`; never a
  `threadDelay` that stands for an event. Delays that remain test a timer
  or that something does not happen within a time.
  `Haskoin.Store.IntegrationSpec` has its environments as groups at the
  top of the module, each chain in two, so that each runs in its own
  process; keep a new environment at the top too. Eight processes at once
  use about 1.2 GB more than one, with the containers.
- To know that a store's pool will not change while its node stays as it
  is, read `runnerRest` of `Mirror.Run` (`converges` and `atRest` of
  `MempoolSpec`), never a timer: it cannot see a message still inside the
  ZeroMQ socket, so `settles` keeps the old two-second look once for each
  kind of event. A test that reads it registers its store in `bed.mirrors`.
- A pod with a node: `nodePod` of `Integration.Node`, ready when the node's
  RPC answers. podman-test's own readiness runs a `podman exec` per bridged
  socket at each poll, and Podman serialises the calls of the whole run
  (about 0.35 s for a pod's life). Tried and no help: `events_logger =
  "none"`, `--log-driver none`, cgroupfs, `--cgroups disabled`.
- A test of Podman that passes here and in `ci-local --vm` but fails on
  GitHub: the runner has Podman 5.7 with slirp4netns and pasta, and sets
  `XDG_CONFIG_HOME` (Podman then makes a missing HOME); the VM has no
  slirp4netns. The image of `ci-local` without `--vm` has both programs.
  A child of the test program runs `podman info` while it builds the specs
  unless `PODMAN_TEST_SKIP` is set (`podmanReady` of `Integration.Image`).
- A change of the pod's templates (`containers/pod/units/`) or table
  (`containers/pod/networks`): `QuadletSpec` runs `install --units DIR` in
  both modes and holds what the README promises; check the services Quadlet
  writes with `QUADLET_UNIT_DIRS=DIR /usr/libexec/podman/quadlet --dryrun
  --user` (both ways are rootless), for Podman 5.7 in the VM of `ci-local`.
  A run for real: `scripts/pod-test` (5 minutes a mode once the volume
  `haskoin-nix` holds a build, most of it the store's compile for the
  upgrade; most of an hour cold; it installs, upgrades and uninstalls), and `--system`
  in `ci-local --vm --job script`, not in CI; Quadlet's traps are in
  docs/containers.md.
- The NixOS module (`nix/nixos-module.nix`) renders the same units with
  `install --units --system` in a Nix build: a new file that `install` reads
  must join `podFiles` in `flake.nix`, or the module's build fails. Prove it
  with `scripts/release-tests nixos-pod` (2 minutes once the store is built).
- A change of the pod packages (`packaging/pod/`), `install --image` or
  `containers/pod/setup`: `scripts/release-tests pod-package-prepare DIR all`
  first (15 minutes after a change to the README, which is in the image),
  then `pod-package-vm DISTRO --prepared DIR` (5 to 15 minutes each).
  The Podman events of the system user are in the machine's journal
  (`SYSLOG_IDENTIFIER=podman`), not the user's; with lingering off its
  Podman answers nothing, so `pod-probe.sh` reads its storage's files.
- The NixOS test driver, run by hand, keeps the machine's disk in
  `XDG_RUNTIME_DIR` (`/run/user`, RAM): set it and `TMPDIR` to a short folder
  on disk (its sockets must stay under 108 characters), as `nixos_vm.py` does.
- Tests name no address or port of the machine, but those whose subject is
  a port (`RedisChoiceSpec`, `StartSpec`): they take a free port of
  `127.0.0.1` from the kernel. Otherwise a node, Valkey
  or any other program runs in a container of podman-test, reached through
  a Unix socket of its pod; nothing uses a Bitcoin Core or a Bitcoin Cash Node, or another
  program such as openssl or curl, of the machine. A web server of the tests
  listens on a Unix socket (`listening` in `IntegrationSpec`). What an honest
  node does is tested against a real one, not a mock. SELinux lets the tests connect to a socket that a
  container made, not a container connect to one that the tests made: such
  a container runs with `--security-opt label=disable` (`tlsTest`).
- A new test against a real node runs on Bitcoin Core, and on both nodes
  only for a row of "What differs by node" in docs/coverage.md, which names
  the test that keeps each difference: add the row with a new difference.
  Each environment of `IntegrationSpec` costs a pod start (10 s).
- A node that a test starts never listens for peers nor maps a port:
  Bitcoin Core asks the router to open its peer port (NAT-PMP, PCP) when it
  listens, and the owner's router did, at every run. Its options are
  `quietNetwork` of `Integration.Node`, for every node and `bitcoin.conf`.
- The nodes of the tests run with `-checkmempool=0 -checkblockindex=0`
  (`nodeContainerAt`). A node of a test started without them, on
  regtest, checks its whole mempool after each transaction: Bitcoin
  Core then takes a dozen transactions a second once it has thousands.
  The nodes of the tests have a mempool of 16 MB: about 10,000 of
  `chainOf`'s transactions, and `sendrawtransaction` says "mempool full"
  past that.
- `Haskoin.Store.MempoolSpec`, `Haskoin.Store.MirrorNodeSpec` and
  `Haskoin.Store.NodeAxiomsSpec` are the tests of the mirror of the node's
  mempool against Bitcoin Core and Bitcoin Cash Node: a store that must end
  with its node's mempool, and what the mirror assumes of a node. Each test is a group with a pod of its
  own. They read `/mempool?limit=1000000`: the default page is 100, and a
  larger one is cut down to `maxListItems`, 200,000.
- A failure of the random runs of `MirrorSpec`: replay its script and
  choices with `wander` in a `main` built as `scripts/check-mirror.sh`
  builds (GHC alone, a minute), not the store. A ghost of the model about
  the node's mempool must count what left and came back while an answer
  was on its way (`leftN`): `normal` sees only the states between steps.
  The property pins 300 cases, so `--qc-max-success` does nothing: run
  the release `spec` over many `--seed`s (2,000 seeds take 14 minutes).
- "connect: resource exhausted (Resource temporarily unavailable)" or
  "Connection reset by peer" on a node's Unix socket in a test: the `socat`
  relay of podman-test keeps room for five waiting connections. warpy from e96f918, and core's
  ZeroMQ subscriber from 6c3d041d, wait for room instead of failing with
  the first, but `NodeAxiomsSpec` with
  `fetchConnections` at 8 or 16 still fails with the second: keep it at 4.
- A new call of the node's RPC: make it a typed method (core's, or one of
  `Haskoin.Store.Node.Rpc`), add it to `followMethods` and to the
  README's whitelist. The nodes of the tests
  let the store call those lists only (`storeAccess` of
  `Integration.Node`): a method left out fails with HTTP 403, and
  `Node.RpcSpec` fails on a list that differs from the code.
- `StartSpec` runs "the user's node" in a pod of podman-test
  (`withUserNodeWith`): its data directory, `bitcoin.conf` and ZeroMQ
  sockets at the same paths inside as outside, `rpcbind=0.0.0.0` and
  `rpcallowip` in `[regtest]`, and the port that Podman published appended
  as `rpcport`, or the store cannot reach it. Each example has its own home
  (`Environment`), so the machine's node and Redis are never found.
- A regtest node with its genesis block alone is in its initial block
  download: a store started with an empty database waits for it
  (`Haskoin.Store.Prepare`), and a test hangs until a block is mined. Mine
  one before the store prepares, as `hasData` of `StartSpec` does.
- "Ambiguous record update" (`-Wambiguous-fields`): two records of the
  scope share the field, as `blocks` of `FollowNode` and `Node`. Qualify
  it (`f {Follow.blocks = ...}`), or build the record whole.
- A store that does not sync with its node in time, which happened a
  few times on Bitcoin Cash Node without being understood yet, prints what
  the node and the store say of their sync and the last 400 lines of the
  log of the store, whatever `HASKOIN_TEST_LOG` says (`syncDiagnostics`).
  Read them before running such a failure again.
- In one run of four, a test failed with `InsecureConnectionDenied`, an
  exception of the HTTP client, and passed when run again with the same
  seed. Its cause is not known. Run it again before taking such a failure
  for a fault of the change.
- A change to a header of `cbits/` alone recompiles no `.c` that
  includes it: a build kept a `haskoin_store_mark.c` of the old record
  size, and its bootstrap failed with funding records that name no
  transaction. Touch each `.c` that includes the header.
- A change to the size of a record of the scan changes literal figures
  in `ScanPlanSpec`, `PlanSpec`, `ScanFilesSpec`,
  `ScanRecordsSpec` and the static
  asserts of `cbits/`: run `haskell-dev test Settled` and recompute each.
- A change of what the import writes (`Haskoin.Store.Logic`) is a change
  of the bootstrap too: `Bootstrap.EqualSpec` compares every family of a
  bootstrapped database with a followed one. Run `haskell-dev test
  Bootstrap`; its counterexample names the family and the first key.
- A revert reads the node's files alone (no copy since database version
  31): a revert test on a database needs block and undo files, as
  `revertedProperty` of `LogicSpec` writes with `Integration.BlockWriter`;
  a reader with `blockFiles = Nothing` fails every revert (`BlockNotInFiles`).
- A read-only open of RocksDB given only some column families deletes the
  table files of the others when it closes (seen with 11.1, data lost):
  open every family that RocksDB lists, as `storedVersion` does.
- A node that forgets its newest blocks: `crash` of `SharedNodeSpec` (kill,
  start, load the wallet) after `gettxoutsetinfo none`, which flushes.
- The web server's routes are the endpoint values of haskoin-core
  (`Haskoin.Store.Api`), each a line of `webRoutes` of `Web.hs` with its
  cost and typed handler: a path, a parameter, an answer or its
  documentation changes in haskoin-core, never here. warpy-server parses
  every parameter before the handler runs, so a 404 that a handler finds
  comes after any 400 of the request.
- The refusals of the web server (answers of 300 and more) are kept in
  `test/data/wire/` and checked by "refuses every request of the corpus"
  of `IntegrationSpec` (`Haskoin.Store.Wire`). A change of an error answer
  fails it: run that test with `HASKOIN_WIRE_RECORD=1` and read the diff
  of the files before committing them.
- `Node.RpcSpec` finds the node's methods that the code calls by their
  names, unqualified: an endpoint of the API is used qualified
  (`Api.getBlockCount`), or it counts as a call of the node.

## The files of a node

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

## Concurrency

Every protocol that runs at once, in a store or across a fleet, is a pure
machine, a decision of `Haskoin.Store.Fleet.Atomic` or a Lua script that
decides it in one call, and `docs/concurrency.md` says which, who owns
each piece of shared state, and why no interleaving breaks it. A change to one of them updates that
document, and adds the property that the change keeps to the machine's
spec. Change shared state only from its owner, or in one STM transaction
that reads what the decision depends on.

What a write to Redis does to one cell is said once, in
`Haskoin.Store.Fleet.Atomic.Cells`, for the model of Redis and for what a
decision sees of its own writes. Its properties are in
`Haskoin.Store.Fleet.Atomic.CellsSpec` (`haskell-dev test Cells`): a
change to it, or a new kind of write, is not done until they pass. Its bytes are a type of any kind:
Liquid Haskell does not load `ByteString` here.

The shared mempool in Redis is written only by the keeper's batches of
`Haskoin.Store.Fleet.Pool.Write`: read, planned in Haskell, and written
in one `MULTI` that Redis carries out only if the keeper's tenure and the
counter of versions (`pool:ver`) are unchanged. Its keys are named in
`Haskoin.Store.Fleet.Pool.Layout`, and nothing of it is deleted between
two blocks. The move of the tip, which publishes what was written ahead,
is a decision of `Haskoin.Store.Fleet.Pool.Decide`, and the cache of
extended public keys is changed only by the decisions of
`Haskoin.Store.Fleet.XPub.Decide`: Haskell that asks Redis
questions and lists writes, which `lua/atomic.lua` carries out only if
every answer is still the same. Do not write a rule of the fleet in Lua: a script that
fails after its first write leaves Redis half changed. A decision imports
`Haskoin.Store.Fleet.Atomic.Keys`, where a key has its kind in its type
and a write of another kind does not compile, and never the writes of
`Haskoin.Store.Fleet.Atomic`; a new key is named, with its kind, in the
record of keys of its module. A key under `fx:` is named with its
area (`inArea`, `cacheArea`): `wipe` deletes
the index that `atomic.lua` keeps of an area, never a walk of the keyspace
(`docs/concurrency.md`, "The index of an area"). A new kind of write is put
in `indexing` of `Haskoin.Store.Fleet.Atomic.Redis`. The pool's keys are in
no area, and `pool:ver` is never set back: `pool:epoch` tells a pool from
the one that a Redis that lost its data starts again.

A decision is carried out only if nothing that it read has changed, which
makes it right and does not make it happen: one that reads much loses
every race to those that read little. The move of the tip has the floor
for that (`docs/concurrency.md`, "The floor"). A new decision that writes
to the pool or to the cache gives way to it (`floorHeld`). A decision that
reads much needs a turn of its own. Test a decision at the size and under
the traffic of a full block: `crowded` in `Haskoin.Store.Fleet.DecideSpec`
and `unceasing` in `Haskoin.Store.MempoolSpec` are the examples. A test
that lets the node go quiet before it looks does not see a store that
cannot keep up. Test it too at the time that it takes on a slow machine,
with leases of ten seconds as stores have them: `longMove` carries a move
out twelve seconds after it was decided. A test whose move takes under a
second sees no limit of ten.

The scan of an xpub's entry runs only in `xpub.lua` (modes `bals` and
`page`); `window` of `XPubSpec` is the old Haskell scan, kept as the
oracle of `XPubPageSpec`. Random entries there are nearly all misses
unless the gap is 2 or more and the used addresses are dense, as its
generator makes them; its `edgeCases` must give each answer (a miss, short
or not, with and without transactions), which the test checks.

A test of what a member does as its store starts behind its node: a
regtest store catches up 60 blocks in less than a lease, so the warnings
of `TooFar` and `LeaseOver` that a slow catch-up gives do not show there.
Read the member's `turns` before the store's height at each look, as
`farBehind` of `Haskoin.Store.MempoolSpec` does: a turn taken behind is
then caught.

## The path into the shared mempool

The path from a node's mempool to the pool is the mirror
(`docs/mempool-mirror.md`, `scripts/check-mirror.sh`). Do not fix a
failure of it seen on a server by trying a build there. Reproduce it in
the model or in `Haskoin.Store.MempoolSpec` first.

## The nodes at a release

"Always pin the latest node version whenever we release haskoin-store."
(the owner, 2026-12-07). In practice, before a release:

- Find the newest stable release of Bitcoin Core and of Bitcoin Cash Node
  from the projects' own sites (`bitcoincore.org`, `bitcoincashnode.org`
  with its GitLab and its `announcements` repository). No release
  candidate, no test build.
- If one is newer than the pin of its Containerfile in `containers/`, pin its
  version, address and SHA-256 hashes there, as `docs/containers.md` says,
  and move every other place that names the version with it (README, docs,
  the helpers of the tests, CHANGELOG).
- Run the whole suite against the new nodes before the release.

## Database migrations

"In future versions of Store 3 I want migrations to be implemented. It's
just that no migration should happen from version 2 databases." (the
owner, 2026-12-08). In practice:

- A release after 3.0.0 that changes the layout of the database
  (`currentVersion` of `Haskoin.Store.Database.Version`) comes with a
  migration from the databases of the earlier releases of Store 3, with its
  tests and its documentation, so that a store that is updated keeps its
  database.
- No migration from a database of Store 2, nor from any layout older than
  that of 3.0.0, ever: such a database is built again from the node's
  files.

## Keep the documentation up to date with every change

Every change to this repository must update all the documentation it affects,
in the same commit or pull request. A change is not finished until its
documentation is. Before you finish, check each of these and update what the
change touches:

- `README.md`: features, installation steps, examples, configuration,
  tutorials, module overview and caveats. Code examples must still compile
  against the new code, and version numbers in examples must name the current
  release.
- `CHANGELOG.md`: describe the change under the next version.
- The API reference (`/swagger.yaml`, `/openapi.json`) is generated from the
  endpoint definitions of haskoin-core (`Haskoin.Store.Api`). Update them
  there whenever an endpoint, a parameter, a response field or an error
  changes.
- The configuration tables in `README.md`: keep them in step with the options
  and environment variables in `app/Main.hs`.
- Haddock in `src` and `app`.

The data types, their encodings, the endpoint definitions and the API client
are in haskoin-core (`Haskoin.Store.*`), another repository. A change to them
is made there, pushed, and then picked up here by the pin of `stack.yaml`.
- Module headers and declaration comments: add Haddock for every new
  declaration, and fix comments that the change made wrong.

If a change needs no documentation update, say so explicitly when you report
the change, with the reason.

## How to write documentation here

Documentation explains the purpose and spirit of the code, not only its
behaviour. For every module and every significant type or function, say what
problem it solves and why it is designed the way it is, including the trade-offs
and the alternatives it rejects. A reader should come away knowing when to use
it and when not to. Keep to the structure the README already has, and put new
material in the section where a reader would look for it.

Write it so that it can be read at speaking speed by someone who has not
read the code. The documents of `docs/` were once accurate and hard to
follow, for their author too. `docs/tip-first.md` (in the history, until
2026-12-07) is the model:

- Start with the problem, in everyday words, before any name of the code.
  A page of `docs/` opens with "In short" and "Words used here".
- Define every word of the project where it is first used, and use it for
  one thing only: "the tip", "a decision", "the floor". The words that
  the pages share are in `docs/README.md`.
- Short sentences, one idea each, the subject first. What happens in
  order is a numbered list, and a comparison a small table.
- Say what is and why. How it was found belongs in the commit, unless it
  is the reason.
- Say how a claim is known with the five words of `docs/README.md`: by
  construction, proved, checked, sampled, tested.
- A new page is added to the table of `docs/README.md`.

## Line length

Every line of code must be shorter than 120 columns. This covers Haskell
source, tests, `package.yaml` and cabal files, CI workflows, scripts, and the
code examples in the documentation. Break long expressions, type signatures
and import lists over several lines rather than letting them run on.

- **Long strings:** split them over several lines in the least cluttered way
  that works. Pick the form that leaves the fewest quotes, backslashes and
  operators on the page:
  - `unwords [...]` or `unlines [...]` for messages and prose, one piece per
    line;
  - string gaps for text that has to stay a single literal, with a backslash
    at the end of one line and another at the start of the next:

    ```haskell
    msg =
      "The first part of a long message, \
      \and the rest of it."
    ```

  - `<>` only when neither of those reads better.
- **Long constants:** split them too, even when they have no natural break,
  such as hexadecimal test vectors, keys, hashes and base64 data. Cut them into
  pieces of equal width so that they line up, and join them with string gaps
  or `mconcat`.
- **Exceptions:** sometimes a line cannot be split because of a limitation of
  the language or of a tool, for example a generated file such as
  `stack.yaml.lock`, a URL or other value that a tool reads only on one line,
  or a format with no way to continue a line. Leave such lines long, but keep
  them rare, and add a comment explaining why where the format allows one.

## Embedded scripts

Put multi-line scripts in their own files whenever possible, rather than
embedding them in other files: for example, move a long `run:` block of a
GitHub Actions workflow into a script under `scripts/` and call it from the
workflow. A script in its own file can be read, linted and run on its own.

When a script has to stay embedded, lay it out to be read: one command per
line, indentation that shows its structure, a comment for any step that is not
obvious, and no long chains of commands joined with `&&` or `;` on one line.

## Checks

Build the documentation with `haskell-dev docs` and make sure it has no
warnings about broken markup. The command ends with a check of the comments:
a change must add nothing to what that check reports. It has nothing to
fix but three types that exported signatures name and their modules do
not export (`Limit` and `DeriveAddr` of `Haskoin.Store.Common`,
`DerivedCache` of `Haskoin.Store.Database.Reader`). What it reports
wrongly is in `known-doc-problems.txt`, each with why; a real problem is
fixed in the comment, never added there. CI builds the documentation
too, with `stack haddock`, on Ubuntu 26.04 with its packaged libraries.

List the lines of 120 columns or more with
`git ls-files '*.hs' '*.yaml' '*.cabal' '*.md' | xargs grep -n '.\{120,\}'`,
and fix every one that is code and is not one of the exceptions above.
