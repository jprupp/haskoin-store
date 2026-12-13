# Building with Nix

The store is developed and released with Stack. Nix builds it too, from
the flake of the repository (`flake.nix`, with the files of `nix/`), for
what a build of Stack cannot give: the image of the pod, built from
packages that name every input by its hash; one static file that runs on
any Linux; and the whole test suite of a commit, built from GitHub and run
on a machine with no checkout. This page is for those who change the flake
or build with it. A user installs the store with the pod, or builds it
with Stack on the host ([installing.md](installing.md)); on NixOS, the pod is a
module of the flake ([nixos.md](nixos.md)). Nix alone, without the pod,
is not a way to install it.

## In short

1. `flake.nix` builds four packages: the store (`haskoin-store`), Bitcoin
   Core (`bitcoind`), Bitcoin Cash Node (`bitcoin-cash-node`) and Valkey
   (`valkey`). The nodes are built from source with only what the store
   needs; the store with the flags of the release build on the flake's
   own packages. Every output exists for x86-64 and, untested, for ARM
   ("Processors").
2. `pod-btc` to `pod-bchreg` are the images of the pods, one a network,
   which `containers/pod/install` builds in a container of Nix: the store,
   Valkey, the network's node, and their files, which `nix/settings.nix`
   writes from the table of the pods' networks with nixpkgs' formatters
   ("The settings, as data"; [containers.md](containers.md), "The pod's
   image").
3. `nix build .#checks.x86_64-linux.tests` runs the whole suite inside
   Nix's sandbox, and `nix run .#test` on the machine, the nodes and
   Valkey as plain processes in both ("Running the tests");
   `nix develop -c cabal test` and `haskell-dev test --nix` are the loop
   of work with Nix instead of Stack ("haskell-dev with Nix").
4. `haskoin-store-static` is the store as one file, linked statically
   with musl ("The static build").
5. `scripts/check-nix-pins` checks that the flake and `stack.yaml` pin
   the same dependencies and nodes ("Pins in two places").
6. The packages of a release are in the project's binary cache, from
   which Nix downloads them rather than compile them ("The binary
   cache").
7. `nixosModules.default` runs the store, its node and Valkey as
   services of NixOS, `nixosModules.pod` the pod, and `nix/services`
   installs those services on another Linux with Nix; `default.nix` gives
   the flake's outputs to a Nix without flakes ([nixos.md](nixos.md)).

A developer needs Nix with flakes on: [nixos.org/download](https://nixos.org/download/)
installs it. Where there is none, `nix/run` runs Nix in a Podman
container ("Running Nix: the machine's, or a container").

Someone who already uses Nix may run an output of the flake with it, such
as `nix run github:jprupp/haskoin-store/v3.0.0#haskoin-store -- --help`,
and run the store so beside a node and a Redis of their own. That is not
a supported way to install: the pod and the builds of the README are.

## Words used here

- **Nix store**: the folder `/nix/store`, where every package lives in a
  folder of its own, named after a hash of everything that went into it.
- **Flake**: `flake.nix`, which names the inputs (nixpkgs, the owner's
  libraries) and the outputs (the packages, the apps); `flake.lock` pins
  each input to a commit and a hash.
- **Overlay**: a set of replacements in nixpkgs' Haskell packages: a
  version, a source or a flag of our own.
- **The public cache**: `cache.nixos.org`, which has every package of
  nixpkgs already built. A package that nothing of ours changes is
  downloaded from it, not built.

## The outputs of the flake

| Output | What it is |
| --- | --- |
| `packages.haskoin-store` (`default`) | The store's programs, `-O2` with the specialisation flags of `stack.yaml` on the flake's own packages (below, "-O1 or -O2") |
| `packages.haskoin-store-O1` | The same at nixpkgs' `-O1`: built only when asked, in a fraction of the time, to try a change |
| `packages.haskoin-store-static` | The store as one file, linked statically with musl, the C library inside ("The static build"); built only when asked |
| `packages.bitcoind` | Bitcoin Core 32.1, built from source ("The nodes") |
| `packages.bitcoin-cash-node` | Bitcoin Cash Node 29.2.0, built from source |
| `packages.valkey` | nixpkgs' Valkey, built with systemd's notification |
| `packages.pod-NETWORK` | The image of the pod of a network (`pod-btc` to `pod-bchreg`): the store, Valkey, the network's node and their files, a stream for `podman load` ([containers.md](containers.md), "The pod's image") |
| `packages.haskoin-services` | The store, the nodes, Valkey, and the units and settings of every network, which `nix/services` installs into a Nix profile ([nixos.md](nixos.md), "Other Linux with Nix") |
| `nixosModules.haskoin-store` (`default`) | The store, its node and Valkey as services of NixOS, from the units of `nix/native.nix` ([nixos.md](nixos.md)) |
| `nixosModules.haskoin-store-pod` (`pod`) | The pod as a NixOS module: the images above, built by `nixos-rebuild`, and the installer's units ([nixos.md](nixos.md), "The pod, as an option") |
| `apps.haskoin-store` (`default`) | `nix run .#haskoin-store -- --help` |
| `apps.test` | `nix run .#test`, which runs the whole suite on the machine ("Running the tests") |
| `checks.tests` | The whole suite, run inside Nix's sandbox ("Running the tests") |
| `devShells.default` | GHC with the dependencies of the store and its tests, `cabal-install`, `hpack`, and the three programs of the tests ("haskell-dev with Nix") |

Both nodes name their programs `bitcoind` and `bitcoin-cli`, and the
flake keeps those names. Its package of Bitcoin Cash Node renamed them
`bchn-bitcoind` and `bchn-bitcoin-cli` while both nodes could be
installed in one Nix profile; nothing installs both on one PATH now, and
the image of a pod holds one node, under the names that its README and
the units use.

### Processors

Every output exists for `x86_64-linux` and for `aarch64-linux` (ARM, 64 bits), from the same expressions.
x86-64 is the one built, tested and served: the release tests, the gate and the project's binary cache are
all x86-64. **ARM is allowed and untested**: nothing of the store was built or run on it, and the binary
cache holds x86-64 only, so an ARM machine compiles everything that `cache.nixos.org` lacks (the store, its
Haskell libraries and the nodes), most of an hour or more.

- **Hashing is slower there.** haskoin-core's SHA-256 has fast paths for x86-64 (SHA extensions, AVX2),
  chosen after asking the processor, and none for ARM, which takes the code of plain C.
- **Nothing of ours ties the store to x86-64.** The C of the store (`cbits/`) reads numbers byte by byte or
  with `memcpy`, guards its one use of the byte order, calls `malloc_trim` only with glibc, and uses only
  builtins that GCC and Clang have on both.
- The outputs of the nodes and Valkey evaluate for `aarch64-linux` here; the store's cannot be evaluated
  without an ARM builder (`callCabal2nix` builds each `.cabal` into Nix, and that build is one for ARM). So
  `nix flake check` covers the machine's own system only, and `--all-systems` needs an ARM builder.
- The packages of `packaging/` (APT and DNF) are x86-64 only ([packaging.md](packaging.md)).

## The settings, as data

`nix/settings.nix` writes the configuration files of the programs of a
pod, from the table of the pods, `containers/pod/networks`, which the
installer reads too: one table, so that the port on which a node listens
for peers is the port that its pod publishes. Of the table it takes the
network, its chain, the node's flag and its peer port; the ports of the
machine are the installer's.

From it, nixpkgs' formatters write the files of each network's image
(`nix/pod.nix`), in `/etc/haskoin/`:

| File | Formatter | What is in it |
| --- | --- | --- |
| `bitcoin.conf` | `formats.iniWithGlobalSection`, booleans as `1` and `0` | The option that chooses the network in the default section (`regtest=1`, `testnet4=1`), every other option in the network's section (`[main]`, `[testnet4]` on Bitcoin Core and `[test4]` on Bitcoin Cash Node, `[regtest]`): the peer port, the ZeroMQ topics on `127.0.0.1:28330`, the index of coin statistics, no wallet, and every feature that the store does not need turned off by name |
| `valkey.conf` | `formats.keyValue`, with a space, booleans as `yes` and `no` | `bind 127.0.0.1`, port 6379, `supervised systemd`, no snapshot and no append-only file |

The store reads no configuration file: its one setting, `NET`, is in the
image's environment. Two traps. A node reads `listen=true` as
`listen=0`: it takes a boolean as a number, so the formatter writes `1`
and `0`. And Bitcoin Core refuses `rpcport`, `port`, `bind` and
`rpcbind` outside the network's section on any network but main, so
every option goes in the section, main's too. The RPC is left to the
node's defaults: its network's port, on the pod's loopback.

## Running the tests

The whole test suite of a commit, built by Nix from GitHub and run on the machine, with no checkout and no
Stack:

    nix run github:jprupp/haskoin-store/COMMIT#test
    nix run github:jprupp/haskoin-store/COMMIT#test -- --jobs 6
    nix run github:jprupp/haskoin-store/COMMIT#test -- --match "/Haskoin.Store.Wire/"
    nix run github:jprupp/haskoin-store/COMMIT#test -- --seed 42

From a checkout, `nix run .#test` is the same. The tests start Bitcoin Core, Bitcoin Cash Node and Valkey as
plain processes when three variables name the programs by their full paths: `HASKOIN_TEST_BITCOIND`,
`HASKOIN_TEST_BCHN` and `HASKOIN_TEST_VALKEY`. With none set, they start them in the machine's rootless
Podman, as under `haskell-dev test` with Stack; with only some set, they stop at once, saying which are
missing. The app sets all three to the programs of this flake, so the machine needs only Nix with flakes on
([nixos.org/download](https://nixos.org/download/)); `nix develop` sets them too. One test needs Podman itself
(`Haskoin.Store.Node.LocateSpec`) and is pending without it.

`nix build .#checks.x86_64-linux.tests` runs the same suite inside Nix's sandbox, which has no network and no
Podman, in as many processes as `test-jobs` of `haskell-dev.toml`, with seed 1; the output is what the tests
printed. The passwords of the nodes and of Valkey are in files that only the user can read, never on a
command line.

What it builds (`nix/tests.nix`):

- The test program: the store's package built again with its test suite compiled and not run, from the same
  package set and flags as the shipped store, with no documentation and no profiling libraries. A change of
  a test builds the test program again and never the shipped store. It is kept in `libexec/` in the layout
  of Cabal's build folder, with `bin/spec` linked to it.
- The files that the tests read by a path relative to the root of the repository: `test/data`,
  `containers/`, the README, `src/`, `app/` and `haskell-dev.toml`. A change of these builds nothing but the
  copy. A test that reads another file of the repository fails here with "does not exist" and not under
  `haskell-dev`: add the file to `data` in `nix/tests.nix`.
- `apps.test`: `nix/run-tests.py`, run by Nix's Python. It copies those files into a writable working folder,
  `~/.cache/haskoin-store-test/run-XXXX` (or under `$XDG_CACHE_HOME`), runs the test program there and
  removes the folder at the end. It keeps one file between runs, `times.json`, so that the longest shares
  start first.

It splits the tests as `haskell-dev test` does, from the same `haskell-dev.toml`: a process for each spec
module, and for each group of the modules of `slow-specs`; `test-jobs` processes at once, never more than the
machine has processors, or `--jobs N`. It prints the failures and one summary, and exits 1 if a process
failed. `--match` runs its paths in one process with hspec's usual output; any other argument goes to the
test program of every process. It takes no module names.

How it differs from `haskell-dev test`:

- The tests are compiled with nixpkgs' hspec and QuickCheck, which are older than Stack's snapshot (the
  upper bounds of `package.yaml` are dropped for this build alone), so a seed gives other random cases.
- From a checkout, Nix sees only the files that git tracks: a new test file must be added to git
  (`git add -N` is enough). After any change of the store or of a test, Nix builds the whole package again
  from a clean folder.

### haskell-dev with Nix

`nix develop` opens a shell with GHC and the dependencies of the store and of its tests, from the flake's
own package set (so a machine that trusts the binary cache compiles only the store), `cabal-install`,
`hpack`, and the three `HASKOIN_TEST_*` variables set ("Running the tests"). Cabal there downloads nothing:
its configuration (`CABAL_CONFIG`) has no Hackage, and has `allow-newer`, since the tests use nixpkgs' hspec
and QuickCheck. So

    nix develop -c cabal test
    nix develop -c cabal test --test-options='--match "/Haskoin.Store.Wire/"'

builds and runs the specs on plain processes, compiling only what changed.

`haskell-dev` (jprupp/tools) does the same when given `--nix`, or with `builder = "nix"` in
`haskell-dev.toml`: its build, test and docs commands are those of Cabal, run through
`nix develop --command` in build folders of their own (`dist-haskell-dev-nix`), the tests in several
processes as under Stack. As with `nix run .#test`, Nix sees only what git tracks (`haskell-dev` stops on a
Haskell source that git does not know: `git add -N` it). Nix compiles the whole package in a clean folder
after a change of one line, where Stack compiles one module and links.

## The binary cache

At each release the hooks of `haskell-release` write the cache of the project with
`scripts/publish-nix-cache` and upload it. What it holds, how it is signed and trusted, and what happens when
it fails are in [containers.md](containers.md), "The binary cache". In short: the store, both nodes, the
Haskell libraries that the flake builds itself and the small files of the images, at `-O2`, for x86-64. A
`nix build .#haskoin-store` from the checkout of a release then compiles nothing; from a later commit, only
the store and the libraries that the commit changed. The store at `-O1`, the test program and the static
build are not in it.

To use it with the machine's Nix, put the project's address and key (those of `containers/pod/nix-cache`)
in `/etc/nix/nix.conf` and restart `nix-daemon` (the daemon of a multi-user install takes a new substituter
only from its own settings, or from a trusted user):

```
extra-substituters = https://packages.haskoin.com/nix
extra-trusted-public-keys = packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=
```

A trusted user, or a single-user install, can give both as `--option` on the command line instead. The cache
serves a package only to a build that asks for the same store path: a release's tag, or a commit whose files
of the store's source (`storeSource` of `flake.nix`) and `flake.lock` are those of a release.

### The binary cache for development

`flake.nix` names the cache and its key in its `nixConfig`, so that a developer's `nix build` can take the
libraries from it. Nix takes a cache from a flake only from a user that it trusts, and asks first:

- **With the machine's settings (best):** the two lines above in `/etc/nix/nix.conf`. Every user and every
  flake of the machine then uses the cache.
- **As a trusted user:** `trusted-users = root jprupp` in `/etc/nix/nix.conf`, and
  `accept-flake-config = true` in `~/.config/nix/nix.conf`, or `--accept-flake-config` on each command. A
  trusted user can give the daemon any setting, so this is root's power in effect: keep it for one's own
  machine.

Otherwise Nix prints "ignoring untrusted flake configuration setting" and builds without the cache: the
build is the same, only longer.

## Running Nix: the machine's, or a container

`nix/run` runs one command with the checkout as its working folder:

    nix/run nix build .#haskoin-store       # the store's programs
    nix/run nix build .#bitcoind            # Bitcoin Core 32.1
    nix/run nix build .#bitcoin-cash-node   # Bitcoin Cash Node 29.2.0
    nix/run nix build .#valkey              # Valkey, as nixpkgs has it
    nix/run nix build .#haskoin-store-O1    # the store at -O1

With a `nix` on the PATH that has flakes on, it runs the command with
that Nix. Without one, or with `NIX_RUN_CONTAINER=1`, it runs it in a
rootless Podman container of the image `docker.io/nixos/nix`, whose
store lives in the Podman volume `haskoin-nix`. The trial of this flake
ran there, before Nix was installed on the owner's workstation.

With the machine's Nix, its settings hold, unless `CPUS=N` is given: then Nix's `cores` is N and `max-jobs`
half of it, rounded up, and `JOBS` sets `max-jobs` alone. In the container, by default a build has the whole
machine (`cores = 0`, `max-jobs = 4`) and the container's memory is capped at 24 GB; `MEMORY` changes it, and
`CPUS` also caps its processors.

In the container, a result stays inside the volume. To give it a name that keeps it from Nix's garbage
collector, write it there: `--out-link /nix/var/result-x`. The image of a pod is a stream, which Podman reads
from a pipe, so the archive is never stored:

    nix build --out-link result-image .#pod-btcreg
    ./result-image | podman load

`containers/pod/install` runs Nix the same way, in its own container of a pinned image of Nix with the same
four options and the same volume ([containers.md](containers.md), "The builder"), or, with `--host-nix`, with
the machine's Nix ([nixos.md](nixos.md), "The installer with the machine's Nix").

### What rootless Podman needs

`nix/run` gives the container the image `docker.io/nixos/nix`, the volume
at `/nix` (Podman copies the image's own `/nix` into it the first time,
in 20 s), the checkout and its git folder at their own paths (Nix reads
which files git tracks, and adds a new `flake.lock` to the index), and
four options, without which Nix's build sandbox cannot start:
`--security-opt seccomp=unconfined`, `--security-opt label=disable`,
`--security-opt systempaths=unconfined` and `--cap-add SYS_ADMIN`. Each
alone, or any three, is not enough; `--privileged` works too but grants
more. In a rootless container they give nothing beyond the user's own
rights. The image itself turns the sandbox off; `nix/run` turns it on,
since the sandbox is what makes a build depend on nothing undeclared.

## The flake

nixpkgs is the branch `nixos-26.11`, with GHC 9.12.4, the compiler of
`stack.yaml`'s snapshot. The overlay replaces:

| Package | Why |
| --- | --- |
| haskoin-core, warpy, warpy-server, secp256k1-haskell | at the commits of `stack.yaml` (flake inputs) |
| statsd-rupp, rocksdb-haskell-jprupp, rocksdb-query | the extra-deps of `stack.yaml`; nixpkgs has older or none |
| nqe, podman-test, time-manager | the same |
| warp 3.4.17, fast-logger 3.2.9, network 3.2.12.0 | the store's lower bounds, and the snapshot's versions; nixpkgs has 3.4.15, 3.2.7 and 3.2.9.0 |
| http2 5.4.9, http-semantics 0.4.2, network-run 0.6.0 (revision 2) | the snapshot's versions of the first two: nixpkgs' http2 5.4.4 refuses time-manager 0.4; and the network-run that the tests of http2 need with it (nixpkgs' 0.5.0 refuses it; Stack, which runs no test of a library, does not build it) |
| warp, tls | without their tests (below) |

Details that took a failed build each:

- Hackage packages come by the hash of their archive (`callHackageDirect`): nixpkgs' copy of the Hackage
  index is older than fast-logger 3.2.9.
- A Hackage revision (a new `.cabal` that widens bounds) must be named with the hash of its `.cabal`, the
  same that `stack.yaml.lock` records.
- cabal2nix takes the C library `libsecp256k1` for the old Haskell package `secp256k1`, which nixpkgs marks
  broken: secp256k1-haskell is given nixpkgs' C library by hand.
- warp (its tests call `curl`, which its build lacks) and tls (randomised tests of session resumption) are
  built without their tests. Every other library that the overlay builds runs its tests.
- The store's source is the files the build reads, so a change of `docs/` or `scripts/` builds nothing;
  `README.md` and `CHANGELOG.md` are in it, since Cabal installs them.
- The store is built once, with `justStaticExecutables` (the programs, no library, no reference to GHC).
  Building the plain package as well would compile the whole store twice.

Only what the store's bounds refused was moved from the snapshot's versions.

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
| Left out | GUI, tests, bench, fuzzing, bitcoin-tx, bitcoin-util, bitcoin-wallet, bitcoin-chainstate, the `bitcoin` wrapper, multiprocess, external signer, tracepoints, embedded ASMap | GUI, tests, bench, bitcoin-tx, seeder, consensus library, UPnP and NAT-PMP, QR codes, D-Bus, manual pages |

No test, unit or script of the store calls a left-out program. The reasons for each flag are comments in
haskoin-core's `nix/bitcoind.nix` and `nix/bitcoin-cash-node.nix`, which the flake imports from the pinned
haskoin-core: one copy of the nodes for the pod, the packages, the NixOS module and the tests.

Bitcoin Core is nixpkgs' package with other flags, which nixpkgs checks against the builders' signatures of
`SHA256SUMS`. `nix/bitcoind.nix` can take another version and its SHA-256, for a release that nixpkgs does
not have yet. Bitcoin Cash Node is built from the commit of its tag; the tag and the commit are not signed,
and the signed `SHA256SUMS` name a source archive that is published nowhere, so Nix pins the hash of the
source tree.

## -O1 or -O2

`haskoin-store`, which the image holds, is built with -O2 on the packages that the flake builds itself: it
buys about 10% on the list of an address's transactions and little elsewhere (`scripts/bench-store`).
-O2 on the libraries of the public cache is not worth the hours of rebuilding them. `haskoin-store-O1`
stays, built only when asked for: a change tried out builds in about a minute instead of eight.

## The static build

**In short.** `haskoin-store-static` is the store as one file, `haskoin-store`, with every library inside it,
the C library too. It runs on any Linux for x86-64, from an old server to an empty container, with nothing
else installed. Nix is the only supported way to make it.

Words used here:

- **Static linking**: the libraries are copied into the program when it is built. A program linked
  dynamically, as the usual build is, loads them from the system each time it starts.
- **glibc** and **musl**: two C libraries for Linux. glibc is the one of nearly every distribution, and is
  not made to be linked statically; musl is.
- **The bundle**: Mozilla's list of the certificate authorities that browsers trust, as nixpkgs packages it
  (`cacert`).

### How to build it

    nix build .#haskoin-store-static        # result/bin/haskoin-store
    nix/build-static ~/bin/haskoin-store    # the same, copied to a path of yours

`nix/build-static` uses the system's Nix when there is one, and otherwise Nix in a container through
`nix/run`. Both build what git tracks. `file` says of the result "statically linked", and `ldd` "not a
dynamic executable". `result/bin` holds the static `haskoin-node-files` too; `nix/build-static` copies the
store alone.

### What it needs of the system

- **A Linux kernel for x86-64.** Nothing in it uses an instruction newer than the baseline of x86-64 without
  asking the processor first.
- **Certificates, or none.** The store's only requests to the outside are the prices of Blockchain.info. It
  trusts the system's certificates whenever it finds any, where every program of the TLS library looks:
  `SSL_CERT_FILE`, `SSL_CERT_DIR`, `SYSTEM_CERTIFICATE_PATH`, then
  `/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem`, `/etc/ssl/certs/` and `/etc/ssl/cert.pem`. Only where
  it finds none does it trust the bundle built into it, and then it logs one line, of level Info. A store run
  with `--no-blockchain-info` makes no request. `Haskoin.Store.Web.Certificates` says why the system wins.
- **Nothing for memory.** The usual build gives the system back free `malloc` memory after a bootstrap with
  glibc's `malloc_trim`; musl has none, so that step does nothing here (`giveBackFreeMemory` of
  `Haskoin.Store.Settled.Build.Machine`). The `malloc` of this build is mimalloc, which gives back free
  pages on its own about a second later.
- **Name resolution as musl does it.** musl reads `/etc/hosts` and `/etc/resolv.conf`, and none of glibc's
  NSS modules: a host name of `--redis-url` or `--node-rpc` that only such a module knows does not resolve.

Everything else it needs is what every build needs: its node, with the node's files, and Redis or Valkey.

### How it is made

`nix/static.nix` takes nixpkgs' `pkgsStatic`: every C library built for musl as a static archive, and a GHC
that makes programs for musl. To nixpkgs that is a cross build, so Template Haskell, which the store uses to
embed its Lua scripts, runs in GHC's external interpreter, a static musl program (nixpkgs' `iserv-proxy`).

It applies the flake's overlay and `optimise`, so the flags are those of `haskoin-store`. Then:

- the Haskell binding of libsecp256k1 gets the static libsecp256k1;
- rocksdb-haskell-jprupp names, after `rocksdb`, the libraries that RocksDB calls (snappy, lz4, zstd, bz2,
  zlib, liburing, the C++ library): a shared librocksdb names them itself, an archive does not;
- file-embed is patched (`nix/file-embed-root.patch`): the external interpreter stops when Template Haskell
  lists a folder, and `makeRelativeToProject` does. The patch takes the path from the package's root;
- wai-websockets is built without its example program, which embeds a folder;
- the program `haskoin-store` is linked with mimalloc in place of musl's `malloc`, which made the store
  answer up to a third fewer requests a second than the glibc build. Its object `mimalloc.o` is given to GHC
  as an input of that program alone (with `-optl` it comes after musl's `libc.a` and the link fails; given
  to the whole package, the external interpreter loads it beside its own `malloc` and stops);
- the store is built with the Cabal flag `fallback-certificates`, and the bundle's file and version as
  macros of the preprocessor (`HASKOIN_STORE_CA_BUNDLE`, `HASKOIN_STORE_CA_BUNDLE_VERSION`), since variables
  of the environment do not reach the external interpreter.

GHC for musl does its arithmetic of big numbers itself (`native-bignum`), so GMP is not in the file.

**Processors.** nixpkgs builds for the baseline of x86-64 unless told otherwise, and nothing here tells it:
RocksDB is built with `PORTABLE=1` (its CRC32C takes plain C), libsecp256k1 with nixpkgs' flags, mimalloc with
`MI_NO_OPT_ARCH`. Every instruction past the baseline in the Haskell libraries (SHA extensions, AES-NI, BMI2,
AVX2, RDRAND) is reached only after the program asks the processor (cpuid).

### Limits

- Proven on x86-64 only. The output exists for aarch64 too ("Processors"), from nixpkgs' `pkgsStatic` for
  ARM; it was never built.
- The bundle is as old as the nixpkgs of `flake.lock`: a new one comes with a new build.
- GHC for musl and the libraries for musl are built on the machine, once, about an hour; neither is in the
  public cache.
- The store's test suite is not built for musl, as nixpkgs builds no tests of a cross build.
- The patch of file-embed and wai-websockets without its example would go if nixpkgs mended its external
  interpreter.

## Pins in two places

The commits of haskoin-core, warpy, warpy-server and secp256k1-haskell
are in `stack.yaml` and in `flake.nix` (and `flake.lock`); the versions
and revisions of the
extra-deps in `stack.yaml` and `flake.nix`; the versions of the
programs of the tests in the flake and in `release` of
`test/Haskoin/Store/Services.hs`.
`scripts/check-nix-pins` compares them, and exits 1 with a line for each
difference:

1. the four commits, in `stack.yaml`, the URLs of `flake.nix` and
   `flake.lock` (`GIT_INPUTS` of the script);
2. each Hackage version that `flake.nix` builds, against Stack's plan
   (`stack ls dependencies`, with the lock file read only); one that
   Stack does not build at all, such as network-run, is a note;
3. each Hackage extra-dep of `stack.yaml`, against what Nix builds:
   `flake.nix`'s version, or nixpkgs' own when `flake.nix` names none
   (hashtables 1.4.2, which nixpkgs has);
4. each revision of Hackage that `flake.nix` applies, against the hash
   of the `.cabal` in `stack.yaml.lock`;
5. the versions of the flake's `test-programs` (Bitcoin Core, Bitcoin
   Cash Node, Valkey), against `release` of `Haskoin.Store.Services`.

It needs `stack` and `nix`, and takes about 15 s. Run it after any change
of a pin on either side: a new commit of haskoin-core, warpy,
warpy-server or secp256k1-haskell (then `nix flake update haskoin-core`
and the like after the URL in `flake.nix`), a new extra-dep, a new node at
a release (CLAUDE.md, "The nodes at a release"). CI does not run it: the
one job of CI has no Nix.
