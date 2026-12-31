# Building with Nix

The store is released with Stack. Nix builds it too, for what Stack cannot give: packages that name every input by its
hash, the image of the pod, the NixOS module, and a build that runs the whole test suite.
The [Haskoin workspace](https://github.com/jprupp/haskoin) holds
the flake and the `nix/` files mentioned here. The Store lives in its `repos/haskoin-store` submodule.
This page is for those who change the flake or build with it. A user installs the store with
the Podman pod, with the NixOS module ([nixos.md](nixos.md)), or builds it with Stack on the host
([installing.md](installing.md)).

## In short

1. The flake builds the store (`haskoin-store`), Bitcoin Core (`bitcoind`), Bitcoin Cash Node
   (`bitcoin-cash-node`) and Valkey (`valkey`) ("The outputs of the flake"). Every output exists for x86-64 and,
   untested, for ARM ("Processors").
2. `nix build '.?submodules=1#haskoin-store'` builds the store and runs its whole test suite, in one process;
   `haskell-dev test` is the loop of work ("Running the tests").
3. `scripts/check-nix-pins` of jprupp/haskoin compares what the flake and `stack.yaml` build ("Pins in two
   places").
4. The packages of a release are in the project's binary cache, from which Nix downloads them rather than
   compile them ("The binary cache").
5. `nixosModules.default` runs the store, its node and Valkey as services of NixOS ([nixos.md](nixos.md)).

A developer needs Nix with flakes on ([nixos.org/download](https://nixos.org/download/)).

## Naming the flake

The packages are submodules, and Nix takes them only when the name of the flake asks for them, with `?submodules=1`:

| Where | The name |
| --- | --- |
| In a clone of jprupp/haskoin, at its top | `'.?submodules=1#haskoin-store'` |
| A release, without a clone | `'git+https://github.com/jprupp/haskoin?submodules=1&ref=refs/tags/haskoin-store-v3.0.0#haskoin-store'` |
| Its newest state, without a clone | `'git+https://github.com/jprupp/haskoin?submodules=1#haskoin-store'` |

Keep the quotes: the shell would read `?` and `&`. A name that starts with `github:` does not work, since GitHub
leaves the submodules out of its archives; a build without them stops and says how to name the flake. Each release of
the store has a tag there, `haskoin-store-` and the release's own.

Someone who already uses Nix may run an output of the flake with `nix run`, a name of the table and
`-- --help`, beside a node and a Redis of their own.
For a full install on a machine with Nix but not NixOS, see
[installing.md](installing.md#nix).

## Words used here

- **Nix store**: the folder `/nix/store`, where every package lives in a folder named after a hash of
  everything that went into it.
- **Flake**: `flake.nix`, which names its input (nixpkgs) and the outputs (the packages, the module);
  `flake.lock` pins the input to a commit and a hash.
- **Overlay**: a set of replacements in nixpkgs' Haskell packages: a version, a source or a flag of our own.
- **The public cache**: `cache.nixos.org`, which serves prebuilt packages from nixpkgs.

## The outputs of the flake

| Output | What it is |
| --- | --- |
| `packages.haskoin-store` | The store's programs, `-O2` with the specialisation flags of `stack.yaml` on the flake's own packages ("-O1 or -O2") |
| `packages.haskoin-store-O1` | The same at nixpkgs' `-O1`: built only when asked, in a fraction of the time, to try a change |
| `packages.bitcoind` | Bitcoin Core, built from source ("The nodes") |
| `packages.bitcoin-cash-node` | Bitcoin Cash Node, built from source |
| `packages.valkey` | nixpkgs' Valkey |
| `packages.openssl`, `curl` | The tools that the tests need beside the three programs above, for the tests that run in Podman |
| `lib.x86_64-linux.imageOf COMMIT` | The image of the pod with that commit of this repository in its label. A flake does not know the commits of its submodules, so `scripts/publish-images` gives it; `packages.image` says `unknown` |
| `checks.haskoin-store` | The store built with its test suite run in the check phase ("Running the tests") |
| `devShells.haskoin-store` | GHC with the dependencies of the store and its tests, `cabal-install`, `hpack`, and the three programs of the tests |
| `formatter` | `nixfmt` |
| `overlays.default` | The store as `pkgs.haskoin-store` of the user's nixpkgs |
| `nixosModules.default` (`haskoin-store`) | The store, its node and Valkey as services of NixOS ([nixos.md](nixos.md)) |

Both nodes name their programs `bitcoind` and `bitcoin-cli`, and the flake keeps those names.

### Processors

Every output exists for `x86_64-linux` and for `aarch64-linux` (ARM, 64 bits), from the same expressions.
x86-64 is the one built, tested and served: the release tests and the project's binary cache are x86-64. **ARM
is allowed and untested**: the binary cache holds x86-64 only, so an ARM machine compiles everything that
`cache.nixos.org` lacks (the store, its Haskell libraries and the nodes).

- haskoin-core's SHA-256 has fast paths for x86-64 (SHA extensions, AVX2), chosen after asking the processor,
  and none for ARM, which takes plain C.
- The C of the store (`cbits/`) does not depend on x86-64: it reads numbers byte by byte or with `memcpy`,
  guards its one use of the byte order, and calls `malloc_trim` only with glibc.
- The store's outputs cannot be evaluated for ARM without an ARM builder (`callCabal2nix` builds each `.cabal`
  into Nix, and that build is one for ARM). So a check of the flake covers the machine's own system only, and
  `--all-systems` needs an ARM builder.

## The settings, as data

`nix/store/settings.nix` writes the configuration files of the node and of Valkey of a network, from the table
[packaging/networks](../packaging/networks) of this repository: one table, so that the port on which a node listens
for peers is the same everywhere. Of the table it takes the network, its chain, the node's flag and its peer port. The
NixOS module uses it for the units of each network ([nixos.md](nixos.md)).

| File | Formatter | What is in it |
| --- | --- | --- |
| `bitcoin.conf` | `formats.iniWithGlobalSection`, booleans as `1` and `0` | The option that chooses the network in the default section (`regtest=1`, `testnet4=1`), every other option in the network's section (`[main]`, `[testnet4]` on Bitcoin Core and `[test4]` on Bitcoin Cash Node, `[regtest]`): the peer port, the ZeroMQ topics, the index of coin statistics, no wallet, and every feature that the store does not need turned off by name |
| `valkey.conf` | `formats.keyValue`, booleans `yes`/`no` | Socket, port, no snapshot, `maxmemory`, `volatile-lru` |

Two traps. A node reads `listen=true` as `listen=0`: it takes a boolean as a number, so the formatter writes `1`
and `0`. And Bitcoin Core refuses `rpcport`, `port`, `bind` and `rpcbind` outside the network's section on any
network but main, so every option goes in the section, main's too.

## Running the tests

`nix build '.?submodules=1#haskoin-store'` builds the store and runs its whole test suite in the check phase, as
nixpkgs does for any package, inside Nix's sandbox, with a new seed each time. It runs the suite once, in one process,
by hspec's own means: `testFlags` of `nix/packages.nix` gives `--jobs=12` and the options of the runtime
(`+RTS -maxN12 -M8g`), and the examples run side by side. The groups that share a node or a Redis run one example at a
time, and the tests that measure the whole process run in a child process of their own. `haskell-dev test` does not do
this: it splits the suite into processes, one example at a time in each. The sandbox has no network and no Podman, so
[testbed](https://github.com/jprupp/testbed) starts the programs of the flake as plain processes. Three variables name
Bitcoin Core, Bitcoin Cash Node and Valkey by their full paths: `HASKOIN_TEST_BITCOIND`, `HASKOIN_TEST_BCHN` and
`HASKOIN_TEST_VALKEY`; openssl and curl are on the `PATH`. The flake sets all of this, and its development shell sets
the variables too. Where a variable is not set, as under Stack, testbed gets that program from the flake with the
machine's rootless Podman; without Podman, the tests that need it are pending. The check sets `TESTBED_NO_SKIP=1`, so
that such a test fails there. The passwords of the nodes and of Valkey are in files that only the user can
read, never on a command line.

It is a slow build, for the release gate. Between releases, `haskell-dev test` in the development shell is the
check ([development.md](development.md)).

Compared with tests run through Stack:

- The tests are compiled with nixpkgs' hspec and QuickCheck, which are older than Stack's snapshot (the upper
  bounds of `package.yaml` are dropped for this build alone), so a seed gives other cases.
- The tests read their data by paths relative to the root of the repository, and the check runs in the source
  folder, with the build folder beside it. A test that reads another file of the repository fails here with "does
  not exist" and not under `haskell-dev`.

### haskell-dev with Nix

The default `haskell-dev test` runs the test processes with the environment of the Store's
development shell. Its `HASKOIN_TEST_*` variables point testbed to the flake's nodes and Valkey.
With `--stack` outside that shell, testbed falls back to Podman for missing programs.

## The binary cache

The project's binary cache holds, for x86-64: the store, both nodes, the Haskell libraries that the flake builds
itself at `-O2`, the libraries of the development shell, and the files that Nix builds to read the flake (the
`cabal2nix` outputs). What `cache.nixos.org` serves is not copied, and the store at `-O1` is not in it. Every
file is signed; Nix checks it against the public key, so the server need not be trusted. The address and the key
are in `nix/binary-cache`, their one home; [native/nix-cache](../native/nix-cache) is a copy.

It is published:

- **at each release**, for the release commit, before the tag: the hook `release.d/before-tag/50-nix-cache`
  refuses to tag a commit that the cache does not serve (if the cache cannot be reached, it warns and tags);
- **on master**, after each pre-release image (`scripts/publish-images --pre-release`), for its commit. Between
  two images a build of master compiles the store only: the libraries and the nodes are served;
- **the nodes alone** (`--nodes`), for a branch that changes them: the tests fetch the nodes from the cache.

See the [workspace guide](https://github.com/jprupp/haskoin/blob/master/DEVELOPMENT.md#nix-builds-and-pins)
for publishing and checking the cache. The commit identifies the workspace and all its submodules.
On NixOS the [Store module](nixos.md#the-binary-cache) can enable the cache.

### The binary cache for development

Use the [workspace cache settings](https://github.com/jprupp/haskoin/blob/master/DEVELOPMENT.md#binary-cache).
Set `fallback = true` in `/etc/nix/nix.conf` to allow local builds if the cache cannot deliver a file.

## The flake

`nix/packages.nix` lists the files that affect the build. They include the README, changelog and
`docs/concurrency.md`. The tests also read `docs/monitoring.md`.
`justStaticExecutables` keeps the programs without the library or a reference to GHC.

## The nodes

Each node is built from source with only what the store and its tests need compiled in. The store needs of a
node:

- its RPC server, which it calls with the cookie, and `bitcoin-cli`, which the pod's health checks call;
- ZeroMQ: `hashblock` and `sequence` on Bitcoin Core, `hashblock`, `hashtx` and `hashds` on Bitcoin Cash
  Node;
- the block and undo files, the coin statistics index, and on Bitcoin Cash Node its proofs of double spends;
- peers, as any full node;
- the wallet, for the tests only (they create wallets and send coins). The pod turns it off at run time.

| | Bitcoin Core 32.1 | Bitcoin Cash Node 29.2.0 |
| --- | --- | --- |
| Compiled in | bitcoind, bitcoin-cli, wallet (SQLite), ZeroMQ, NAT-PMP and PCP (off at run time) | bitcoind and bitcoin-cli, wallet (Berkeley DB 5.3), ZeroMQ |
| Left out | GUI, tests, bench, fuzzing, every other program than the two, multiprocess, external signer, tracepoints | GUI, tests, bench, bitcoin-tx, seeder, consensus library, UPnP and NAT-PMP, QR codes, D-Bus, manual pages |

The reasons for each flag are comments in `nix/nodes/bitcoind.nix` and `nix/nodes/bitcoin-cash-node.nix`: one copy
of the nodes for the packages, the NixOS module and the tests.

Bitcoin Core is nixpkgs' package with other flags, checked against the builders' signatures of `SHA256SUMS`;
`nix/nodes/bitcoind.nix` can take another version and its SHA-256, for a release that nixpkgs does not have yet.
Bitcoin Cash Node is built from the commit of its tag; the signed `SHA256SUMS` name a source archive that is
published nowhere, so Nix pins the hash of the source tree.

## -O1 or -O2

`haskoin-store` is built with -O2 on the packages that the flake builds itself. -O2 on
the libraries of the public cache is not worth rebuilding them. `haskoin-store-O1` is built only when asked
for, to try a change quickly.

## Pins in two places

Run `scripts/check-nix-pins` in the workspace after changing any Stack or Nix pin.
The [workspace guide](https://github.com/jprupp/haskoin/blob/master/DEVELOPMENT.md#nix-builds-and-pins)
covers the Hackage version and revision comparisons and testbed's nixpkgs pin.
For the Store, the check also verifies test program versions and node archive hashes in
`native/versions`. See [the release notes for maintainers](claude/release-and-style.md) for
the other places that name the nodes.
