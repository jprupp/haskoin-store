# How haskoin-store is tested

This page is for a developer who changes the store and wants to know which test to run, when, and what it proves. It
lists every way this repository is tested, from one spec while editing to the virtual machines run before a release.
[coverage.md](coverage.md) says which spec holds which behaviour.

## In short

**Between releases**, before each push to `master`, run one pass of the suite and the documentation check, and nothing
more:

```sh
haskell-dev test
haskell-dev docs
```

**At the code freeze before a release**, run the deep suite: the release build with Stack and
`scripts/release-tests` (tiers 3 and 8). Nothing of it runs between releases: no Stack tests, and no
`nix build` of the store (its check phase runs the whole suite again, slowly).

Every tier, with its command and when it runs, is in the table [below](#every-tier-fastest-first). GitHub's CI runs
one job: the whole suite on Ubuntu 26.04 with the C libraries that Ubuntu packages.

## Words used here

| Word | What it means here |
| --- | --- |
| **the suite** | The test program of the package, `spec`: hspec examples in `test/`. Most start Bitcoin Core, Bitcoin Cash Node or Valkey in containers. |
| **a spec** | One module of the suite, such as `Haskoin.Store.Fleet.RedisSpec`. Its tests are grouped by `describe`. |
| **a share** | The part of the suite that one process runs: a spec module, or one group of a slow one. `haskell-dev` runs `test-jobs` processes at once (`haskell-dev.toml`, never more than the machine has processors), each taking the next share when it ends its last. |
| **Valkey**, **Redis** | Redis is a database kept in memory, which the stores of a fleet share. Valkey is a free fork of it, the one that the tests and the pod run. |
| **regtest** | A private test network of Bitcoin, where a test mines blocks at will. Every test against a node runs on regtest. |
| **the pod**, **the fleet** | The pod is the Podman pod that runs a store, its node and Valkey under systemd. A fleet is several stores sharing one Redis ([fleet.md](fleet.md)). |
| **the development build** | The build of `haskell-dev build` and `haskell-dev test`: Cabal in the Nix development shell, without optimisation. |
| **the release build** | The build that is released, with optimisation: `stack build`, and `haskell-dev test --stack --release` in `.stack-work-release`. |
| **the test programs** | Bitcoin Core, Bitcoin Cash Node, Valkey and the test tools (openssl, curl and coreutils): the flake's `legacyPackages.SYSTEM.test-programs`. On Podman the tests run them in containers of `docker.io/nixos/nix`, fetched into testbed's Nix volume the first time; they build nothing. |
| **the gate** | What the maintainer runs before each push to `master` ([below](#4-the-gate-before-a-push)). |
| **virtual machine** | A whole computer that QEMU runs inside this one, with KVM. The release tests start each from the **cloud image** that the distribution publishes for servers: a disk with the system installed and nothing else. |
| **cloud-init** | The program of a cloud image that sets it up at its first boot, from a small disk that a script writes: here, the users and their ssh key. |
| **a block of the README** | One fenced block of shell commands, which a person types in a terminal. |

The Nix check has no shares: it runs the whole suite in one process.

## Every tier, fastest first

| Tier | Command | Needs | When |
| --- | --- | --- | --- |
| [1. One spec](#1-one-spec-or-a-few) | `haskell-dev test WORD` | Nix, jprupp/tools; Podman for the specs that run containers | while editing |
| [2. The suite, development build](#2-the-whole-suite-on-the-development-build) | `haskell-dev test` | the same | before a commit |
| [3. The suite, release build](#3-the-whole-suite-on-the-release-build) | `haskell-dev test --stack --release` | Stack, and the same | at the code freeze of a release |
| [4. The gate](#4-the-gate-before-a-push) | `haskell-dev test` once, and `haskell-dev docs` | the same | before each push to `master` |
| [5. GitHub CI](#5-github-ci) | runs by itself | nothing on your machine | each push to a pull request, and to `master` |
| [6. `ci-local`](#6-the-ci-job-on-your-own-computer-ci-local) | `ci-local --vm --job os ...` | QEMU with KVM | to see CI's verdict before a pull request |
| [7. The suite built by Nix](#7-the-suite-built-by-nix) | `nix build '.?submodules=1#haskoin-store'` | Nix with flakes | to test a commit without Stack |
| [The model checker of the mirror](#the-model-checker-of-the-mirror) | `scripts/check-mirror.sh` | GHC 9.12.4 | after a change to the mirror |
| [Coverage](#coverage) | `scripts/coverage.sh` | as tier 2 | to see which lines the tests run |
| [8. The release tests](#8-the-tests-before-a-release) | `scripts/release-tests all` | QEMU with KVM, Podman, Nix | at the code freeze of a release |
| [The benchmarks](#the-benchmarks) | `scripts/bench-web.sh`, `stack bench` | Stack; wrk and a Redis for the web | at a release, and to time a change |

## 1. One spec or a few

```sh
haskell-dev test Fleet.Redis         # the specs with Fleet.Redis in their module name
haskell-dev test Fleet.Redis Web     # the specs of several modules
haskell-dev test --match "/Haskoin.Store.Integration/Regtest Bitcoin Core/"
                                     # one path, in one process
haskell-dev test --seed 12345        # the same random cases again
```

`haskell-dev` is a script of [jprupp/tools](https://github.com/jprupp/tools), which [development.md](development.md)
says how to put on the `PATH`. By the `builder = "nix"` of `haskell-dev.toml` it builds with Cabal in the development
shell of the flake. `test` builds the development build first, then runs each spec whose module name holds a word
given, in processes of its own. `--match` takes a path of `describe` names between slashes, and runs it in one process
with hspec's usual output.

**What it proves:** the tests you named pass on the development build. Nothing about the rest of the suite, nor about
the code with optimisation, which is what users run.

**Needs:** Nix with flakes, jprupp/tools on the `PATH`, and rootless Podman for the specs that start a node or
Valkey; without it, those tests fail, never skip.

To time the examples of one spec, run the built test program itself with `--match "/Haskoin.Store.Web.Paging/"
--times`. `--qc-max-success 1000` given to that program, not to `haskell-dev`, tries more random cases of each
property once; the suite tries ten (the default, in `test/Main.hs`).

## 2. The whole suite on the development build

```sh
haskell-dev test
haskell-dev test --jobs 4            # fewer processes, to save memory
```

It builds the development build, then runs every spec in 12 processes at once. The specs that take longest are named
in `slow-specs` of `haskell-dev.toml`: each of their groups is a share of its own, so that the processes share the
work evenly. At the end it prints the failures, the count of examples, the seconds of the run and the longest share.

**What it proves:** the whole suite passes on the development build: against real Bitcoin Core, Bitcoin Cash Node and
Valkey in containers of [testbed](https://github.com/jprupp/testbed), reached through Unix sockets, never a
node or a port of the machine. It does not prove that the code with optimisation passes (tier 3), nor that the store
runs in a virtual machine (tier 8).

**Needs:** as tier 1. `--jobs N` runs fewer processes, to save memory.

## 3. The whole suite on the release build

```sh
haskell-dev test --stack --release
```

The same suite, the same processes, on the build that is released: with Stack and optimisation, in its own work
folder, `.stack-work-release`, so the development build stays as it is. A fault can show only with optimisation, and
timings in tests are those of real use. This is part of the deep suite that runs at the code freeze of a release (tier
8), not of the checks between releases.

**What it proves:** the code as users run it passes the whole suite on this machine's libraries and Podman. Not
Ubuntu's libraries (tier 5), nor a virtual machine (tier 8). The build from source with Stack is tried once, by CI on
Ubuntu (tier 5); no virtual machine of tier 8 builds with Stack.

Do not run `stack build` or `stack test` in the same checkout as `haskell-dev`: with no source changed, Stack keeps
the objects of the other flags ([development.md](development.md)). CI does not run `stack test`: it builds with
`stack build --test --no-run-tests` and runs the built suite with `haskell-dev test --no-build` (tier 5).

## 4. The gate before a push

Between releases, before each push to `master`, the maintainer runs, in this order:

| Step | Command | What it proves |
| --- | --- | --- |
| The suite | `haskell-dev test`, once, in the Nix development shell | tier 2 |
| The documentation | `haskell-dev docs` | Haddock builds without broken markup, and the check of comments reports nothing |

No Stack tests and no `nix build` of the store (its check phase runs the whole suite again) are part of it. A change
to the flake or to the pins may add:

| Step | Command | What it proves |
| --- | --- | --- |
| Long lines | `check-long-lines BASE 120` (jprupp/tools) | no added line of 120 columns or more |
| The pins | `scripts/check-nix-pins`, in jprupp/haskoin | the flake builds the packages of others as Stack does or says where not, and has the programs in the versions that the tests expect (`release` of `Haskoin.Store.Services`) ([nix.md](nix.md), "Pins in two places") |
| The flake | `nix flake check --no-build '.?submodules=1'`, in jprupp/haskoin | every output of the flake evaluates |

**What it proves:** that a push is sound, nearly: CI uses Ubuntu's libraries and a 4-processor machine, where a test
that depends on timing can behave otherwise. Nothing of a virtual machine.

## 5. GitHub CI

`.github/workflows/ci.yml` calls the shared workflow of jprupp/tools, `haskell-stack.yml`. It runs one job, on each
pull request, each push to `master` and on demand, on Ubuntu 26.04 with the C libraries that Ubuntu packages, by the
owner's decision: no Nix, no pod, no install is to be added to it. In order:

1. A clone of [jprupp/haskoin](https://github.com/jprupp/haskoin), which has the `stack.yaml`, with the newest
   `master` of every package and this commit of the store in place of its own.
2. The libraries of Ubuntu: `libsecp256k1-dev pkg-config zlib1g-dev`.
3. Stack's cache restored (below).
4. The dependencies, the package with its suite, and the Haddock documentation, built with Stack, each a step of its
   own.
5. The suite: `haskell-dev test --no-build`, one process for each of the runner's 4 processors.
6. `haskell-dev docs`: Haddock again, in a work folder of its own (`.stack-work-docs`), then the check of comments. It
   builds the store's documentation from nothing each time, since the cache does not hold that folder.

The cache holds `~/.stack` and `.stack-work`, by a key of the release of Ubuntu and the hashes of `stack.yaml`,
`stack.yaml.lock` and `package.yaml`. When the key matches, the dependencies are built already and only the changed
modules compile. When it does not, the nearest older cache of the same Ubuntu is restored, and what changed is built
again.

**What it proves:** the whole suite passes on a fresh Ubuntu 26.04 against the libraries that Ubuntu packages, on a
small machine, and the documentation builds. Not another system, not a virtual machine, not the pod.

## 6. The CI job on your own computer: ci-local

`ci-local` of [jprupp/tools](https://github.com/jprupp/tools) runs the jobs of the shared workflow on this machine, by
the same commands (`stack-ci`), to see a branch pass or fail as CI would before any pull request exists. With `--vm`
it runs them in a virtual machine of Ubuntu 26.04 made from Ubuntu's cloud image, the closer replica of GitHub's
runner; without it, in a rootless Podman container, where the tests run Podman inside Podman.

```sh
ci-local --vm --job os --apt "libsecp256k1-dev pkg-config zlib1g-dev" \
  --docs ~/Source/haskoin/repos/haskoin-store
```

Its README, in jprupp/tools, gives every option. One machine is kept for each kind of job, so its caches stay between
runs, in `~/.cache/ci-local`, with the logs; a lock lets one run at a time.

**What it proves:** what tier 5 proves, before a push. It runs on this machine's processor, and a GitHub runner has
more programs installed than the workflow names.

## 7. The suite built by Nix

```sh
nix build '.?submodules=1#haskoin-store'     # builds the store; its check phase runs the whole suite
```

Run it at the top of a clone of [jprupp/haskoin](https://github.com/jprupp/haskoin), whose flake builds the store
([nix.md](nix.md)). It builds the test program from the flake, with the same package set and flags as the
store it ships, and runs it in the check phase of the build, in one process: the examples run side
by side (hspec's `--jobs`), the groups that share a node or a Redis one example at a time. No Stack. This is the slow
way, so it is not part of the gate between releases. [nix.md](nix.md) says what it
builds and how it differs from `haskell-dev test`: nixpkgs' hspec and QuickCheck, so a seed gives other random
cases, and only the files that git tracks.

**What it proves:** the suite passes on the build of Nix. Not the build of Stack, which CI and Hackage use.

On x86-64 the flake also has the 16 checks of its `nix/store/pod-checks.nix`, each
`nix build '.?submodules=1#checks.x86_64-linux.NAME'`: of the pod ([pod.md](pod.md)), the packages
([packages.md](packages.md)) and the native installer ([installing.md](installing.md)). Only `image-contents` needs
the store and the image built; the others are quick without them:

- `quadlet-generated`: the files of `quadlet/`, `packaging/quadlet/`, `coreos/` and `microos/` are those
  that `nix/store/quadlet.nix` writes from `packaging/networks` (`scripts/generate-quadlet` writes them again).
- `native-generated`: the files of `native/` are those that `nix/store/native.nix` writes (the same script writes them
  again).
- `packages-quadlet-dryrun`: Podman's Quadlet generator reads the units of the distribution packages, laid out as
  the packages and the administrator's drop-ins install them.
- `quadlet-dryrun`: Podman's Quadlet generator, from the flake's Podman, reads every network's files, for a user
  and for the machine, with no error or warning, and every `Pod=` and `Volume=` resolves.
- `quadlet-tarballs`: each release tarball unpacks to one folder `haskoin-store-quadlet-NET/` holding exactly the
  files of `quadlet/NET/`.
- `image-contents`: in the image, each program answers `--version`, each network's settings are there, and uid
  1001 owns the data folders.
- `packaging-refresh`: `packaging/refresh.d/test` runs `refresh` and the package scripts against stubs of
  `systemctl`, `podman` and `dpkg-query`, as dpkg and RPM run them.
- `packaging-shellcheck`: the scripts of `packaging/`, and every package script as rendered, pass shellcheck, with
  no line of 120 characters or more.
- `install-pod-shellcheck`: `scripts/install-pod` and its tests pass shellcheck, with no line of 120 characters
  or more.
- `install-pod-stubs`: `scripts/install-pod.d/test` runs the installer against stubs of `podman`, `systemctl`,
  `sudo`, `curl` and the like (`scripts/install-pod.d/stubs/`), which record their calls and change only a
  temporary folder: both modes, an RPC user, a fleet, a run again, `--remove`, each check of the machine,
  `--dry-run`, Podman 5 and 6, the script piped and cut short, and that no password reaches the output; and
  the package path (`docs/packages.md`) against stubs of `apt-get`, `dnf`, `dpkg-query` and `rpm`: each target
  and not-target, `--pre-release`, no release yet, Fedora CoreOS and other image-based systems.
  Anyone can run it: `scripts/install-pod.d/test scripts/install-pod quadlet packaging/networks packaging/quadlet`.
- `install-native-shellcheck`: `scripts/install-native` and its tests pass shellcheck, with no line of 120
  characters or more.
- `install-native-stubs`: `scripts/install-native.d/test` runs the native installer against stubs of `nix`,
  `systemctl`, `useradd`, `semanage`, `restorecon`, `curl` and the package managers.
- `install-pod-targets`: the targets and signing key in `scripts/install-pod` are those of `packaging/targets`
  (Debian sid left out) and `packaging/haskoin-store.asc`.
- `coreos-butane`: `butane --strict` takes each Fedora CoreOS example in `coreos/` with no warning, and the
  files of its Ignition result are, by path and bytes, those the installer writes on CoreOS in that test.
- `microos-combustion`: each openSUSE MicroOS script in `microos/` passes `bash -n` and `shellcheck`, and the
  files its here-documents write are, by path and bytes, those the installer writes on CoreOS in that test.
- `install-pod-quadlet`: Podman's Quadlet generator reads the folders that test wrote, for a user and for the
  machine, with no error or warning, and the node's service carries the drop-in's `-rpcauth=` unchanged.

The suite's `Haskoin.Store.QuadletSpec` checks the same files against the networks table (ports, names, image,
updates), and `Haskoin.Store.PrepareSpec` that the store tells systemd it is ready once it has accepted its database,
before it builds one.

**Needs:** Nix with flakes on.

`haskell-dev test --nix` (and `docs --nix`) is the loop of work on the same kind of build: the store at `-O0` against
the libraries of the shipped store, run from the checkout as under Stack ([nix.md](nix.md), "haskell-dev with Nix",
with its times beside Stack's).

## The model checker of the mirror

```sh
scripts/check-mirror.sh           # every small world
scripts/check-mirror.sh longer    # the larger worlds
```

The mirror keeps the shared mempool equal to the node's ([mempool-mirror.md](mempool-mirror.md)). This program goes
through every state of small worlds of the mirror and its model, built with GHC alone, without the store. The suite
runs the same small worlds (`Haskoin.Store.MirrorSpec`); the larger ones only run here, and in the release tests
(`mirror-model`).

**What it proves:** in every state of each world, the mirror keeps what [mempool-mirror.md](mempool-mirror.md)
promises ("checked"). Only for worlds of that size.

## Coverage

```sh
scripts/coverage.sh            # build, run every test, report
scripts/coverage.sh --report   # the report again, from the last run
```

It builds the store with coverage in its own work folder, `.stack-work/coverage-build`, runs the whole suite, and
prints the share of each module that the tests ran. [coverage.md](coverage.md), "How to measure the tests", says more.

## 8. The tests before a release

GitHub's CI runs the suite only. A release is also tried in virtual machines of its own. `scripts/release-tests` is
the one script for what a developer runs on his own machine at the code freeze of a release. It is the deep suite:
run it only then, never between releases. It holds, among others, a test of the NixOS module of the flake in a machine
of NixOS, and the Podman pod in virtual machines:

- `shuffled-listings`: the specs that use folders, without those that need containers, once for each of 40 orders in
  which a folder is listed. A file system may list a folder in any order, and each has its own: a test, or code, that
  relies on one passes on one machine and fails on another. A small C library, loaded into the test program only, sorts
  each listing by a hash of the order's number and the names; order 0 gives folders before files. A failure names its
  order, which is the same in every run. `--orders N` runs more or fewer.
- `pod-vm ubuntu`: btcreg and bchreg for one user (rootless) on Ubuntu 26.04, from the image and tarballs of the
  checkout: installed by `podman quadlet install`, healthy at 101 blocks, P2P and HTTP over IPv4 and IPv6, back
  after a reboot with lingering, `podman auto-update` to a second image,
  `podman quadlet rm` leaving the volumes.
- `pod-vm fedora`: the same for the machine (rootful) on Fedora, SELinux enforcing, no denial.
- `pod-install-vm ubuntu`: `scripts/install-pod`, the one-liner, fetched with curl from GitHub (`--ref`,
  default master, or `--url`) and the image pulled from ghcr.io with no login, so both must be pushed and the
  package public. btcreg for one user on Ubuntu (answers typed on a terminal): healthy at 101, the node's RPC
  answers, the passwords in no output, a run again restarts nothing, `--remove` keeps the volumes, and the move to
  the machine's Valkey and back. The system mode on Fedora is the package path now, tried by `package-vm`; the
  Quadlet path in system mode, under SELinux, is tried by `coreos-vm`.
- `package-vm TARGET`: the packages of [packages.md](packages.md) from a repository served by the host and signed
  with a throwaway key. `btcreg` by the recipe of the documents and `bchreg` by the script's system mode: healthy
  at 101 blocks, back after a reboot, an upgrade to a second version, an outside Valkey and node with the drop-ins
  of packages.md, `--remove` keeping the volumes, and on Debian and Ubuntu a purge that deletes exactly the volumes
  of the package. SELinux enforcing on Fedora, no denial. The freeze runs every target.
- `coreos-vm`: Fedora CoreOS (stable stream) booted by Ignition from `coreos/haskoin-btcreg.bu`: the pod runs with
  no command typed, the script takes over (system mode, no package manager, no layered package), a reboot, and
  `--remove` keeping the volumes. SELinux enforcing, no denial.
- `pod-valkey-vm`: two stores of btcreg on the machine's Valkey, given it as `install-pod --outside` gives it
  ([installing.md](installing.md#an-outside-valkey-or-node), [fleet.md](fleet.md#the-stores)).
- `nix-probe-vm`: a probe, not in `all`: the latest Fedora with SELinux enforcing and no `semanage` rule, its
  packages of Nix, the store, bitcoind and Valkey built as root with `nix build --profile`, the three units of the Nix
  recipe unchanged on btcreg, healthy at height 101, `ausearch -m avc` empty. On failure it names the step and
  prints every denial with what `audit2allow` would add; the answer decides whether `install-native` adds rules.
- `native-vm fedora|ubuntu|debian --nix|--store`: `scripts/install-native` as [installing.md](installing.md) gives it,
  in a fresh machine, on btcreg: healthy at 101 blocks, a reboot, the script again (unchanged), `--remove`; Fedora:
  no AVC. The script and the flake come from this checkout (`--version local`). `--nix` fails if Nix compiled the
  store or the node instead of downloading them signed from the binary cache (`--allow-compile` makes that a note;
  the cache has a commit only once it is published, [nix.md](nix.md)). `--store` installs a binary that Stack built on
  this computer (`--binary DIR` to give one).
- `outside-vm fedora`: the setup recipe of an outside Valkey and node ([fleet.md](fleet.md)) typed as written on
  Fedora 45; `install-pod --outside` for btcreg (node and Valkey) and bchreg (the Valkey), the node's new block
  files read after the store started, `--no-outside`, `--remove`. It prints which address `host.containers.internal`
  gives, in the pod of the machine and of a user. The Quadlet path needs a pushed commit and is not run.


1. `scripts/release-tests list` names every test and what it proves.
2. `scripts/release-tests all` runs every test that passes or fails by itself, one after the other; `all --list` names
   them, one a line, as each is typed alone.
3. Each test runs alone too: `scripts/release-tests NAME`.
4. The benchmarks are in the list too, but a person reads their figures: they are not part of `all`.
5. The script exits 0 only if every test that it ran passed.

**Needs:** Python 3, QEMU with KVM (`qemu-system-x86_64`, `qemu-img`, a usable `/dev/kvm`), `genisoimage`, ssh,
`ssh-keygen`, curl, tar and git; for `pins`, Stack and Nix with flakes; for `shuffled-listings`, haskell-dev and Nix
with flakes; for the pod tests, Nix. Nothing is installed on the host, and nothing runs there as root. The cloud
images are kept between runs in `~/.cache/haskoin-release-tests/images` (or the folder of `--cache`). A run's folder
is deleted at its end, unless `--keep`. The virtual machines run one at a time.

### The fast checks of the packages

A change to the packages ([packages.md](packages.md)), the install script or the Butane examples has fast checks of
its own. None builds the store, and none belongs to the deep suite:

- Flake checks, each `nix build '.?submodules=1#checks.x86_64-linux.NAME'`: `quadlet-generated` (the generated files
  are what `nix/store/quadlet.nix` writes), `packages-quadlet-dryrun` (Quadlet reads the packaged units),
  `packaging-refresh` and `packaging-shellcheck` (the package scripts, against stubs), `install-pod-stubs`,
  `install-pod-targets` and `install-pod-shellcheck` (the install script), and `coreos-butane` (the Butane examples).
- `packaging/check`, long, so run it as a job (`job run packaging-check -- packaging/check`, `job` of jprupp/tools):
  it builds the packages in containers with a stand-in image and tests `packages-build`, `packages-repo`,
  `packages-publish`, `packages-hooks` and, for each of the seven targets, `packages-install` (the repository added as
  the recipe says, install, upgrade, removal, purge). Throwaway keys only. At a release, the hook before the tag runs
  all of these but `packages-install`, which is for the freeze.

### What is not covered

- **The main networks and the testnets.** Only the two regtests run: a real chain takes days to download.
- **[fleet.md](fleet.md) as a whole**: its NFS and its balancer, a fleet of more than one machine; firewalls.
- **The image from ghcr.io** and the auto-update from the registry: the pod tests load the checkout's image, and
  update from images made in the machine.
- **Another processor than x86-64.** The flake's outputs and the NixOS module allow ARM (aarch64), untested: no test
  builds or runs anything there ([nix.md](nix.md), "Processors").


## The benchmarks

The benchmarks measure; they do not pass or fail. A person compares their figures with those of the last release.

```sh
scripts/bench-web.sh 1000 10s 8                    # the web API under wrk
stack bench haskoin-store:bench:haskoin-store-bench \
  --ba 'import +RTS -N4 -A64m'                     # the import of full blocks
```

- `scripts/bench-web.sh` starts the benchmark server (`bench/Main.hs`) on a made-up regtest chain, then runs wrk
  against a list of endpoints. It needs wrk and `REDIS_URL` ([development.md](development.md)).
- `haskoin-store-bench NAME` runs one of the benchmarks that need no server (`import` above; the module header of
  `bench/Main.hs` lists them all).

Both run on the release build, `stack bench`: never time the store with `haskell-dev`, which builds without
optimisation. `scripts/release-tests list` says how long they take.
