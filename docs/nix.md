# Building with Nix

The store is released with Stack. Nix builds it too, for what Stack cannot give: packages that name every input by its
hash, the image of the pod, the NixOS module, and a build that runs the whole test suite. The flake is in
[jprupp/haskoin](https://github.com/jprupp/haskoin), which has every package of the project as a submodule, this one
in `repos/haskoin-store`: one flake, and one `stack.yaml`, build them all with each other's code. The files named here
with `nix/` are there. This page is for those who change the flake or build with it. A user installs the store with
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
- **The public cache**: `cache.nixos.org`, which has every package of nixpkgs already built.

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

How it differs from `haskell-dev test` under Stack:

- The tests are compiled with nixpkgs' hspec and QuickCheck, which are older than Stack's snapshot (the upper
  bounds of `package.yaml` are dropped for this build alone), so a seed gives other cases.
- The tests read their data by paths relative to the root of the repository, and the check runs in the source
  folder, with the build folder beside it. A test that reads another file of the repository fails here with "does
  not exist" and not under `haskell-dev`.
- Nix sees only the files that git tracks: a new file must be added to git, in the repository that has it
  (`git add -N` is enough). After any change, Nix builds the whole package again from a clean folder.

### haskell-dev with Nix

`nix develop '.?submodules=1#haskoin-store'` opens a shell with GHC and the dependencies of the store and of its
tests, from the flake's own package set (so a machine that trusts the binary cache compiles only the store),
`cabal-install`, `hpack`, and the three `HASKOIN_TEST_*` variables set. Cabal there downloads nothing: its
configuration (`CABAL_CONFIG`) has no Hackage, and has `allow-newer`, since the tests use nixpkgs' hspec and
QuickCheck. The tests are not run with Cabal by hand: `haskell-dev` (jprupp/tools), with `builder = "nix"` in
`haskell-dev.toml` as this repository sets it, finds the flake above the checkout, builds through Cabal in that
shell, compiling only what changed, and runs the tests in several processes. It does not hand the `HASKOIN_TEST_*`
variables to the tests, so testbed gets their nodes and Valkey with Podman. `--stack` runs one of them with Stack
instead. As above, Nix sees only what git tracks (`haskell-dev` stops on a Haskell source that git does not know:
`git add -N` it).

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

The script is in jprupp/haskoin, and its commits are of that repository: what the cache holds is a commit of the store
with those of the libraries beside it. `scripts/publish-nix-cache --key FILE --out DIR --commit COMMIT` writes the
folder of a commit, signed; it uploads nothing, and the maintainer uploads the folder.
`scripts/publish-nix-cache --check --commit COMMIT` answers whether a machine with an empty Nix store would get the
commit's outputs from the published cache without compiling, and names what it would build otherwise; it needs no key.
Nothing is deleted from the cache, so every release stays installable without compiling. `--help` has the details.

To use it with the machine's Nix, put them in `/etc/nix/nix.conf` and restart `nix-daemon` (the daemon of a
multi-user install takes a new substituter only from its own settings, or from a trusted user):

```
extra-substituters = https://packages.haskoin.com/nix
extra-trusted-public-keys = packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=
fallback = true
```

`fallback = true` makes Nix compile what the cache cannot deliver: if the server cannot be reached, Nix builds the
packages as it would without the cache, and an outage only means a longer build. A trusted user, or a single-user
install, can give these as `--option` on the command line instead. On NixOS,
the module adds them with one option ([nixos.md](nixos.md), "The binary cache"). The cache serves a package only
to a build that asks for the same store path: a release's tag, or a commit where the files that the build reads (the
store's, the libraries', `nix/` and `flake.lock`) are those of a release.

### The binary cache for development

`flake.nix` names the cache and its key in its `nixConfig`, so that a developer's `nix build` can take the
libraries from it. Nix takes a cache from a flake only from a user that it trusts, and asks first:

- **With the machine's settings (best):** the two lines above in `/etc/nix/nix.conf`. Every user and every
  flake of the machine then uses the cache.
- **As a trusted user:** `trusted-users = root jprupp` in `/etc/nix/nix.conf`, and
  `accept-flake-config = true` in `~/.config/nix/nix.conf`, or `--accept-flake-config` on each command. A
  trusted user can give the daemon any setting, so this is root's power in effect: keep it for one's own
  machine.

Otherwise Nix prints "ignoring untrusted flake configuration setting" and builds without the cache.

## The flake

nixpkgs is the branch `nixos-26.11`, with GHC 9.12.4. `nix/packages.nix` says what sets each package of the project
apart, `nix/hackage.nix` has the packages of others that nixpkgs lacks or has too old, and `nix/haskell.nix` makes
one set of Haskell packages of both. Stack follows the newest nightly of Stackage, with GHC
9.14.2, so the two builds prove both ends of the bounds of `package.yaml`. The set replaces:

| Package | Why |
| --- | --- |
| haskoin-core, haskoin-client, warpy, warpy-server, secp256k1-haskell, statsd-rupp, sediment, nqe, testbed and the project's other libraries | as they are in `repos/`, beside the store |
| time-manager 0.4.2 | the store's lower bound; nixpkgs has 0.3.2 |
| warp 3.4.17, network 3.2.12.0 | the versions that take those two; nixpkgs has 3.4.15 and 3.2.9.0 |
| http2 5.4.9, http-semantics 0.4.2, network-run 0.6.0 (revision 2) | nixpkgs' http2 5.4.4 refuses time-manager 0.4; and the network-run that the tests of http2 need with it (nixpkgs' 0.5.0 refuses it) |
| recv 0.1.4 | the store's lower bound: it takes its buffers in GHC's heap; nixpkgs has 0.1.2 |
| warp, tls | without their tests (below) |

Details:

- Hackage packages come by the hash of their archive (`callHackageDirect`): nixpkgs' copy of the Hackage
  index is older than some of them.
- A Hackage revision (a new `.cabal` that widens bounds) must be named with the hash of its `.cabal`.
- cabal2nix takes the C library `libsecp256k1` for the Haskell package `secp256k1`, an old binding:
  secp256k1-haskell is given nixpkgs' C library by hand.
- warp (its tests call `curl`, which its build lacks) and tls (randomised tests of session resumption) are
  built without their tests, and so is recv. The libraries of the project are built here without theirs too: each has
  a check of its own that runs them.
- The store's source is the files the build reads, so a change of `docs/` or `scripts/` builds nothing;
  `README.md` and `CHANGELOG.md` are in it, since Cabal installs them.
- The store is built once, with `justStaticExecutables` (the programs, no library, no reference to GHC).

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

Stack and Nix build the project's own packages from the same folders, `repos/`, so those cannot differ. The packages
of others may: Stack follows the newest nightly, Nix the newest NixOS. `scripts/check-nix-pins` of jprupp/haskoin
compares them, and exits 1 with a line for each problem:

1. each Hackage version that `nix/hackage.nix` builds, against Stack's plan: a difference is only a note;
2. each Hackage extra-dep of `stack.yaml`, against what Nix builds: a difference is only a note;
3. each revision of Hackage that `nix/hackage.nix` applies, against the hash of the `.cabal` in `stack.yaml.lock`,
   when both build the same version;
4. the versions of the programs of the tests (Bitcoin Core, Bitcoin Cash Node, Valkey) in the flake, against those of
   the commit of the flake that `Haskoin.Store.Integration.Programs` names;
5. the hash of each node's archive in `native/versions`, against the list of its release.

It needs `stack` and `nix`. Run it after any change of a pin on either side: a new nixpkgs or snapshot, a new
extra-dep, a new node at a release ([claude/release-and-style.md](claude/release-and-style.md)).
