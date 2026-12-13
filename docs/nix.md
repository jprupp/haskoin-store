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
   `haskell-dev test --nix` and `haskell-dev docs --nix` are the loop of
   work with Nix instead of Stack ("haskell-dev with Nix").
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
- **Derivation**: the recipe of one build in the store; `nix-store
  --realise` builds it.
- **Flake**: `flake.nix`, which names the inputs (nixpkgs, the owner's
  libraries) and the outputs (the packages, the apps); `flake.lock` pins
  each input to a commit and a hash.
- **Overlay**: a set of replacements in nixpkgs' Haskell packages: a
  version, a source or a flag of our own.
- **The public cache**: `cache.nixos.org`, which has every package of
  nixpkgs already built. A package that nothing of ours changes is
  downloaded from it, not built.
- **Closure**: a package with everything that it refers to in the store.
- **The project's cache**: `https://packages.haskoin.com/nix`, a binary
  cache of the packages of each release that cache.nixos.org lacks,
  signed with the project's key.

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
| `packages.release-tests` (`tests`), `apps.test` | The test program, built and not run, and `nix run .#test`, which runs the whole suite on the machine ("Running the tests") |
| `checks.tests` | The whole suite, run inside Nix's sandbox ("Running the tests") |
| `packages.dev-tests` | The test program at `-O0`, the fastest to build, for `haskell-dev test --nix` ("haskell-dev with Nix") |
| `packages.docs` | The Haddock pages of the library and what Haddock printed, for `haskell-dev docs --nix` |

Both nodes name their programs `bitcoind` and `bitcoin-cli`, and the
flake keeps those names. Its package of Bitcoin Cash Node renamed them
`bchn-bitcoind` and `bchn-bitcoin-cli` while both nodes could be
installed in one Nix profile; nothing installs both on one PATH now, and
the image of a pod holds one node, under the names that its README and
the units use.

### Processors

Every output exists for `x86_64-linux` and for `aarch64-linux` (ARM,
64 bits), from the same expressions. x86-64 is the one built, tested and
served: the release tests, the gate and the project's binary cache are
all x86-64. **ARM is allowed and untested**: nothing of the store was
built or run on it, and the binary cache holds x86-64 only, so an ARM
machine compiles everything that `cache.nixos.org` lacks, the store, its
Haskell libraries and the nodes, most of an hour or more.

- **Hashing is slower there.** haskoin-core's SHA-256 has fast paths for
  x86-64 (SHA extensions, AVX2), chosen after asking the processor, and
  none for ARM, which takes the code of plain C.
- **Nothing of ours ties the store to x86-64.** The C of the store
  (`cbits/`) reads numbers byte by byte or with `memcpy`, guards its one
  use of the byte order, calls `malloc_trim` only with glibc, and uses
  only builtins that GCC and Clang have on both (`popcount`, `prefetch`).
- **What was checked here, on x86-64, without an ARM machine**: the
  outputs of `bitcoind`, `bitcoin-cash-node` and `valkey` evaluate for
  `aarch64-linux`. The store's outputs cannot even be evaluated without
  an ARM builder: `callCabal2nix` turns each `.cabal` into Nix by a build
  (import from derivation), and that build is one for ARM.
- **The x86-64 outputs did not change** when ARM was added: the same
  derivations, so the binary cache still serves them.
- `nix flake check` checks the outputs of the machine's own system only,
  and says that it left out the other; `--all-systems` needs an ARM
  builder, for the reason above.
- The packages of `packaging/` (APT and DNF) are x86-64 only
  ([packaging.md](packaging.md)).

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

The files were seen at work in the pods of regtest of both nodes
(`scripts/pod-test`): `getindexinfo` lists the index of coin statistics
alone, `getzmqnotifications` the store's topics on the pod's loopback,
`listwallets` is not there, `getnetworkinfo` offers no `BLOOM`, and the
nodes logged no option refused or ignored.

## Running the tests

The whole test suite of a commit, built by Nix from GitHub and run on the
machine, with no checkout and no Stack:

    nix run github:jprupp/haskoin-store/COMMIT#test
    nix run github:jprupp/haskoin-store/COMMIT#test -- --jobs 6
    nix run github:jprupp/haskoin-store/COMMIT#test -- --match "/Haskoin.Store.Wire/"
    nix run github:jprupp/haskoin-store/COMMIT#test -- --seed 42

From a checkout, `nix run .#test` is the same. The tests start Bitcoin
Core, Bitcoin Cash Node and Valkey as plain processes when three
variables name the programs, by their full paths:
`HASKOIN_TEST_BITCOIND`, `HASKOIN_TEST_BCHN` and `HASKOIN_TEST_VALKEY`.
With none of them set, they start them in the machine's rootless Podman,
as under `haskell-dev test` with Stack; with only some set, they stop at
once, saying which are missing. The app sets all three to the programs
of this flake, so the machine needs only Nix with flakes on
([nixos.org/download](https://nixos.org/download/)). `nix develop` sets
them too, for a Stack run of the tests on plain processes. One test
needs Podman itself (`Haskoin.Store.Node.LocateSpec`) and is pending
without it.

`nix build .#checks.x86_64-linux.tests` runs the whole suite inside
Nix's sandbox, which has no network and no Podman, the same way, in as
many processes as `test-jobs` of `haskell-dev.toml`, with seed 1; the output is
what the tests printed. The passwords of the nodes and of Valkey are in
files that only the user can read, never on a command line.

What it builds (`nix/tests.nix`):

- `packages.release-tests` (once `packages.tests`, a name kept): the
  store's package built again with its test suite compiled and not run,
  from the same package set and flags as the shipped store (`-O2` and
  the specialisation flags), with no documentation and no profiling
  libraries (`nix/haskell-dev.nix`). Its source is what the store
  compiles and the Haskell modules of `test/`, so that a change of a test
  builds the test program again and never the shipped store. It keeps
  the test program and the store's program in `libexec/` in the layout
  of Cabal's build folder, `spec/spec` and `haskoin-store/haskoin-store`,
  where the test of the command line looks for the second, and links
  `bin/spec` to the first.
- The files that the tests read by a path relative to the root of the
  repository: `test/data`, `containers/` (the test of the pod's units
  runs `containers/pod/install --units`), the README (the tests of its
  tables), `src/` and `app/` (two tests read the code: the RPC methods
  that it calls, `Haskoin.Store.Node.RpcSpec`, and what the web handlers
  import, `Haskoin.Store.Web.PinnedSpec`) and `haskell-dev.toml`. A
  change of these builds nothing but the copy.
- `apps.test`: `nix/run-tests.py`, run by Nix's Python.

The app copies those files into a working folder,
`~/.cache/haskoin-store-test/run-XXXX` (or under `$XDG_CACHE_HOME`),
writable, since some tests change copies of the data; it runs the test
program there, with a temporary folder of its own for each process, and
removes the folder at the end. It keeps one file between runs,
`~/.cache/haskoin-store-test/times.json`: how long each share of the
tests took, so that the longest start first, as `haskell-dev` does. The
tests remove their own containers, as under `haskell-dev`.

It splits the tests as `haskell-dev test` does, from the same
`haskell-dev.toml`: a process for each spec module, and for each group
of the modules of `slow-specs`; `test-jobs` processes at once, never
more than the machine has processors, or `--jobs N`. It prints the
failures and one summary, and exits 1 if a process failed. `--match`
runs its paths in one process with hspec's usual output; any other
argument goes to the test program of every process.

How it differs from `haskell-dev test`:

- The tests are compiled with nixpkgs' hspec 2.11.17 and QuickCheck
  2.16, where Stack's snapshot has 2.11.18 and 2.17.1 (the upper bounds
  of `package.yaml` are dropped for this build alone). Building newer
  ones would build haskoin-core, whose library has generators of
  QuickCheck, and so the store, a second time. A seed so gives other
  random cases than under `haskell-dev`.
- From a checkout, Nix sees only the files that git tracks: a new test
  file must be added to git (`git add -N` is enough) before it is built.
  After any change of the store or of a test, Nix builds the whole
  package again, the library included, from a clean folder; the shipped
  store is never built again for a change of a test.
- It takes no module names: `--match` narrows it.

A test that comes to read another file of the repository by a relative
path fails here and not under `haskell-dev`, with "does not exist": add
the file to `data` in `nix/tests.nix`.

Measured on 8 December 2026 on the owner's workstation (12 cores, 24
threads), builds held to `--max-jobs 3 --cores 8`, with another agent's
builds and benchmark beside, from a `git+file://…?rev=COMMIT` reference
of the flake, the nearest to `github:` before the branch is pushed:

| Step | Time |
| --- | --- |
| The test program, everything else already built (the shipped store's package set in the store) | 2.8 min |
| The same after a change of one line of a test | 2.3 min |
| The whole suite, 12 processes | 70 s: 1,535 examples, 0 failures, 1 pending |
| The whole suite, `--jobs 6`, while a benchmark ran | 112 s |

On a machine with nothing built, the first run builds first what the
shipped store needs, about 20 minutes above ("On the machine's Nix"),
and the nodes and Valkey of the tests. The
test program and its C libraries are 234 MB in the store; the build of
the package, with its library, refers to GHC and is left to the garbage
collector.

### haskell-dev with Nix

`haskell-dev` (jprupp/tools) builds with Nix instead of Stack when given
`--nix`, or with `builder = "nix"` in `haskell-dev.toml`. It then builds
three outputs of the flake, which `nix/haskell-dev.nix` makes from the
store's package, the same in each package of the project:

| Output | What it is | Used by |
| --- | --- | --- |
| `dev-tests` | The test program and the store's program, the store compiled at `-O0` against the libraries of the shipped store | `haskell-dev build`, `haskell-dev test` |
| `release-tests` | The test program of `nix run .#test`, at the release's `-O2` | `haskell-dev test --release` |
| `docs` | The Haddock pages of the library, what Haddock printed, and the modules of every package of the build | `haskell-dev docs` |

`haskell-dev` builds them with `nix build .#OUTPUT --out-link
.haskell-dev/OUTPUT` and runs the test program from that link in the
root of the checkout, in several processes, as under Stack; `docs`
checks the pages there. Since the libraries are those of the shipped
store, the binary cache of a release serves them all ("The binary
cache"): a machine that trusts it compiles the store and nothing else.
As with `nix run .#test`, Nix sees only what git tracks (`haskell-dev`
stops on a Haskell source that git does not know), and builds the whole
package again after any change.

Measured on 11 December 2026 on the owner's workstation (12 cores, 24
threads), on the same commit, each library already in the Nix store or
in `~/.stack` (the machine did not trust the project's cache, so nothing
came from it), one run each:

| Step | Nix (`--nix`) | Stack |
| --- | --- | --- |
| Build the package and its tests | 49 s, the whole package at `-O0` | 47 s, clean work folder |
| A build with nothing changed | 0.2 to 6 s | under a second |
| The whole suite, 12 processes | 127 s: 1,562 examples, 0 failures, 1 pending | 103 s: the same |
| After a change of one line of `Haskoin.Store.Web` | 46 s: the whole package again | 20 s |
| `docs`, with the check | 74 s, nothing to report | 225 s, nothing to report |
| `test --release`: build at `-O2` and the suite | 191 s, of which the suite 65 s: the same counts | not measured |

The suite's time varies by tens of seconds from run to run with the load
of the machine, whatever built it. Where Nix loses is the change of one
line: it compiles the whole package in a clean folder, where Stack
compiles one module and links.

## The binary cache

At each release the hooks of `haskell-release` write the cache of the
project with `scripts/publish-nix-cache` and upload it
([containers.md](containers.md), "The binary cache";
[release.d](../release.d/README.md)). It holds what the six images of the pods need and cache.nixos.org
lacks: the store (`packages.haskoin-store`, at `-O2`), both nodes
(`packages.bitcoind`, `packages.bitcoin-cash-node`), the small files of
the images, and the files that cabal2nix writes as Nix reads the flake.
It holds what their build used and cache.nixos.org lacks too: the
Haskell libraries that the flake builds itself, at `-O2` (those of its
overlay, and those of nixpkgs built again because they depend on one of
them, such as warp and tls), and the sources downloaded for them. A
`nix build .#haskoin-store` from the checkout of a release then
compiles nothing; from a later commit, only the store and the libraries
that the commit changed.
Valkey and everything else of nixpkgs come from cache.nixos.org. The
store at `-O1` (its libraries are nixpkgs' own, at `-O1`), the test
program and the static build are not in it.

A developer's Nix uses it when told of it. With the machine's Nix, in
`/etc/nix/nix.conf` (the daemon of a multi-user install takes a new
substituter only from its own settings, or from a trusted user), then a
restart of `nix-daemon`:

```
extra-substituters = https://packages.haskoin.com/nix
extra-trusted-public-keys = packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=
```

A trusted user, or a single-user install, can give both on the command
line instead:

```sh
nix build github:jprupp/haskoin-store/v3.0.0#haskoin-store \
  --option extra-substituters https://packages.haskoin.com/nix \
  --option extra-trusted-public-keys packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=
nix run github:jprupp/haskoin-store/v3.0.0#haskoin-store -- --help    # with the same options
```

The key is that of `containers/pod/nix-cache`, the one file that pins
it. The cache serves a package only to a build that asks for the same
store path, the hash of its whole recipe: a release's tag, or a commit
whose files of the store's source (`storeSource` of `flake.nix`, the
README and the changelog among them) and `flake.lock` are those of a
release. Any other commit compiles the store, and takes the rest from
the caches. The machine's Nix gives the same paths as the installer's
builder: checked with Nix 2.35.6 against the builder's 2.36.0.

### The binary cache for development

`flake.nix` names the cache and its key in its `nixConfig`, so that a
developer's `nix build` can take the libraries from it. Nix takes a
cache from a flake only from a user that it trusts, and asks first:

- **With the machine's settings (best):** the two lines above in
  `/etc/nix/nix.conf`, and a restart of `nix-daemon`. Every user and
  every flake of the machine then uses the cache, and the `nixConfig` of
  the flake is not needed. CI does this (jprupp/tools,
  `haskell-nix.yml`).
- **As a trusted user:** `trusted-users = root jprupp` in
  `/etc/nix/nix.conf`, and `accept-flake-config = true` in
  `~/.config/nix/nix.conf`, or `--accept-flake-config` on each command.
  A trusted user can give the daemon any setting, so this is root's power
  in effect: keep it for one's own machine.

Otherwise Nix prints "ignoring untrusted flake configuration setting"
and builds without the cache: the build is the same, only longer.

A release's cache holds the libraries of `dev-tests`, `release-tests`
and `docs` too (`scripts/publish-nix-cache`, step 2): the inputs of
their derivations, not the outputs, which are the store itself. All of
them are inputs of the shipped store already, so they add nothing to
the cache today: the one library of the tests that the flake builds
itself, `podman-test`, is needed by the package's internal library
`integration`, and hspec and QuickCheck come from cache.nixos.org. The
step keeps it so when a test comes to need a library that the store
does not. Measured on 11 December 2026: 74 of
the paths that these outputs use are not on cache.nixos.org, 629 MB
unpacked, every one of them already among the paths of the release.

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

With the machine's Nix, its settings hold, unless `CPUS=N` is given:
then Nix's `cores` is N and `max-jobs` half of it, rounded up, and
`JOBS` sets `max-jobs` alone. In the container, by default a build has
the whole machine: no limit of processors, Nix's `cores = 0` and
`max-jobs = 4` (with GHC compiling modules in parallel that keeps 24
threads busy, while four GHCs of 1 to 3 GB each stay well inside the
memory limit). The container's memory is capped at 24 GB, which leaves
the desktop about 7 GB of the 31; `MEMORY` changes it, and `CPUS` also
caps the container's processors.

In the container, a result stays inside the volume. To give it a name
that keeps it from Nix's garbage collector, write it there:
`--out-link /nix/var/result-x`. The image of a pod is a stream, which
Podman reads from a pipe, so the archive is never stored:

    nix build --out-link result-image .#pod-btcreg
    ./result-image | podman load

`containers/pod/install` runs Nix the same way, in its own container of
a pinned image of Nix with the same four options and the same volume
([containers.md](containers.md), "The builder"), or, with `--host-nix`,
with the machine's Nix ([nixos.md](nixos.md), "The installer with the
machine's Nix").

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

- Hackage packages come by the hash of their archive
  (`callHackageDirect`): nixpkgs' copy of the Hackage index is older than
  fast-logger 3.2.9, so `callHackage` cannot find it.
- A Hackage revision (a new `.cabal` that widens bounds) must be named
  with the hash of its `.cabal`, the same that `stack.yaml.lock` records:
  podman-test 0.1.0 is at revision 1, network-run 0.6.0 at revision 2.
- cabal2nix takes the C library `libsecp256k1` for the old Haskell
  package `secp256k1`, which nixpkgs marks broken: secp256k1-haskell is
  given nixpkgs' C library by hand.
- The tests of warp call `curl`, which its build lacks: warp is built
  without its tests. tls, rebuilt because network is, failed three
  randomised tests of TLS 1.3 session resumption in one run of two (the
  cold run): it is built without its tests too. Every other library that
  the overlay builds or rebuilds runs its tests, as nixpkgs does.
- The store's source is the files the build reads, `containers/`
  included (the library of the tests embeds `containers/test-images`), so a
  change of `docs/` or `scripts/` builds nothing; `README.md` and
  `CHANGELOG.md` are in it, since Cabal installs them.
- The store is built once, with `justStaticExecutables` (the programs,
  no library, no reference to GHC). That is a derivation of its own:
  building the plain package as well compiles the whole store twice.

The versions of the snapshot and of nixpkgs differ elsewhere too; for
example tls is 2.4.3 here and 2.4.6 in the snapshot. Only what the store's
bounds refused was moved.

## The nodes

Each node is built from source with only what the store and its tests
need compiled in. The store needs of a node:

- its RPC server, which it calls with the cookie, and `bitcoin-cli`, which
  the pod's health checks call;
- ZeroMQ: `hashblock` and `sequence` on Bitcoin Core, `hashblock`,
  `hashtx` and `hashds` on Bitcoin Cash Node;
- the block and undo files, the coin statistics index, and on Bitcoin Cash
  Node its proofs of double spends: built in, turned on at run time;
- peers, as any full node;
- the wallet, for the tests only: they call createwallet, getnewaddress,
  sendtoaddress, sendmany, fundrawtransaction, listunspent and
  signrawtransactionwithwallet. The pod turns it off at run time.

| | Bitcoin Core 32.1 | Bitcoin Cash Node 29.2.0 |
| --- | --- | --- |
| Compiled in | bitcoind, bitcoin-cli, wallet (SQLite), ZeroMQ, NAT-PMP and PCP (no option leaves them out; off at run time, as today) | bitcoind and bitcoin-cli, wallet (Berkeley DB 5.3), ZeroMQ |
| Left out | GUI, tests, bench, fuzzing, bitcoin-tx, bitcoin-util, bitcoin-wallet, bitcoin-chainstate, the `bitcoin` wrapper, multiprocess (IPC, and Cap'n Proto with it), external signer, tracepoints, embedded ASMap | GUI, tests, bench, bitcoin-tx, seeder, consensus library, UPnP and NAT-PMP (and miniupnpc and libnatpmp), QR codes, D-Bus, manual pages |
| Built but not kept | | bitcoin-wallet (no option leaves it out with the wallet on), the static libsecp256k1 |

No test, unit or script of the store calls a left-out program. Bitcoin
Cash Node still accepts `-upnp=0` and `-natpmp=0`, which the tests and
the pod pass, as hidden options. The reasons for each flag are comments in
`flake.nix` and `nix/bitcoin-cash-node.nix`.

Bitcoin Core is nixpkgs' package with other flags, which nixpkgs checks
against the builders' signatures of `SHA256SUMS`; its SHA-256 is in the
same `SHA256SUMS` as the binary archive that the present image pins.
`bitcoindBuild` in `flake.nix` takes another version and its SHA-256, for
a release that nixpkgs does not have yet.

Bitcoin Cash Node is built from the commit of its tag v29.2.0, the same on
GitHub and on GitLab. The tag and the commit are not signed, and the
signed `SHA256SUMS` of the release name a source archive that is published
nowhere: the source could not be checked against a signed hash. Nix pins
the hash of the source tree. Two traps of its build: its scripts name
`/usr/bin/env`, absent from the sandbox, and a second "native" tree that
it configures for its code generators keeps the tests on, so zlib must be
there.

What the custom Bitcoin Core removes from nixpkgs' prebuilt one, with the
wallet kept: bitcoin-tx, bitcoin-util, bitcoin-wallet, the `bitcoin`
wrapper, IPC, external signer, tracepoints and the embedded ASMap. Its
closure (the package and every library it loads) is 75 MB instead of
182 MB, its `bitcoind` 15.6 MB instead of 17.2 MB, and it costs a build
of about 2.5 minutes where the prebuilt one downloads in seconds.

## What was run

### The trial, in the container

On 8 December 2026, before Nix was installed on the workstation, in the
container of `nix/run`, held to 8 processors and 16 GB for the sake of
another test suite running beside it, and with Nix running up to 4
builds at once. The store then was `-O1` by default. Wall times:

| Step | Time | What it did |
| --- | --- | --- |
| Cold: first fill of the volume | 20 s | Podman copies the image's `/nix`, 671 MB |
| Cold: evaluating the flake | 25 min | the evaluation runs cabal2nix on each package of ours, so it downloads GHC (2.7 GB unpacked) and the libraries first; the line was slow (below) |
| Cold: building the image | 23 min | 71 derivations built (55 Haskell packages, both nodes, the image), 287 paths downloaded (184 MB); in two goes, as below |
| The store alone (the other libraries built) | 1 min | all 140 modules, at -O1 |
| The 53 packages of the overlay and the store at -O2 | 13 min | with their tests, documentation and profiling libraries, as nixpkgs builds them |
| Bitcoin Core | 2.5 min | from source; nixpkgs' prebuilt one downloads in 1 min |
| Bitcoin Cash Node | 2 min | from source |
| The image, all else built | 4 s | then `podman load`, 8 s |
| A change of one line of the store | 58 s | the store again, whole, and the image's last layers; 76 s at -O2 |
| The same change reverted | 2 s | the old store is still in the volume: nothing built |

The cold build ran in two goes: the first stopped after 12.6 minutes on
the tests of tls (above), with both nodes and most libraries built; the
second, with those tests off, built the rest in 10.8 minutes. A cold run
from nothing to an image is so about 50 minutes on this line, half of it
downloads. A first install of the pod, in the Ubuntu 26.04 machine of
`ci-local`, stopped the same way after 23 minutes, on a property of
haskoin-core's tests that gave up on its random cases: the flake builds
haskoin-core without its tests since, as it builds the store.

A change of one line rebuilds the whole package of the store, not one
module: Nix builds a package from a clean folder each time. Nothing else
is built. The image after it shares 57 of its 59 layers with the one
before: the layer of the store and the last one, which holds the links
in `/bin` and the configuration.

The image is 296 MB in 59 layers, for the store, Valkey and both nodes.
The present images are 328 MB for Bitcoin Core, 204 MB for Bitcoin Cash
Node and 144 MB for Valkey, each with its own Ubuntu.

Downloads dominate a cold run. The line gave 0.4 MB/s from
`cache.nixos.org` while the cold run was downloading too. The volume
`haskoin-nix` was 14.0 GB at the end of the trial, with every attempt,
both nodes without the wallet as well, and the -O2 store in it; a cold
volume after one build of the image was 10.5 GB. Most of it is GHC and
the libraries that the builds need, not what the image holds.

-O2 on every library, as `stack.yaml` has it, would rebuild all of them:
the store's derivation names about 400 Haskell packages (their test
libraries included), none of which the public cache would then have.
Not built; from the 13 minutes of the 53 packages, expect one to two
hours. The web benchmark below finds no gain to justify it.

The proof of the image (then named `localhost/haskoin-nix-trial`, with
the old names of Bitcoin Cash Node's programs), from the host:

    podman run --rm localhost/haskoin-nix-trial haskoin-store --version
    podman run --rm localhost/haskoin-nix-trial /opt/bitcoin-core/bin/bitcoind -version
    podman run --rm localhost/haskoin-nix-trial /opt/bitcoin-cash-node/bin/bitcoind -version
    podman run --rm localhost/haskoin-nix-trial valkey-server --version

They print `3.0.0`, `Bitcoin Core daemon version v32.1.0`, `Bitcoin Cash
Node Daemon version v29.2.0-g07576013c9` and `Valkey server v=9.2.0`. Each
node, started from the image on regtest with its ZeroMQ options, answered
`getblockchaininfo`, listed its ZeroMQ notifications, and made a wallet
with `createwallet` and an address with `getnewaddress`.

### On the machine's Nix

On 8 December 2026, with Fedora's Nix 2.35.6 (its daemon, flakes and the
sandbox on), on the same workstation, held to `--max-jobs 3 --cores 8`
while another agent built beside it:

| Step | Time | What it did |
| --- | --- | --- |
| Seeding the store from the volume of the trial | 36 s | `nix copy --from 'local?real=…&state=…&read-only=true'` of the 779 paths of the volume signed by `cache.nixos.org` (8.3 GB unpacked): a user that is not trusted by the daemon may copy only signed paths, which are exactly what would have been downloaded |
| The four packages, from there | 21 min | `nix build .#haskoin-store .#bitcoind .#bitcoin-cash-node .#valkey`: 56 packages built from source (the overlay's at -O2, with their tests, both nodes, the store), the rest from the store or the cache |

What the store, Bitcoin Core and Valkey need from nothing, counted on
8 December 2026 from the closure of their derivations with their build
inputs: 899 paths from the public cache, 1.1 GB to download (the
`FileSize` of their `.narinfo`) and 10.2 GB unpacked, mostly GHC and the
Haskell libraries; and 491 paths built or fetched from their sources,
0.9 GB. The three with the libraries that they load are 213 MB: the
store 167 MB, Bitcoin Core 75 MB and Valkey 70 MB, which share their C
libraries.

## -O1 or -O2: the web benchmark

Does -O2 make the store answer faster? Three builds of the same code
answered the same requests on 8 December 2026:

- **Nix -O1**: `.#haskoin-store-O1` (then `.#haskoin-store`), nixpkgs'
  defaults, -O1 everywhere.
- **Nix -O2 own**: `.#haskoin-store` (then `.#haskoin-store-O2`), -O2 on
  the 53 packages that the flake builds itself, and
  `-fspecialise-aggressively -fexpose-all-unfoldings` on the store and
  nqe; every other library from the public cache, at -O1.
- **Stack -O2 all**: the release build of `stack.yaml`, -O2 on every
  library, from commit 9cded7fe (the same program: the commits after this
  branch's base change tests and one comment). Not a clean comparison: it
  links Fedora 45's RocksDB 11.1.1 where the Nix builds link nixpkgs'
  10.10.1, and the snapshot's versions of the libraries (tls 2.4.6 and
  not 2.4.3, for example).

**The set-up.** One Bitcoin Core 32.1 regtest node and one Valkey 9.2.0
for each store, both from the flake, ran throughout, each in a container
on the host's network, bound to 127.0.0.1. The two Nix stores ran from
the volume's Nix store in a container on the host's network (no pasta),
the Stack store natively. Each followed the node through its RPC with
the cookie and read its files in place. The chain: 340 blocks; an
address paid by 3,000 transactions; an xpub of 300 addresses holding
6,000 coins; a block of 5,001 transactions (1.1 MB); and, to give the
first sync some weight, 100 blocks of 2,000 transactions each (58 MB of
block files in all). All three stores gave the same bytes to every
request measured.

**The method.** The one of `docs/containers.md` (native or pod): each
program on processors of its own (`taskset`: the store under test 0-5,
with six GHC capabilities, `+RTS -N6`; wrk 8-11; the Valkeys 12-15; the
node 16 and 17; rootless Podman here has no cpuset controller, so the
containers were pinned after they started); for each request, each build
in turn, 2 s of wrk not counted and 10 s counted; three rounds with
8 clients, then three with 64, the order of the builds reversed every
other round. Each figure is the median of three rounds; the spread is
half the distance from the lowest round to the highest, as a share of
the median; "rounds apart" says whether every round of the build beat
(or lost to) every round of Nix -O1. CPU ms/req is the store's CPU time
(user and system) over the 10 s, divided by the requests answered. The
load average was 1.2 before each set of rounds. All answers were 200.

| Clients | Request | Build | Req/s (spread) | p50 ms | p99 ms | MB/s | CPU ms/req | Req/s vs -O1 | Rounds apart |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 8 | health | Nix -O1 | 27,629 (±1%) | 0.25 | 3.10 | 56.7 | 0.156 | +0% |  |
| 8 | health | Nix -O2 own | 27,833 (±1%) | 0.25 | 3.14 | 57.1 | 0.153 | +1% | yes |
| 8 | health | Stack -O2 all | 28,509 (±1%) | 0.25 | 2.97 | 58.5 | 0.152 | +3% | yes |
| 8 | addr-balance | Nix -O1 | 23,446 (±2%) | 0.33 | 1.45 | 7.8 | 0.127 | +0% |  |
| 8 | addr-balance | Nix -O2 own | 23,949 (±0%) | 0.32 | 1.38 | 7.9 | 0.123 | +2% | yes |
| 8 | addr-balance | Stack -O2 all | 23,937 (±1%) | 0.32 | 1.48 | 7.9 | 0.121 | +2% | no |
| 8 | addr-txs | Nix -O1 | 8,293 (±2%) | 0.89 | 2.42 | 91.5 | 0.503 | +0% |  |
| 8 | addr-txs | Nix -O2 own | 9,163 (±1%) | 0.81 | 2.30 | 101.1 | 0.450 | +10% | yes |
| 8 | addr-txs | Stack -O2 all | 8,966 (±2%) | 0.83 | 2.29 | 98.9 | 0.462 | +8% | yes |
| 8 | xpub-summary | Nix -O1 | 1,193 (±1%) | 6.61 | 8.71 | 0.4 | 0.872 | +0% |  |
| 8 | xpub-summary | Nix -O2 own | 1,202 (±2%) | 6.53 | 8.58 | 0.4 | 0.791 | +1% | no |
| 8 | xpub-summary | Stack -O2 all | 1,199 (±2%) | 6.57 | 8.51 | 0.4 | 0.767 | +0% | no |
| 8 | block-txs-small | Nix -O1 | 407 (±1%) | 19.23 | 31.03 | 126.9 | 10.508 | +0% |  |
| 8 | block-txs-small | Nix -O2 own | 413 (±1%) | 19.07 | 30.06 | 128.6 | 10.341 | +1% | yes |
| 8 | block-txs-small | Stack -O2 all | 413 (±1%) | 19.09 | 30.14 | 128.7 | 10.392 | +1% | no |
| 8 | block-txs-large | Nix -O1 | 20 (±1%) | 375.67 | 525.78 | 107.8 | 208.227 | +0% |  |
| 8 | block-txs-large | Nix -O2 own | 21 (±1%) | 365.80 | 552.49 | 110.0 | 204.143 | +2% | yes |
| 8 | block-txs-large | Stack -O2 all | 21 (±2%) | 371.16 | 529.41 | 108.6 | 203.990 | +1% | no |
| 8 | block-raw-large | Nix -O1 | 1,315 (±1%) | 5.58 | 10.93 | 2785.3 | 2.946 | +0% |  |
| 8 | block-raw-large | Nix -O2 own | 1,318 (±1%) | 5.57 | 10.76 | 2795.5 | 2.956 | +0% | no |
| 8 | block-raw-large | Stack -O2 all | 1,328 (±1%) | 5.54 | 10.59 | 2816.0 | 2.923 | +1% | no |
| 8 | block-raw-large-zstd | Nix -O1 | 784 (±3%) | 9.55 | 20.29 | 363.6 | 5.923 | +0% |  |
| 8 | block-raw-large-zstd | Nix -O2 own | 785 (±2%) | 9.51 | 21.08 | 364.2 | 5.922 | +0% | no |
| 8 | block-raw-large-zstd | Stack -O2 all | 791 (±2%) | 9.39 | 20.39 | 366.6 | 5.847 | +1% | no |
| 64 | health | Nix -O1 | 45,249 (±1%) | 1.25 | 5.82 | 92.9 | 0.112 | +0% |  |
| 64 | health | Nix -O2 own | 47,127 (±2%) | 1.23 | 5.55 | 96.8 | 0.110 | +4% | no |
| 64 | health | Stack -O2 all | 46,149 (±1%) | 1.21 | 5.57 | 94.8 | 0.112 | +2% | no |
| 64 | addr-balance | Nix -O1 | 28,327 (±1%) | 2.12 | 3.85 | 9.4 | 0.111 | +0% |  |
| 64 | addr-balance | Nix -O2 own | 29,224 (±1%) | 2.06 | 3.77 | 9.7 | 0.106 | +3% | no |
| 64 | addr-balance | Stack -O2 all | 28,608 (±2%) | 2.10 | 3.87 | 9.5 | 0.109 | +1% | no |
| 64 | addr-txs | Nix -O1 | 11,675 (±2%) | 5.20 | 11.93 | 128.8 | 0.463 | +0% |  |
| 64 | addr-txs | Nix -O2 own | 13,068 (±2%) | 4.63 | 11.58 | 144.2 | 0.410 | +12% | yes |
| 64 | addr-txs | Stack -O2 all | 12,622 (±1%) | 4.79 | 11.65 | 139.3 | 0.424 | +8% | yes |
| 64 | xpub-summary | Nix -O1 | 1,202 (±2%) | 55.98 | 70.34 | 0.4 | 0.943 | +0% |  |
| 64 | xpub-summary | Nix -O2 own | 1,198 (±1%) | 55.72 | 70.12 | 0.4 | 0.861 | -0% | no |
| 64 | xpub-summary | Stack -O2 all | 1,226 (±2%) | 54.63 | 69.77 | 0.4 | 0.821 | +2% | no |
| 64 | block-txs-small | Nix -O1 | 381 (±2%) | 139.99 | 1030.00 | 118.9 | 12.140 | +0% |  |
| 64 | block-txs-small | Nix -O2 own | 385 (±2%) | 143.47 | 912.18 | 120.3 | 11.985 | +1% | no |
| 64 | block-txs-small | Stack -O2 all | 384 (±1%) | 141.38 | 974.16 | 119.8 | 12.027 | +1% | no |
| 64 | block-txs-large | Nix -O1 | 16 (±0%) | 1830.00 | 1960.00 | 94.4 | 267.037 | +0% |  |
| 64 | block-txs-large | Nix -O2 own | 16 (±0%) | 1830.00 | 1970.00 | 94.7 | 260.793 | +1% | no |
| 64 | block-txs-large | Stack -O2 all | 16 (±5%) | 1810.00 | 1970.00 | 95.0 | 270.750 | -1% | no |
| 64 | block-raw-large | Nix -O1 | 1,063 (±1%) | 56.86 | 143.96 | 2252.8 | 3.669 | +0% |  |
| 64 | block-raw-large | Nix -O2 own | 1,066 (±3%) | 55.31 | 152.43 | 2263.0 | 3.685 | +0% | no |
| 64 | block-raw-large | Stack -O2 all | 1,056 (±1%) | 57.38 | 141.24 | 2242.6 | 3.681 | -1% | no |
| 64 | block-raw-large-zstd | Nix -O1 | 638 (±1%) | 96.19 | 503.74 | 296.4 | 6.826 | +0% |  |
| 64 | block-raw-large-zstd | Nix -O2 own | 634 (±3%) | 83.05 | 728.71 | 294.5 | 6.846 | -1% | no |
| 64 | block-raw-large-zstd | Stack -O2 all | 651 (±2%) | 84.19 | 534.73 | 302.1 | 6.706 | +2% | no |

**The first sync.** From the start of an empty store (its Valkey
emptied) until `/health` said healthy at the node's tip, polled every
0.1 s; three rounds, the order turned each round:

| Build | Rounds (s) | Median (s) |
| --- | --- | --- |
| Nix -O1 | 4.29, 4.05, 4.19 | 4.19 |
| Nix -O2 own | 3.96, 4.04, 4.06 | 4.04 |
| Stack -O2 all | 3.51, 3.48, 3.43 | 3.48 |

The two Nix times include the start of a container, about 0.2 s.

**What it shows.** -O2 on our own packages buys about 10% on the list of
an address's transactions (8 clients and 64, every round), 1 to 4% on
the small requests and the JSON of blocks (just beyond the spread with
8 clients, within it with 64), and nothing on raw blocks, compressed or not, where RocksDB, the copy of the
bytes and zstd do the work. It cuts the CPU time of an xpub summary by
9% without more of them a second: that request waits on Valkey and the
database more than on the processor. The Stack build, with -O2 on every
library, is no faster than Nix -O2 own on any request beyond the spread
(and slower on an address's transactions with 8 clients, every round);
it syncs 0.4 to 0.5 s sooner, of which the container's start is 0.2 s,
and the rest may as well be its RocksDB as its flags. So -O2 on the
libraries of the public cache shows no gain worth an hour or two of
rebuilding them; -O2 on the packages the flake builds already is a
modest, real gain, for about 8 minutes of build after a change of one of
them (wreq, warpy-server, haskoin-core and the store, rebuilt at -O2
with the whole machine, flake evaluation included).

So the package `haskoin-store`, which the image holds, is the build "Nix
-O2 own". `haskoin-store-O1` stays, built only when asked for: a change of
the store tried out builds in about a minute instead of eight.

## The static build

**In short.** `haskoin-store-static` is the store as one file,
`haskoin-store`, with every library inside it, the C library too. It
runs on any Linux for x86-64, from an old server to an empty container,
with nothing else installed. Nix is the only supported way to make it.

Words used here:

- **Static linking**: the libraries are copied into the program when it
  is built. A program linked dynamically, as the usual build is, loads
  them from the system each time it starts, so the system must have them,
  in versions that fit.
- **glibc** and **musl**: two C libraries for Linux. glibc is the one of
  nearly every distribution, and is not made to be linked statically;
  musl is.
- **The bundle**: Mozilla's list of the certificate authorities that
  browsers trust, as nixpkgs packages it (`cacert`), named by the version
  of NSS, Mozilla's TLS library, that it comes from.

### How to build it

    nix build .#haskoin-store-static        # result/bin/haskoin-store
    nix/build-static ~/bin/haskoin-store    # the same, copied to a path of yours

`nix/build-static` uses the system's Nix when there is one, and
otherwise Nix in a container through `nix/run`. Both build what git
tracks. `file` says of the result "statically linked", and `ldd` "not a
dynamic executable"; Nix finds no path of its store inside it, so the
file is its own closure. `haskoin-store` is 39.3 MB; the glibc
`haskoin-store-O2` is 25.4 MB, and its closure, with glibc, RocksDB and
the rest, 167 MiB. `result/bin` holds the static
`haskoin-node-files` too; `nix/build-static` copies the store alone.

How long it takes, on this workstation, with the system's Nix (2.35.6),
`--max-jobs 3 --cores 8`, beside the glibc builds and another agent's:

- **The first time, from an empty Nix store: about one hour.** First 746
  MB from the public cache (the C compiler for musl and the C
  libraries), then GHC for musl, which is not in the public cache and was
  built here in 35 minutes, then about 220 Haskell libraries for musl.
  The hour includes the failed attempts that led to the fixes below.
- **After a change of the store's own source: 66 s**, the store alone
  being compiled again and linked.

### What it needs of the system

- **A Linux kernel for x86-64.** Nothing in it uses an instruction newer
  than the baseline of x86-64 without asking the processor first (below).
- **Certificates, or none.** The store's only requests to the outside are
  the prices of Blockchain.info. It trusts the system's certificates
  whenever it finds any, where every program of the TLS library looks:
  `SSL_CERT_FILE`, `SSL_CERT_DIR`, `SYSTEM_CERTIFICATE_PATH`, then
  `/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem`, `/etc/ssl/certs/`
  and `/etc/ssl/cert.pem`. Only where it finds none at all does it trust
  the bundle built into it, and then it logs one line, of level Info:
  "The system has no certificates of authorities: the requests to
  Blockchain.info trust the bundle built into this program, NSS 3.131.1,
  of 118 certificates".
  A store run with `--no-blockchain-info` makes no request, and logs
  nothing of certificates. The other builds carry no bundle and behave as
  before; `Haskoin.Store.Web.Certificates` says why the system wins.
- **Nothing for memory.** At the end of a bootstrap, the usual build gives
  the system back the memory that `malloc` holds free, with glibc's
  `malloc_trim`. musl has no such call, so in this build that step does
  nothing (`giveBackFreeMemory` of `Haskoin.Store.Settled.Build.Machine`).
  The `malloc` of this build is mimalloc (below), which gives back the
  pages it holds free on its own, about a second after they are freed
  (its option `purge_delay`, 1000 ms; four times that in its arenas).
  After the first sync of the benchmark's chain, a bootstrap of 58 MB of
  block files, the static store held about as much as the glibc one
  (below). That chain is small: the memory after the bootstrap of a real
  chain was not measured.
- **Name resolution as musl does it.** musl reads `/etc/hosts` and
  `/etc/resolv.conf`, and none of glibc's NSS modules (`nsswitch.conf`):
  a host name of `--redis-url` or `--node-rpc` that only such a module
  knows does not resolve.

Everything else it needs is what every build needs: its node, with the
node's files, and Redis or Valkey.

### How it is made

`nix/static.nix` takes nixpkgs' `pkgsStatic`: every C library built for
musl as a static archive, and a GHC that makes programs for musl. To
nixpkgs that is a cross build, as the build machine runs glibc. Template
Haskell, which the store uses to embed its Lua scripts, then runs in
GHC's external interpreter, a static musl program that the build machine
runs directly (nixpkgs' `iserv-proxy`). The other route, `pkgsMusl` with
static C libraries, rebuilds the whole tool chain for musl, and needs a
musl GHC to start from, not in the public cache either.

It applies the flake's overlay and `optimise`, so the flags are those of
`haskoin-store-O2`: -O2 on the packages that the overlay builds, and the
specialisation flags on the store and nqe. Then:

- the Haskell binding of libsecp256k1 gets the static libsecp256k1, where
  the overlay names the usual one;
- rocksdb-haskell-jprupp names, after `rocksdb`, the libraries that
  RocksDB calls: snappy, lz4, zstd, bz2, zlib, liburing and the C++
  library. A shared librocksdb names them itself; an archive does not;
- file-embed is patched (`nix/file-embed-root.patch`). The external
  interpreter stops, with exit code 1, when Template Haskell lists a
  folder (`getDirectoryContents`, tried alone; reading a file, the
  current folder and `canonicalizePath` work). `makeRelativeToProject`
  lists the folders above the source file to find its `.cabal`, and the
  store and wai-app-static call it. The patch takes the path from the
  package's root, where Cabal compiles, when it is there;
- wai-websockets is built without its example program, which embeds a
  folder;
- the program `haskoin-store` is linked with mimalloc, Microsoft's
  allocator as nixpkgs builds it for musl (3.5.3), in place of musl's
  `malloc`: with musl's, the store answered up to a third fewer requests
  a second than the glibc build; with mimalloc, as many (below). Its
  object `mimalloc.o` is given to GHC as an input of that program alone:
  with `-optl` it comes after musl's `libc.a`, which then defines
  `malloc` first and the link fails on the second definition; given to
  the whole package, the external interpreter loads it beside its own
  `malloc` and stops. `haskoin-node-files` keeps musl's;
- the store is built with the Cabal flag `fallback-certificates`, and the
  bundle's file and version as macros of the preprocessor
  (`HASKOIN_STORE_CA_BUNDLE`, `HASKOIN_STORE_CA_BUNDLE_VERSION`):
  variables of the environment do not reach the external interpreter.
  The file is `ca-no-trust-rules-bundle.crt` of `cacert`: the
  certificates trusted for servers, without the rules of trust of
  OpenSSL's format, which the TLS library would not read.

GHC for musl does its arithmetic of big numbers itself
(`native-bignum`), so GMP is not in the file at all. RocksDB with snappy,
lz4, zstd, bzip2, zlib and liburing, libsecp256k1, the C++ library and
mimalloc are.

**Processors.** nixpkgs builds for the baseline of x86-64 unless told
otherwise, and nothing here tells it: `pkgsStatic`'s platform names no
`gcc.arch`, and its `sse4_2Support` is off, so RocksDB is built with
`PORTABLE=1` and without `FORCE_SSE42`, and its CRC32C takes the code of
plain C; libsecp256k1 is built with nixpkgs' flags, none of them for the
processor; mimalloc is built with `MI_NO_OPT_ARCH`. Checked: every
function of the 225 static archives of the build, and `mimalloc.o`, was
disassembled, and those with instructions past the baseline listed. Each
of them is reached only after the program asks the processor (cpuid):
haskoin-core's SHA-256 (SHA extensions, AVX2), crypton's AES and GHASH
(AES-NI, PCLMUL), zstd's decoders for BMI2, bitvec's counts (AVX2,
POPCNT, BMI2) and entropy's RDRAND; PCRE2's hit is the question itself
(`xgetbv`). RocksDB, libsecp256k1,
snappy and mimalloc have nothing past the baseline: their only hit,
`tzcnt`, is `rep bsf`, which processors without BMI1 run as `bsf`. The
few hits in code that GHC compiled (`vmread`, `pabsb`) are its tables of
data beside the code, which the disassembler reads as instructions;
GHC is not told to use any extension.

### How it was proven

On 8 and 9 December 2026:

1. **From a clean checkout.** A `git clone` of the branch, at the commit
   before mimalloc, evaluated to the same derivation, so the same file,
   as the working copy: the build reads nothing that git does not track.
   (It was not built again from an empty Nix store.)
2. **Alone in an empty container.** An image `FROM scratch` that holds
   the file and nothing else (`podman export` lists `haskoin-store`
   alone). There it started, followed a regtest Bitcoin Core 32.1 of the
   flake through its RPC with the cookie and its files, synced the
   benchmark's chain of 335 blocks and answered. The build with musl's
   malloc said healthy and gave the same bytes as the glibc build to every
   request of the benchmark; the build with mimalloc, as committed, synced
   the same chain and answered the balance of the benchmark's address and
   the best block right (its health was degraded only by its check of the
   mempool, as the chain had seen nothing for two hours).
3. **The certificates**, in the same image, with both builds, on a
   mainnet Bitcoin Core with
   no peers and Bitcoin's block 1 alone (made from its known header and
   coinbase, checked by its hash), so that the store asks the real
   ticker of Blockchain.info:
   - no certificate in the container: the line of the bundle in the log,
     and `/health` said the ticker answered;
   - one unrelated certificate in `SSL_CERT_FILE`: no line of the bundle,
     the system's store was taken, and the ticker failed with "certificate
     has unknown CA";
   - `--no-blockchain-info`: no line, no request, no check `prices`.
4. **The choice itself**, by `Haskoin.Store.Web.CertificatesSpec`: the
   system's certificates when there are any, the bundle when there are
   none, and the system's, even none, when there is no bundle. It ran in
   Nix on the glibc build, its bounds lifted for nixpkgs' hspec 2.11.17 and QuickCheck
   2.16 (the suite asks 2.11.18 and 2.17.1); it was not run on the static
   build, whose tests nixpkgs does not build.

### Speed beside the glibc build: preliminary

**These figures are preliminary, and the comparison is to be repeated on
a quiet machine.** They were measured on the night of 8 to 9 December
2026 while other agents' virtual machines, Nix builds and test suites
ran on the same workstation, on and off; most rounds were discarded for
it (below). What they suggest is stated as such, not as a conclusion.

The method is that of the benchmark above, on its chain: three builds,
interleaved, each in an image `FROM scratch` (the glibc one with the
host's Nix store mounted in it), with the same CPUs, node and Valkeys:

- **glibc -O2**: the flake's `haskoin-store-O2`;
- **static, musl's malloc**: `haskoin-store-static` as first built, at
  commit a9ebf877;
- **static, mimalloc**: `haskoin-store-static` as it is now.

**The first sync**, from an empty database to the tip of 335 blocks,
with the resident memory of the store right after and ten seconds
later:

| Build | When, 1-minute load | Rounds (s) | Right after (MiB) | 10 s later (MiB) |
| --- | --- | --- | --- | --- |
| glibc -O2 | 22:59, 1.0 to 1.2 | 3.99, 3.81, 3.74 | 821 to 825 | 585 to 594 |
| static, musl's malloc | 22:59, 1.0 to 1.2 | 4.23, 4.28, 4.16 | 600 to 615 | 526 to 529 |
| static, mimalloc (scratch build) | 23:23, 2.5 to 3.2 | 4.29, 4.10, 4.06 | 780 to 841 | 696 to 736 |
| static, mimalloc (this commit) | 00:34, 1.6 | 4.22 | 806 | 719 |

Times are UTC. The first two were measured interleaved, the processors
99% idle; the third, by the same recipe as the output now has, with the
machine less quiet. They suggest that the static build syncs this small
chain about 0.3 s later, and that with mimalloc it holds about as much
memory as the glibc build; musl's own malloc held less.

**The web benchmark, 8 clients**: requests a second, the median of three
rounds of 10 s, the spread (half the range of the rounds) in brackets,
then the difference from glibc. Each round began only once the 1-minute
load was 2 or less (1.89, 1.90 and 1.79, at 00:01, 00:10 and 00:18
UTC), and each measurement once the processors were 92% idle; the first
round falls in an hour that the coordinator of the work reported as
disturbed, and other agents' virtual machines ran on and off during all
three.

| Request | glibc -O2 | static, musl's malloc | static, mimalloc |
| --- | --- | --- | --- |
| health | 25,878 (±3%) | 20,063 (±1%), -22% | 26,399 (±1%), +2% |
| addr-balance | 22,155 (±2%) | 22,470 (±1%), +1% | 22,549 (±3%), +2% |
| addr-txs | 8,741 (±2%) | 7,600 (±3%), -13% | 8,640 (±2%), -1% |
| xpub-summary | 1,184 (±1%) | 1,200 (±1%), +1% | 1,187 (±1%), +0% |
| block-txs-small | 394 (±4%) | 415 (±5%), +5% | 432 (±3%), +10% |
| block-txs-large | 21 (±3%) | 22 (±3%), +6% | 22 (±3%), +6% |
| block-raw-large | 1,250 (±4%) | 1,224 (±5%), -2% | 1,303 (±4%), +4% |
| block-raw-large-zstd | 779 (±3%) | 706 (±6%), -9% | 734 (±5%), -6% |

What it suggests: with musl's malloc, the static build answers the
small requests that allocate most (`/health`, an address's list of
transactions) 13 to 22% slower than glibc, and compressed raw blocks
about 9% slower, beyond the spread; the same pattern showed in the
discarded rounds. With mimalloc, those gaps close to within the spread,
except compressed raw blocks, still a few percent behind. That is why
the output links mimalloc; a quiet repetition should confirm it.

**64 clients: no figures.** The one round begun was stopped part way.
In it, the mimalloc build's large block as JSON showed 44 requests a
second at 81 µs: wrk counted answers that were not 2xx (`q64.err`: "sm
block-txs-large: answers not 2xx"), so that figure is of refusals, not
speed. wrk does not say which status they had, and the store's log
holds nothing of them; a single request for the same block afterwards
answered 200 with its 5.4 MB. The cause was not found.

**Discarded**: a first run of glibc against musl's malloc, three rounds
at 8 clients and three at 64 (22:59 to 23:19 UTC); a three-way run
stopped in its first round (23:25); another stopped after two rounds at
8 clients (23:32 to 23:56); and the round at 64 clients above.
Measured over loaded rounds, those runs showed the same gaps of musl's
malloc on `/health` and `addr-txs`.

### Limits

- Proven on x86-64 only. The output exists for aarch64 too ("Processors"),
  from nixpkgs' `pkgsStatic` for ARM; it was never built.
- The bundle is as old as the nixpkgs of `flake.lock`: a new one comes
  with a new build.
- GHC for musl is built on the machine, once, about 35 minutes; the
  libraries for musl, about 18 more. Neither is in the public cache.
- The store's test suite is not built for musl, as nixpkgs builds no tests
  of a cross build. What was run is the list above.
- Two fixes are local to this build and would go if nixpkgs mended its
  external interpreter: the patch of file-embed and wai-websockets
  without its example.
- Its speed beside the glibc build is preliminary (above), and the
  answers that were not 2xx at 64 clients are not explained.

## Pins in two places

The commits of haskoin-core, warpy, warpy-server and secp256k1-haskell
are in `stack.yaml` and in `flake.nix` (and `flake.lock`); the versions
and revisions of the
extra-deps in `stack.yaml` and `flake.nix`; the versions of the nodes in
`containers/test-images` and in the flake.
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
5. Bitcoin Core and Bitcoin Cash Node, against the tags of their test
   images (`containers/test-images`).

It needs `stack` and `nix`, and takes about 15 s. Run it after any change
of a pin on either side: a new commit of haskoin-core, warpy,
warpy-server or secp256k1-haskell (then `nix flake update haskoin-core`
and the like after the URL in `flake.nix`), a new extra-dep, a new node at
a release (CLAUDE.md, "The nodes at a release"). CI does not run it: the
one job of CI has no Nix.

secp256k1-haskell 3.1.2, which haskoin-core needs, is not on Hackage yet,
so both sides take it by the commit of its repository. At its release, the
entry of `stack.yaml` becomes `secp256k1-haskell-3.1.2`, the flake input
becomes `hackage "secp256k1-haskell" "3.1.2"` with the hash of its archive
(still given nixpkgs' C library, "The flake"), and it leaves `GIT_INPUTS`. The
same holds for haskoin-core 4.0.0, warpy and warpy-server at theirs.
