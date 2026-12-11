# Build and test: details

Moved from CLAUDE.md. Read it when you build, run or write tests.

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
- The services without a pod (`nix/native.nix`: the units of the NixOS
  module `nix/nixos-native.nix`, `nixosModules.default`, and of the
  package `haskoin-services` that `nix/services` installs elsewhere): prove
  them with `scripts/release-tests nixos-native`.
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

