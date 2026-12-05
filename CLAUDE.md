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
- `haskell-dev test --release` takes about 110 seconds with 20 processes
  (12 cores): the sum of its shares, 2,250 to 2,350 seconds, over 20; the
  longest share is about 33 s. More processes made each share slower and
  the run no shorter (32 tried); the run doubles when another suite runs
  at once. The largest sums: `MempoolSpec` 550 s, `MirrorNodeSpec` 300 s,
  `Fleet.DecideSpec` 185 s (CPU and Valkey), `PoolKeptSpec` 150 s.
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
- Tests name no address or port of the machine, but those whose subject is
  a port (`ContainerSpec`, `Container.RedisChoiceSpec`, `StartSpec`): they
  take a free port of `127.0.0.1` from the kernel. Otherwise a node, Valkey
  or any other program runs in a container of podman-test, reached through
  a Unix socket of its pod; nothing uses a Bitcoin Core or a Bitcoin Cash Node, or another
  program such as openssl or curl, of the machine. A web server of the tests
  listens on a Unix socket (`listening` in `IntegrationSpec`). What an honest
  node does is tested against a real one, not a mock. SELinux lets the tests connect to a socket that a
  container made, not a container connect to one that the tests made: such
  a container runs with `--security-opt label=disable` (`tlsTest`).
- The nodes of the tests run with `-checkmempool=0 -checkblockindex=0`
  (`nodeContainerAt`). A node of a test started without them, on
  regtest, checks its whole mempool after each transaction: Bitcoin
  Core then takes a dozen transactions a second once it has thousands.
- `Haskoin.Store.MempoolSpec`, `Haskoin.Store.MirrorNodeSpec` and
  `Haskoin.Store.NodeAxiomsSpec` are the tests of the mirror of the node's
  mempool against Bitcoin Core and Bitcoin Cash Node: a store that must end
  with its node's mempool, and what the mirror assumes of a node. Each test is a group with a pod of its
  own. They read `/mempool?limit=1000000`: the default page is 100, and a
  larger one is cut down to `--max-item-count`, 200,000.
- A failure of the random runs of `MirrorSpec`: replay its script and
  choices with `wander` in a `main` built as `scripts/check-mirror.sh`
  builds (GHC alone, a minute), not the store. A ghost of the model about
  the node's mempool must count what left and came back while an answer
  was on its way (`leftN`): `normal` sees only the states between steps.
  The property pins 300 cases, so `--qc-max-success` does nothing: run
  the release `spec` over many `--seed`s (2,000 seeds take 14 minutes).
- A new call of the node's RPC: make it a typed method (core's, or one of
  `Haskoin.Store.Node.Rpc`), add it to `followMethods` or
  `bootstrapMethods` and to the README's whitelists. The nodes of the tests
  let the store call those lists only (`storeAccess` of
  `Integration.Node`): a method left out fails with HTTP 403, and
  `Node.RpcSpec` fails on a list that differs from the code.
- `StartSpec` runs "the user's node" with `launch` of the container library:
  its data directory, `bitcoin.conf` and ZeroMQ sockets at the same paths
  inside as outside, and in `[regtest]` its `rpcport` (published at the same
  port), `rpcbind=0.0.0.0` and `rpcallowip`, or the store cannot reach it.
  Each example has its own home (`Environment`), so the machine's node and
  Redis are never found; the own node's peer port is a free one (`p2pPort`).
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
  in `ScanPlanSpec`, `PlanSpec`, `AddressesPlanSpec`, `ScanSpec`,
  `ScanFilesSpec`, `AddressesSpec`, `ScanRecordsSpec` and the static
  asserts of `cbits/`: run `haskell-dev test Settled` and recompute each.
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
- A node of the tests keeps its data directory in the folder of its pod,
  and a store reads it at `Node.blocks`. Such a store folds only blocks
  whose places it saw before a flush, and sees the flush at the next
  block: a test that waits for a fold flushes the node once the store has
  the blocks, then mines one (`generateFlushed` of `TipLayer.StartSpec`).
- A test that drives `Node.Watch` itself must look for a block as
  `Shared.placeOf` does (an update, then `deepen` and an update): after a
  restart of the node, a block written over leftovers that a walk read is
  found only that way (`locateAll` of `WatchNodeSpec`). `HeldByNode` only
  for a block that the node has: a look for a forgotten one that moves the
  cursors hides the node's next blocks (`restartSpec` of `WatchSpec`, made
  with `rewindWriter`).
- `locate` takes an undo record only if its coins are the outputs that
  the block spends (`Spends`). Undo data made up with `writeRecords` gives
  `SpendsUnknown` or `NoUndoYet` with the coins of a chain: pass
  `madeSpends` (`WatchSpec`); for real blocks `folderSpends`, and
  `writeSiblings` of `Integration.Spends` for siblings of one parent.
- Haddock: `t'Coin'`, for a type and its constructor of one name in the
  module, was still reported ambiguous by `haskell-dev docs`; `@Coin@`
  passed. A type synonym of another module links as `'Spends'`, imported.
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
- A bootstrapped store with a tip layer and no node: in a test, `withStore`
  of `SettledReadsSpec` (the regtest data, margin 125, then `follow`); to
  measure, `haskoin-store-bench settled-reads bootstrap` on the files of
  `bootstrap-chain`, then `bootstrap-chain fold-prepare`.
- A store started on a bootstrap has no settled block in its database
  (`getSettled`) until `takeOver`, which runs after `startShared`: code
  of the start that needs it reads the hand-over (`startShared`).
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

The shared mempool in Redis is changed only by the decisions of
`Haskoin.Store.Fleet.Pool.Decide`, and the cache of extended public keys
by those of `Haskoin.Store.Fleet.XPub.Decide`: Haskell that asks Redis
questions and lists writes, which `lua/atomic.lua` carries out only if
every answer is still the same. Do not write a rule of the fleet in Lua: a script that
fails after its first write leaves Redis half changed. A decision imports
`Haskoin.Store.Fleet.Atomic.Keys`, where a key has its kind in its type
and a write of another kind does not compile, and never the writes of
`Haskoin.Store.Fleet.Atomic`; a new key is named, with its kind, in the
record of keys of its module. A key under `pool:` or `fx:` is named with its
area (`inArea`, `poolArea`, `cacheArea`), apart from its guard: `wipe` deletes
the index that `atomic.lua` keeps of an area, never a walk of the keyspace
(`docs/concurrency.md`, "The index of an area"). A new kind of write is put
in `indexing` of `Haskoin.Store.Fleet.Atomic.Redis`. A key of the pool or of the cache is named
with the key of the marks (`guarded`, as `poolKeys` does): every write
to it then asks whether a move left transactions to take out, and stops
the decision if so. A decision still asks for itself (`leavingHeld`),
to answer something better than a failure. Only the taking out and the
emptying of the pool are `unguarded`: do not add a third.

A decision is carried out only if nothing that it read has changed, which
makes it right and does not make it happen: one that reads much loses
every race to those that read little. The move of the tip has the floor
for that (`docs/concurrency.md`, "The floor"). A new decision that writes
to the pool or to the cache gives way to it (`floorHeld`), and to what a
move marked as leaving and has not taken out yet (`leavingHeld`,
"After the move"); a new read of the pool or of the cache has to name
the marked transactions in its way, in `read.lua` or `xpub.lua`, and the
test of that in `DecideSpec` (`reading`) has to read it. A change to
any of this is not done until `scripts/check-pool.sh` passes: it goes
through every pool, block and order of taking out of its small worlds,
in half a minute, without building the store. A new writer is added to
those that it tries (`others` in `Haskoin.Store.Fleet.LeavingModel`), a
new read to what it reads (`aims`), and each with a fault put in that
the checker finds. A decision that
reads much needs a turn of its own. Test a decision at the size and under
the traffic of a full block: `crowded` in `Haskoin.Store.Fleet.DecideSpec`
and `unceasing` in `Haskoin.Store.MempoolSpec` are the examples. A test
that lets the node go quiet before it looks does not see a store that
cannot keep up. Test it too at the time that it takes on a slow machine,
with leases of ten seconds as stores have them: `longMove` carries a move
out twelve seconds after it was decided. A test whose move takes under a
second sees no limit of ten. `Haskoin.Store.Fleet.DecideSpec`
and `Haskoin.Store.Fleet.XPubDecideSpec` hold the decisions to the
scripts that they replaced (`pool.lua` and `xpub.lua` in
`test/Haskoin/Store/Fleet`); a change to a decision makes one fail, and
has to say there what differs and why.

The mode `page` of `xpub.lua` works out `window` of
`Haskoin.Store.Fleet.XPub` again in Lua; a change to either must change
the other (`XPubPageSpec` compares them). Random entries are nearly all
misses unless the gap is 2 or more and the used addresses are dense, as
the generator of that spec makes them: watch its `cover` figures.

A test of what a member does as its store starts behind its node: a
regtest store catches up 60 blocks in less than a lease, so the warnings
of `TooFar` and `LeaseOver` that a slow catch-up gives do not show there.
Read the member's `turns` before the store's height at each look, as
`farBehind` of `Haskoin.Store.MempoolSpec` does: a turn taken behind is
then caught.

## The path into the shared mempool

`docs/mempool-ingestion.md` says what the path from a node's mempool to
the pool must guarantee (T1 to T9), what it assumes (A1 to A10), and how
each claim is established. The path is one pure machine,
`Haskoin.Store.Ingest`. A change to it is not done until:

- `scripts/check-ingest.sh` passes: the model checker goes through every
  order of events of its small worlds, in a little under five minutes, without building
  the store. A new rule of the machine gets a check in
  `Haskoin.Store.Ingest.Model`, and a planted bug that the check finds.
- The properties of the pure cores pass: `haskell-dev test Ledger Cells
  Order` (`Haskoin.Store.Ingest.LedgerSpec` for T1 and T2,
  `Haskoin.Store.Fleet.Atomic.CellsSpec`, `Haskoin.Store.Fleet.Pool.OrderSpec`).
  A new rule of the ledger gets a property there, seen to fail once with
  the rule broken.
- The document says what is now proved, checked, sampled or only tested.
  Never write "proved" for what is tested.

Do not fix a failure of this path seen on a server by trying a build
there. Reproduce it in the model or in `Haskoin.Store.MempoolSpec` first.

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
- `swagger.yaml`: the API reference. Update it whenever an endpoint, a
  parameter, a response field or an error changes.
- The configuration tables in `README.md`: keep them in step with the options
  and environment variables in `app/Main.hs`.
- Haddock in `src` and `app`.

The data types, their encodings and the API client are in the separate
haskoin-store-data package and repository. A change to them is made there,
released, and then picked up here.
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
follow, for their author too. `docs/tip-first.md` is the model:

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
too, with `stack haddock`, both with the OS libraries and with
`stack --nix`.

List the lines of 120 columns or more with
`git ls-files '*.hs' '*.yaml' '*.cabal' '*.md' | xargs grep -n '.\{120,\}'`,
and fix every one that is code and is not one of the exceptions above.
