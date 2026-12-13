# How haskoin-store is tested

Every way that this repository is tested is on this page, from the
quickest check while editing to the virtual machines run before a
release. For each, it says what it proves and what it does not, the
command, what the machine needs, how long it takes, and when to run it.
Which behaviour is tested by which spec is another question, answered by
[coverage.md](coverage.md).

## In short

1. While editing, run the specs of the code you change:
   `haskell-dev test WORD`. Seconds, once the build is there.
2. Before a commit, run the whole suite: `haskell-dev test`, about a
   minute and a half warm; `haskell-dev test --release`, about one
   minute.
3. Before every push, the maintainer runs the gate: the whole suite once
   on the release build, the build of the documentation, and four checks
   of seconds each. About three minutes warm.
4. GitHub's CI runs one job: the whole suite on Ubuntu 26.04, with the C
   libraries that Ubuntu packages. Nothing else runs there.
   `ci-local` runs the same job in a virtual machine on your own
   computer.
5. `nix run .#test` builds the suite with Nix and runs it: the same tests,
   from another build.
6. Before a release, `scripts/release-tests` installs the store in fresh
   virtual machines, as the README tells a user to, and runs the pod, the
   packages and the fleet for real. Hours, one machine after another.

## Words used here

| Word | What it means here |
| --- | --- |
| **the suite** | The test program of the package, `spec`: over 1,500 examples of hspec, in `test/`. Most of them start Bitcoin Core, Bitcoin Cash Node or Valkey in containers. |
| **a spec** | One module of the suite, such as `Haskoin.Store.Fleet.RedisSpec`. Its tests are grouped by `describe`. |
| **a share** | The part of the suite that one process runs: a spec module, or one group of a slow one. `haskell-dev` runs 12 processes at once (`test-jobs` in `haskell-dev.toml`, never more than the machine has processors), each taking the next share when it ends its last. |
| **Valkey**, **Redis** | Redis is a database kept in memory, which the stores of a fleet share. Valkey is a free fork of it, the one that the tests and the pod run. |
| **regtest** | A private test network of Bitcoin, where a test mines blocks at will. Every test against a node runs on regtest. |
| **the pod**, **the fleet** | The pod is the Podman pod that runs a store, its node and Valkey under systemd ([containers.md](containers.md)). A fleet is several stores sharing one Redis ([fleet.md](fleet.md)). |
| **the development build** | The build of `haskell-dev build` and `haskell-dev test`: Cabal in the Nix development shell, without optimisation, so it compiles fast. |
| **the release build** | The build that is released, with optimisation: `stack build`, and `haskell-dev test --stack --release` in `.stack-work-release`. Slower to compile, faster to run. |
| **the test programs** | Bitcoin Core, Bitcoin Cash Node, Valkey and the test tools (openssl, curl and coreutils): the flake's `legacyPackages.SYSTEM.test-programs`. On Podman the tests run them in containers of `docker.io/nixos/nix`, fetched into podman-test's Nix volume the first time; they build nothing. |
| **the gate** | What the maintainer runs before each push to `master` ([below](#4-the-gate-before-a-push)): one pass of the suite and the documentation. |
| **virtual machine** | A whole computer that QEMU runs inside this one, with KVM. The release tests start each from the **cloud image** that the distribution publishes for servers: a disk with the system installed and nothing else. |
| **cloud-init** | The program of a cloud image that sets it up at its first boot, from a small disk that a script writes: here, the users and their ssh key. |
| **a block of the README** | One fenced block of shell commands, which a person types in a terminal. |

### Cold and warm

How long a test takes depends mostly on what is already built. The
figures below name the state they were measured in:

- **Cold**: the machine has never built this repository. No GHC, no
  compiled Haskell library, no test image, nothing of the store in the
  Nix store, no downloaded cloud image. Everything is downloaded and
  compiled first.
- **Warm**: everything has been built once. Only the modules of this
  repository that changed are compiled again, and the test images are
  there.
- **Fresh checkout**: a middle state that is common. The Haskell
  libraries are compiled, in `~/.stack`, which every checkout shares,
  but this checkout has never been built, so all of the store's own
  modules compile. A new git worktree is in this state.

Some tiers have a middle state of their own, named in their section: a
binary cache that holds the dependencies, or test images that are
missing.

### The machines of the figures

Every figure is a measurement, with its date. Where none was taken, the
page says "not measured" and gives the nearest figure that was.

| Name | What it is |
| --- | --- |
| **the workstation** | The maintainer's computer: 12 cores (24 threads), 31 GB of memory, Fedora 45, Podman 6.2.1. |
| **GitHub's runner** | The machine of a GitHub Actions job, `ubuntu-26.04`: 4 processors. |
| **a VM of `ci-local`** | A virtual machine of Ubuntu 26.04 on the workstation, with 4 or 8 processors. |
| **a VM of the release tests** | A virtual machine on the workstation: 8 processors and 10 GB by default; each section says where a run used less. |

A run on the workstation takes up to twice as long when other work runs
beside it: compare two runs only back to back.

## Every tier, fastest first

| Tier | Command | Needs | When |
| --- | --- | --- | --- |
| [1. One spec](#1-one-spec-or-a-few) | `haskell-dev test WORD` | Nix, jprupp/tools; Podman for the specs that run containers | while editing |
| [2. The suite, development build](#2-the-whole-suite-on-the-development-build) | `haskell-dev test` | the same | before a commit |
| [3. The suite, release build](#3-the-whole-suite-on-the-release-build) | `haskell-dev test --stack --release` | Stack, and the same | at the code freeze of a release |
| [4. The gate](#4-the-gate-before-a-push) | `haskell-dev test` once, and `haskell-dev docs` | the same | before each push to `master` |
| [5. GitHub CI](#5-github-ci) | runs by itself | nothing on your machine | each push to a pull request, and to `master` |
| [6. `ci-local`](#6-the-ci-job-on-your-own-computer-ci-local) | `ci-local --vm --job os ...` | QEMU with KVM | to see CI's verdict before a pull request |
| [7. The suite built by Nix](#7-the-suite-built-by-nix) | `nix run .#test` | Nix with flakes, rootless Podman | to test a commit without Stack |
| [The model checker of the mirror](#the-model-checker-of-the-mirror) | `scripts/check-mirror.sh` | GHC 9.12.4 | after a change to the mirror |
| [Coverage](#coverage) | `scripts/coverage.sh` | as tier 2 | to see which lines the tests run |
| [8. The release tests](#8-the-tests-before-a-release) | `scripts/release-tests all` | QEMU with KVM, Podman, Nix | before a release |
| [The benchmarks](#the-benchmarks) | `scripts/bench-web.sh`, `stack bench` | Stack; wrk and a Redis for the web | before a release, and to time a change |

## 1. One spec or a few

```sh
haskell-dev test Fleet.Redis         # the specs with Fleet.Redis in their module name
haskell-dev test Fleet.Redis Web     # the specs of several modules
haskell-dev test --match "/Haskoin.Store.Integration/Regtest Bitcoin Core/"
                                     # one path, in one process
haskell-dev test --seed 12345        # the same random cases again
```

`haskell-dev` is a script of [jprupp/tools](https://github.com/jprupp/tools),
which the README's "Development" says how to put on the `PATH`. By the
`builder = "nix"` of `haskell-dev.toml` it builds with Cabal in the
development shell of the flake. `test` builds the development build
first, then runs each spec whose module name holds a word given, in
processes of its own. `--match` takes a path of `describe` names between
slashes, and runs it in one process with hspec's usual output.

**What it proves:** the tests you named pass on the development build.
Nothing about the rest of the suite, nor about the code with
optimisation, which is what users run.

**Needs:** Nix with flakes, jprupp/tools on the `PATH`, and rootless
Podman for the specs that start a node or Valkey; without Podman, those
tests fail, never skip.

To time the examples of one spec, run the built test program itself with
`--match "/Haskoin.Store.Paging/" --times`. `--qc-max-success 1000` given
to that program, not to `haskell-dev`, tries more random cases of each
property once; the suite tries ten (the default, in `test/Main.hs`).

## 2. The whole suite on the development build

```sh
haskell-dev test
haskell-dev test --jobs 4            # fewer processes, to save memory
```

It builds the development build, then runs every spec in 12 processes at
once. The specs that take longest are named in `slow-specs` of
`haskell-dev.toml`: each of their groups is a share of its own, so that
the processes share the work evenly. At the end it prints the failures,
the count of examples, the seconds of the run and the longest share.

**What it proves:** the whole suite passes on the development build:
against real Bitcoin Core, Bitcoin Cash Node and Valkey in containers
of [podman-test](https://github.com/jprupp/podman-test), reached through
Unix sockets, never a node or a port of the machine. It does not prove
that the code with optimisation passes (tier 3), nor that the store
installs anywhere (tier 8).

**Needs:** as tier 1. Twelve processes with their containers use about
1.2 GB of memory more than a run in one process.

The first run of the Podman back end on a machine also fetches the
programs of the flake (the nodes, Valkey, openssl, curl and coreutils)
into podman-test's Nix volume, and pulls its base image
`docker.io/nixos/nix`; the tests build nothing.

## 3. The whole suite on the release build

```sh
haskell-dev test --stack --release
```

The same suite, the same processes, on the build that is released: with
Stack and optimisation, in its own work folder, `.stack-work-release`,
so the development build stays as it is. A fault can show only with
optimisation, and timings in tests are those of real use. This is part
of the deep suite that runs at the code freeze of a release (tier 8),
not of the checks between releases.

**What it proves:** the code as users run it passes the whole suite on
this machine's libraries and Podman. Not Ubuntu's libraries (tier 5),
nor an install (tier 8).

Do not run `stack build` or `stack test` in the same checkout as
`haskell-dev`: with no source changed, Stack keeps the objects of the
other flags (the README's "Development" says more). CI does not run
`stack test`: it builds with `stack build --test --no-run-tests` and runs
the built suite with `haskell-dev test --no-build` (tier 5).

## 4. The gate before a push

Between releases, before each push to `master`, the maintainer runs, in
this order:

| Step | Command | What it proves |
| --- | --- | --- |
| The suite | `haskell-dev test`, once, in the Nix development shell | tier 2 |
| The documentation | `haskell-dev docs` | Haddock builds without broken markup, and the check of comments reports nothing |

No Stack or Cabal tests and no `nix build` or `nix flake check` that
builds (their `doCheck` runs the slow suite) are part of it. A change to
the flake or to the pins may add:

| Step | Command | What it proves |
| --- | --- | --- |
| Long lines | `check-long-lines BASE 120` (jprupp/tools) | no added line of 120 columns or more |
| The pins | `scripts/check-nix-pins` | the flake pins the same libraries, Hackage versions and nodes as Stack, and the versions that the tests expect (`release` of `Haskoin.Store.Services`) ([nix.md](nix.md), "Pins in two places") |
| The flake | `nix flake check --no-build` | every output of the flake evaluates |
| The website hook | `release.d/website/test` | the hook of a release that updates the public page works end to end, against a repository, a web server and an agent of its own ([release.d](../release.d/README.md)) |

**What it proves:** that a push is sound, nearly: CI uses Ubuntu's
libraries and a 4-processor machine, where a test that depends on timing
can behave otherwise. Nothing of an install.

## 5. GitHub CI

`.github/workflows/ci.yml` calls the shared workflow of jprupp/tools,
`haskell-stack.yml`. It runs one job, on each pull request, each push to
`master` and on demand, on Ubuntu 26.04 with the C libraries that Ubuntu
packages, by the owner's decision: no Nix, no pod, no install is to be
added to it. In order:

1. `check-stack-paths`: `stack.yaml` names no folder outside the
   repository.
2. The libraries of Ubuntu: `librocksdb-dev libsecp256k1-dev pkg-config
   zlib1g-dev`.
3. Stack's cache restored (below).
4. The dependencies, the package with its suite, and the Haddock
   documentation, built with Stack, each a step of its own.
5. The suite: `haskell-dev test --no-build`, one process for each of the
   runner's 4 processors.
6. `haskell-dev docs`: Haddock again, in a work folder of its own
   (`.stack-work-docs`), then the check of comments. It builds the
   store's documentation from nothing each time, since the cache does not
   hold that folder.

The cache holds `~/.stack` and `.stack-work`, by a key of the release of
Ubuntu and the hashes of `stack.yaml`, `stack.yaml.lock` and
`package.yaml`. When the key matches, the dependencies are built already
and only the changed modules compile. When it does not, the nearest
older cache of the same Ubuntu is restored, and what changed is built
again.

**What it proves:** the whole suite passes on a fresh Ubuntu 26.04
against the libraries that Ubuntu packages, on a small machine, and the
documentation builds. Not another system, not an install, not the pod.

## 6. The CI job on your own computer: ci-local

`ci-local` of [jprupp/tools](https://github.com/jprupp/tools) runs the
jobs of the shared workflow on this machine, by the same commands
(`stack-ci`), to see a branch pass or fail as CI would before any pull
request exists. With `--vm` it runs them in a virtual machine of Ubuntu
26.04 made from Ubuntu's cloud image, the closer replica of GitHub's
runner; without it, in a rootless Podman container, where the tests run
Podman inside Podman.

```sh
ci-local --vm --job os --apt "librocksdb-dev libsecp256k1-dev pkg-config zlib1g-dev" \
  --docs ~/Source/haskoin-store
```

Its README, in jprupp/tools, gives every option. One machine is kept for
each kind of job, so its caches stay between runs, in `~/.cache/ci-local`,
with the logs; a lock lets one run at a time.

**What it proves:** what tier 5 proves, before a push. It runs on this
machine's processor, and a GitHub runner has more programs installed
than the workflow names.

## 7. The suite built by Nix

```sh
nix run .#test                                      # from a checkout
nix run github:jprupp/haskoin-store/COMMIT#test     # any commit, no checkout
nix run .#test -- --jobs 6 --match "/Haskoin.Store.Wire/" --seed 42
```

Nix builds the test program from the flake, with the same package set
and flags as the store it ships, and runs it on the machine with its
rootless Podman, split into processes as `haskell-dev` does. No Stack,
no checkout. [nix.md](nix.md), "Running the tests", says what it builds
and how it differs from `haskell-dev test`: nixpkgs' hspec and
QuickCheck, so a seed gives other random cases, and only the files that
git tracks.

**What it proves:** the suite passes on the build of Nix, which is the
build of the pod's image. Not the build of Stack, which CI and Hackage
use.

**Needs:** Nix with flakes on, and rootless Podman on the `PATH`.

`haskell-dev test --nix` (and `docs --nix`) is the loop of work on the
same kind of build: the store at `-O0` against the libraries of the
shipped store, run from the checkout as under Stack ([nix.md](nix.md),
"haskell-dev with Nix", with its times beside Stack's).

## The model checker of the mirror

```sh
scripts/check-mirror.sh           # every small world
scripts/check-mirror.sh longer    # the larger worlds
```

The mirror keeps the shared mempool equal to the node's
([mempool-mirror.md](mempool-mirror.md)). This program goes through every
state of small worlds of the mirror and its model, built with GHC alone,
without the store. The suite runs the same small worlds
(`Haskoin.Store.MirrorSpec`); the larger ones only run here, and in the
release tests (`mirror-model`).

**What it proves:** in every state of each world, the mirror keeps what
[mempool-mirror.md](mempool-mirror.md) promises ("checked"). Only for
worlds of that size.

## Coverage

```sh
scripts/coverage.sh            # build, run every test, report
scripts/coverage.sh --report   # the report again, from the last run
```

It builds the store with coverage in its own work folder,
`.stack-work-cov`, runs the whole suite, and prints the share of each
module that the tests ran. [coverage.md](coverage.md), "How to measure
the tests", says more.

## 8. The tests before a release

GitHub's CI runs the suite only. A release still has to be installed, by
the README's commands, on real systems. `scripts/release-tests` is the
one script for what a developer runs on his own machine before a
release:

1. `scripts/release-tests list` names every test, what it proves and how
   long it takes.
2. `scripts/release-tests all` runs every test that passes or fails by
   itself, one after the other; `all --list` names them, one a line, as
   each is typed alone. A release runs each of them by itself, before its
   tag and after its builds, as the hook `before-tag/40-release-tests`
   ([release.d](../release.d/README.md)), and runs again only those that
   did not pass.
3. Each test runs alone too: `scripts/release-tests host-vm fedora`.
   Among them is `suite-vm` on the latest Fedora, Ubuntu LTS and regular
   Ubuntu: the whole suite with Stack. A release does not go ahead unless
   all three pass.
4. The benchmarks are in the list too, but a person reads their figures:
   they are not part of `all`.
5. The script exits 0 only if every test that it ran passed.

**Needs:** Python 3, QEMU with KVM (`qemu-system-x86_64`, `qemu-img`, a
usable `/dev/kvm`), `genisoimage`, ssh, `ssh-keygen`, curl, tar and git;
for `pins`, Stack and Nix with flakes; for the pod tests, Podman 5.4 or
later; for `repo-sign`, Podman and gpg (`gpgv`). Nothing is installed on
the host, and nothing runs there as root.
The cloud images are kept between runs in
`~/.cache/haskoin-release-tests/images` (or the folder of `--cache`): a
cold run downloads them first. A run's folder is deleted at its end,
unless `--keep`. The virtual machines run one at a time.

### The tests

| Test | What it proves |
| --- | --- |
| `pins` | The flake pins the same libraries and Hackage versions as `stack.yaml`, and the programs of the tests at the versions that the tests expect (`scripts/check-nix-pins`) |
| `mirror-model` | The larger worlds of the model checker of the mirror, which the suite leaves out (`scripts/check-mirror.sh longer`) |
| `host-vm ubuntu`, `fedora` | The README's installation on the host of that system ([below](#host-vm-the-installation-on-the-host)) |
| `suite-vm fedora`, `ubuntu`, `ubuntu-latest` | The whole suite with Stack (`haskell-dev test --release`), in a fresh machine of the latest Fedora, the latest Ubuntu LTS and the latest regular Ubuntu ([below](#suite-vm-the-suite-with-stack-on-the-latest-systems)) |
| `pod-user fedora`, `pod-system ubuntu` | The Podman pod for real, for one user or for the machine, in a fresh machine (also `debian`; [below](#pod-user-and-pod-system-the-pod)) |
| `fleet-pod` | The toy fleet of [examples/fleet-pod](../examples/fleet-pod/README.md) on regtest, on this machine ([below](#fleet-pod-the-toy-fleet)) |
| `fleet-vm` | [fleet.md](fleet.md), case 2: one node shared by two stores on two machines ([below](#fleet-vm-one-node-shared-by-two-machines)) |
| `pod-cache ubuntu` | A first install of the pod from a binary cache builds nothing that the cache holds; a cache that does not answer leaves the build to go on from source (also `fedora`, `debian`; [below](#pod-cache-the-binary-cache)) |
| `nix-services-vm ubuntu`, `fedora` | `nix/services` on a Linux that is not NixOS: Nix installed as [installing.md](installing.md) says, the services of bchreg from a binary cache of the host, a reboot, an upgrade, the store alone beside them, uninstall ([below](#nix-services-vm-the-services-on-another-linux)) |
| `pod-layouts` | Two layouts of the pod for the machine, in a fresh Ubuntu 26.04: bchreg with the machine's Valkey on 10.89.88.1, btcreg's store alone beside a plain node of the machine, a reboot ([below](#pod-layouts-the-pods-redis-and-store-layouts)) |
| `nixos-native` | The NixOS module of the flake: the store, its node and Valkey as services, in a machine of NixOS 26.11 ([below](#nixos-native-the-services-on-nixos)) |
| `nixos-pod` | The NixOS module of the pod, `nixosModules.pod`, in a machine of NixOS 26.11 ([below](#nixos-pod-the-pod-on-nixos)) |
| `repo-sign` | `packaging/repo` alone, on packages of a few bytes made in containers, with a throwaway key: the key refused without `--other-key`; a repository made of the packages of one target alone, without those of Fedora; the indexes and `install.sh` signed, each signature verified against the key's public half alone, refused after one byte of the script changed and by the published key; a script not stamped refused; a pod package with other bytes refused ([packaging.md](packaging.md), "Publishing the script") |
| `pod-package-vm ubuntu`, `debian`, `fedora` | The pod packages for real, through `containers/pod/setup`: install, reboot, upgrade, removal, a failed upgrade, uninstall ([below](#pod-package-vm-the-pod-packages)) |
| `pod-package-vm forky`, `sid`, `stonking` | The short test of the pod packages: install, `/health`, uninstall |
| `pod-package-vm fedora44` | `setup`'s direct way, on a release that no package is built for |
| `static` | Pending: the place of the test of the static binary |
| `bench-web`, `bench-import` | Measures, read by a person ([below](#the-benchmarks)) |

`all` runs every test of kind "run" (all but `static` and the
benchmarks); `scripts/release-tests list` says how long each takes.

### Options

`host-vm`, `pod-user`, `pod-system` and `pod-cache` (and `all`) take:

- `--keep`: keep the machine's disk (shut down) and the run's folder, to
  look at them.
- `--cache DIR`: where the cloud images and the run's folder are kept
  (default `~/.cache/haskoin-release-tests`, or `RELEASE_TESTS_CACHE`).
- `--cpus N` and `--memory G`: the machine's processors (default 8) and
  memory (default 10 GB; GHC needs several GB for the store at `-O2`).
- `--max-jobs N`, for the pod tests: the packages that Nix builds at
  once in the machine (default 2, as the installer). In 8 GB the pod's
  first build ran out of memory while it compiled both nodes at once:
  give `--max-jobs 1` there.

`nix-services-vm` takes `--keep`, `--cache`, `--cpus` (default 4) and
`--memory` (default 6 GB); nothing is compiled in its machine.
`nixos-pod` takes `--keep`, `--cache` and `--max-jobs`; its machine is
its own, 4 processors and 4 GB. The package tests use what
`packaging/build` left in its work folder (`--work`, default
`~/.cache/haskoin-packages` or `HASKOIN_PACKAGES_WORK`).

At a release, `--release X.Y.Z WORK`, before the test's name, gives the
package tests the release's own packages, which `release.d/packages/build`
left in its work folder `WORK`: `pod-package-vm` takes the release's pod
package and image as its revision 1. Nothing of them is built again, and
what is tested is what is published. The version must be `package.yaml`'s.
The other tests are the same with it.

### host-vm: the installation on the host

Each run starts from the cloud image of the system's current release,
checked against the checksum that the distribution publishes, and ends
with the machine's disk deleted. In the machine, the user `tester` is an
ordinary user with `sudo`, who types what the README says; the user
`checker` checks, as root through `sudo`. In order
(`scripts/release-tests.d/host_vm.py`):

1. **The page's blocks**, read from `docs/installing.md` itself: every block of
   the part "On the host: Ubuntu 26.04 or Fedora 45" that is marked for
   the system, by a line `<!-- host-vm: ubuntu -->`, `fedora` or `both`
   before it, which GitHub does not show. Each block runs as one script
   in a login shell of tester, stopping at its first failure, in the
   folder where the block before it ended, as in one terminal. They
   build the store with Stack, install Valkey, Bitcoin Core and its
   units, and then, by the note "Two nodes on one host", Bitcoin Cash
   Node and its units beside it.
2. **Both networks run**: the two nodes, the two stores and Valkey are
   active.
3. **Each store follows**: 101 blocks are mined on each node, and each
   store reaches its node's height with `/health` ok.
4. **A reboot**, with nobody logged in: every service comes back, and
   each store follows one block more.

The README's commands name the main networks, `btc` and `bch`; the test
runs them on regtest, as the README says to do for a test network:
`regtest=1` first in each `bitcoin.conf`, `[regtest]` in place of
`[main]`, and the networks `btcreg` and `bchreg`. The source is the
checkout's `HEAD`, copied into the machine with `git archive` where the
README clones it from GitHub. Nothing else of a command is changed. Two
settings are added to the system so that the commands run with no one at
the keyboard: the package managers answer yes by themselves, and on
Ubuntu cloud-init reads apt's package lists once, which a cloud image
ships empty and a machine in use has.

The machine has 8 processors and 10 GB of memory by default: the build of
the store at `-O2` needs several GB.

### suite-vm: the suite with Stack on the latest systems

The store keeps `stack.yaml`, and a developer on a current Fedora or Ubuntu
builds and tests it with Stack against the libraries that his system
packages. Before a release the whole suite therefore runs, with Stack, on
the three systems that follow the distributions: the latest Fedora, the
latest Ubuntu LTS and the latest regular Ubuntu. The three must pass
before the release goes ahead (`before-tag/40-release-tests`, [release.d](../release.d/README.md)).
They are local virtual machines of this computer, as host-vm's, not
containers and not CI. In order (`scripts/release-tests.d/suite_vm.py`):

1. **The source**, `git archive` of `HEAD`, made a repository with no
   commit (`haskell-dev` needs one); `haskell-dev` of jprupp/tools from the
   `PATH` of the host; and the pinned Stack, downloaded from the project
   and checked against its SHA-256 (`STACK_VERSION` and `STACK_SHA256`
   at the top of `suite_vm.py`, the one place that names it).
2. **The libraries** of the build (`scripts/install-system-libraries.sh`:
   RocksDB, libsecp256k1, zlib and GMP of the distribution, a C compiler)
   and the distribution's Podman, with one container really run, as the
   suite's are.
3. **`haskell-dev test --release`**: the release build of the suite, every
   test run, as on a developer's machine.

The machine's disk is deleted at the end, unless `--keep`. The bases are
the lines of the table `scripts/release-tests.d/suite-bases` (role, version,
hash, URL of the cloud image, URL of its checksums): `fedora`, `ubuntu`
(the LTS) and `ubuntu-latest`. The other tests that name those machines
(`host-vm`, `pod-user`, `pod-system`) read the same table.

#### The bases follow the distributions

The table must not stay behind: after April 2027, when new versions of
Fedora and Ubuntu are released, the tests move to them. The check
`scripts/check-bases`, the hook `before-tag/12-bases-current`, runs first
among the hooks, in seconds, so that a release stops before any machine
is run. It asks Ubuntu's `meta-release` for the latest LTS and the latest
regular release (only those whose date has passed) and Fedora's
`releases.json` for the newest stable release (a beta is not one), and
compares them with the table. A line that is behind stops the release,
and the message says which line to change and to what. If the new release
has no cloud image yet, it says so and gives no address. With no network,
or a list that cannot be read, the check fails: it never passes in
silence. `TESTS=off` skips it, with the tests that need it.

To move to a new release: change the line as the message says, run
`scripts/release-tests suite-vm ROLE` on it, and release. The parsing is
tested on saved samples, with no network:
`python3 scripts/release-tests.d/test_bases.py`; the hook, by
`release.d/packages/test`.

### pod-user and pod-system: the pod

The same machines as host-vm, from the cloud image to a deleted disk, with
the same two users (`scripts/release-tests.d/pod_vm.py`). In order:

1. **Podman from the distribution**, as the README asks, and git and
   curl for the test; then the source, git archive of HEAD, made a
   repository with no commit, since the installer copies the files that
   git tracks.
2. **tester's sub-ids**, which useradd gave (else the README's
   `usermod`): the image is built in tester's rootless Podman in both
   ways, then for the machine loaded into root's. For one user, lingering
   too (`sudo loginctl enable-linger`).
3. **`scripts/pod-test --keep`** (with `--system` for the machine), as
   tester: the first install builds the image with Nix in a container,
   from an empty Nix store and without the binary cache (`--no-cache`,
   since the cache holds the releases and not the commit under test); the
   pods of both regtests are used, stopped and started, installed again,
   upgraded to a newer release (pod-test's header lists every check), and
   kept. For the machine it also makes up an install of the layout before
   3.0.0 first, which the installer must refuse and the uninstaller
   remove, its volume carried over by the commands of
   [containers.md](containers.md); and it prints who runs which process,
   checks that the programs run as `haskoin-store`, that nothing of the
   old layout (lingering, sub-ids, a system unit) is there, kills the
   node and then the store to see their services start them again, and
   on Fedora checks that SELinux is enforcing with no denial.
4. **A reboot**, with nobody logged in: both pods active again, seen by
   checker before tester logs in (a login would start tester's systemd
   itself): through `systemctl --user` of tester's runtime folder for one
   user, the pods' services of the machine's systemd for the machine.
5. **`scripts/pod-test --after-reboot`**: each store healthy at the
   height of before, with no block mined; then the uninstall, and a check
   that nothing of the pods is left.

`scripts/pod-test --pulled` runs the same with one change: the first
install pulls the images that `containers/pod/images` publishes for this
commit, and the test checks that it did not build them (x86-64, a clean
checkout of the commit of the table).

`scripts/pod-test` alone runs the same on the developer's machine, for
the developer (it installs pods there: regtest only, and it removes
them), or with `--system` in the machine of `ci-local --vm --job
script`.

### fleet-pod: the toy fleet

`examples/fleet-pod/test` installs the example's pod of regtest
(`btcreg`) for the user who runs it, on this machine, checks it and
uninstalls it; its header lists the checks. It needs what the pod needs:
Podman 5.4 or later, sub-ids and `systemctl --user`. It builds the
image with the pod's builder, in the volume `haskoin-nix`, so it is
fast after any build of the pod from the same checkout. It refuses to run where anything of the example's regtest is
there, and uninstalls whatever happens.

### fleet-vm: one node shared by two machines

`scripts/release-tests.d/fleet_vm.py` types the blocks of
[fleet.md](fleet.md) marked for it in two fresh machines of Ubuntu 26.04
joined by a link of their own (`Machine.link` of `vm.py`: a second card
in each, two Unix sockets of QEMU between them), on regtest: the node,
Valkey, NFS, nginx and store A on one, store B alone on the other. Its
header lists the steps. The store is the flake's, built in the pod's
container of Nix (the volume `haskoin-nix`), and `fleet-package.sh` puts
it in place with the unit files of `examples/fleet-units`. Each machine
has 3 GB and 4 processors. `FLEET_VM_HOLD=1` keeps the machines up after
a failure, with the commands to reach them, until the file `HOLD-END`
appears in the run's folder.

### pod-cache: the binary cache

The same machines, from the cloud image to a deleted disk
(`scripts/release-tests.d/cache_vm.py`). In order:

1. **The cache**, on the host: `scripts/publish-nix-cache` run from
   `git archive` of HEAD, with a key made for the run in the pinned image
   of Nix (written straight into a file of the run's folder, never
   printed, deleted with the folder), `--published none`, and as many
   cores for Nix as the machine has processors (`--cpus`). Its
   folder is served by Python's `http.server` on the host's `127.0.0.1`,
   which the machine reaches at `10.0.2.2` through QEMU's user network.
2. **A first install from the cache**, as tester, for one user, of both
   regtest pods, from an empty Nix store: `--no-cache` leaves out the
   cache of `containers/pod/nix-cache`, and `--nix-option
   extra-substituters http://10.0.2.2:PORT` with
   `extra-trusted-public-keys` names the run's. Every line `building
   '...drv'` of Nix's output is read: none may name a package that the
   cache holds, nor GHC, the store, a node or Valkey, and the store must
   have been taken from the cache. The time of the install is printed.
3. **The pods run:** both images of the checkout's release, both nodes
   answering; then uninstalled with `--data`, which takes `haskoin-nix`.
4. **A cache that does not answer:** the same install with the address
   of a port of the host where nothing listens. Nix must warn that the
   cache does not answer, then compile a package that the cache would
   have given (the `.nix` files of cabal2nix do not count). The test
   stops the install there, without waiting for the hour of the build.

### pod-layouts: the pod's redis and store layouts

Two of the pod's three layouts ([installing.md](installing.md), "The
three layouts of a pod") for the machine (`install --system`), in a
fresh machine of Ubuntu 26.04
(`scripts/release-tests.d/pod_layouts_vm.py`). The full layout is
`pod-system`'s. The images are those of `containers/pod/archive` from
HEAD (or `--images DIR`, a folder of them), installed with
`containers/pod/install --system --image` from a copy of HEAD, as the pod
packages do. In order:

1. **Valkey of Ubuntu** on the machine, with a password of characters that
   a URL escapes (`@ / : %` and a space), listening on 10.89.88.1, the
   pods' gateway. With no pod there is no bridge, and it fails to start;
   with `net.ipv4.ip_nonlocal_bind=1` it starts, as it must at every
   boot.
2. **The redis layout:** the pod of bchreg with its node and store and
   the machine's Valkey (`--redis ... --redis-auth FILE`); 101 blocks
   mined, `/health` 200 at 101, the store's keys in that Valkey, the pod's
   own Valkey not running.
3. **The store layout:** a plain Bitcoin Core of the btcreg image on the
   machine, outside any pod, as a unit of the machine (RPC and ZeroMQ on
   10.89.88.1); the pod of btcreg with the store alone, following it by
   its RPC (password in a file, escaped too), its ZeroMQ and its blocks
   folder, with the same Valkey (database 1); 101 blocks, `/health` 200;
   no node or Valkey of the pod running.
4. **A reboot**, nobody logged in: Valkey, the plain node and both pods
   back by themselves; a block more on each node, followed (height 102).

`pod-layouts` takes `--keep`, `--cache`, `--cpus` and `--memory`, and
`--images DIR`.

Not tested by it: the full layout (`pod-system` has it), Fedora or
Debian, a pod for one user (`install --user` has no gateway to the
machine), a Redis that is not Valkey, a node on another machine, and a
Valkey whose password is not one line of a file.

### nixos-native: the services on NixOS

Made as `nixos-pod` below is, by NixOS's own test framework, from
`scripts/release-tests.d/nixos-native.nix` and `nixos-native.py`: a
machine of NixOS 26.11 with the flake's module `nixosModules.default` and
the line `services.haskoin-store.networks.btcreg = { };`, and three
specialisations, to switch to. In order:

1. **The module gives the three services.** At the first boot the node,
   Valkey and the store of Bitcoin's regtest start, under
   `haskoin-btcreg.target`. 101 blocks mined with the node's client make
   the store healthy, and a block more reaches it. All three run as
   `haskoin-store`. What listens on TCP is the API, the node's RPC and its
   peers' port, on the loopback alone; ZeroMQ and Valkey are Unix sockets.
   The target stops and starts the three.
2. **A reboot brings them back**, at the same height.
3. **A Redis elsewhere** (the specialisation `redis`: a Valkey of
   nixpkgs' own `services.redis` on port 6379, the network's
   `redis = "redis://127.0.0.1:6379"`): the module's Valkey stops, and
   the store, healthy, writes to the other.
4. **The store alone** (the specialisation `alone`: a node of regtest run
   by a unit of the test, the store given its RPC URL and blocks folder):
   the module's node stops, and the store, from an empty database,
   follows the other node to 105 blocks and is healthy.
5. **The lines removed** (the specialisation `removed`): every unit of
   the network stops and goes, and its data stays.
6. **One way for each network**, checked when the test is evaluated,
   before anything is built: a machine with a network in both modules,
   `services.haskoin-store` and `services.haskoin-store-pod`, fails the
   assertions of both; with two different networks it passes them.

Not tested by it: `nix/services` on another Linux, which installs the
same units from the package `haskoin-services`; `nix-services-vm` below
does.

### nix-services-vm: the services on another Linux

`nix/services` ([installing.md](installing.md), "With Nix") in a fresh
machine of Ubuntu 26.04 or Fedora 45 (SELinux enforcing), from the cloud
image to a deleted disk (`scripts/release-tests.d/nix_services_vm.py`).
The user `tester` types the commands in a copy of HEAD made with `git
archive`. In order:

1. **A cache of the host.** The host's Nix builds the flake's package
   `haskoin-services` from the same files as the machine's copy, so the
   store paths are the same, and copies it, with the Haskell libraries
   that the flake compiles while it evaluates, into a binary cache signed
   with a key made for the run (written into a file of the run's folder,
   never printed). Python's `http.server` serves it on the host's
   `127.0.0.1`, which the machine reaches at `10.0.2.2`.
2. **Nix**, as [installing.md](installing.md) says: on Ubuntu the
   installer of nixos.org with its daemon; on Fedora the packages `nix`
   and `nix-daemon`. The run's cache is added to `/etc/nix/nix.conf`.
3. **`sudo nix/services install bchreg`** builds nothing big: every line
   `building '...drv'` is read, and none may name GHC, the store, a node,
   RocksDB, secp256k1 or Valkey. The `.nix` files that cabal2nix writes
   while the flake is evaluated are built in the machine, as they are
   everywhere: Nix does not take them from a cache.
4. **The services run:** the node, Valkey and the store active under
   `haskoin-bchreg.target`, each as `haskoin-store`; 101 blocks mined with
   the node's client; the store at 101 with `/health` ok.
5. **A reboot**, with nobody logged in: all three back, the store
   follows one block more.
6. **`upgrade`** from the same checkout: the store restarted (another
   process), healthy at the same height.
7. **The store alone**, beside bchreg: a Bitcoin node of regtest and a
   Valkey run as transient units from the profile's programs, and
   `install --redis-url ... --node-rpc ... --node-blocks ... btcreg`.
   No node or Valkey unit of btcreg is made; the store follows the other
   node to 105 blocks with `/health` ok and writes to that Valkey, while
   bchreg stays healthy.
8. **`uninstall btcreg bchreg`**: every unit and the profile gone, the
   data and the user kept. Then **`uninstall --data btcreg bchreg`**
   deletes the data the first left.

Not tested by it: `--flake` with a remote reference and the project's
published cache (the run's cache stands in for it), an upgrade to
another release, `nix profile rollback`, a full SELinux relabel, and a
Redis elsewhere with the machine's own node (the NixOS test does that
layout).

### nixos-pod: the pod on NixOS

The machine is made by NixOS's own test framework
(`pkgs.testers.runNixOSTest` of the flake's nixpkgs), not from a cloud
image: `scripts/release-tests.d/nixos-pod.nix` describes it, with the
flake's module and three lines of configuration, and
`nixos-pod.py` is its script ([nixos.md](nixos.md) says what the module
does). The machine's Nix builds the machine, its three specialisations
(other configurations of the same machine, to switch to), their images
and the framework's driver; the driver then starts the machine in QEMU,
with 4 processors and 4 GB, and runs the script. The driver runs on the
host, not in a build of Nix, so that the machine's disk goes to a folder
of the cache and not to the daemon's folder of builds, often `/tmp`, in
memory. The driver keeps the disk in `XDG_RUNTIME_DIR`, which on a
desktop is `/run/user/UID`, in memory too: the script sets it, and
`TMPDIR`, to that folder, whose name is short because the driver's Unix
sockets lie under it. In order:

0. **The binary cache only when asked.** The specialisation `cache`
   turns on `binaryCache.enable`: its `nix.conf` names the address and
   the key of `containers/pod/nix-cache`, beside `cache.nixos.org`,
   while the machine's own `nix.conf`, without the option, has neither.
   The script reads the two values from that file with its own parser.
1. **The module gives a running pod.** At the first boot the pod of
   Bitcoin's regtest starts by itself. 101 blocks mined with the node's
   client make the store healthy, and a block more reaches it. The node,
   Valkey and the store run as `haskoin-store`, `conmon` and `catatonit`
   as root, and there is no pasta; the units are the system's Quadlet's;
   the pod publishes its three ports on `127.0.0.1` and nowhere else
   (`podman port`), neither Valkey nor ZeroMQ, and the node's RPC answers
   through its published port with the cookie.
2. **A reboot brings it back**, at the same height, and the image's
   unit loaded nothing.
3. **A rebuild with another store** (the specialisation `changed`,
   whose store is a copy of the flake's with one file more, so another
   image) and a switch to it: the new image is loaded while the pod
   runs (the journal shows the restart after the load), the store's
   container then runs it, and the store is healthy at the same height.
4. **The module's lines removed** (the specialisation `removed`) and a
   switch: the pod stops, and the volumes of the node and of the store
   stay. The commands of [nixos.md](nixos.md), "Removing it, and the
   data", then delete them.

### pod-package-vm: the pod packages

The same machines, from the cloud image to a deleted disk
(`scripts/release-tests.d/pod_package_vm.py`), on regtest, with
`haskoin-store-pod-btcreg`; its docstring lists every check. On the host:

1. **Three images of btcreg:** the one that `containers/pod/archive`
   writes from HEAD; that image with one label more, made by a Podman of
   the run's own folder, which is another image to upgrade to; and an
   archive that Podman cannot load.
2. **Three revisions of the packages**, one for each image,
   `packaging/build --only haskoin-store-pod --pod-images DIR
   --pod-networks btcreg --revision N TARGET`.
3. **A repository**, `packaging/repo` with a throwaway key made for the
   run (never the real one), served by Python's `http.server` to the
   machine at `10.0.2.2`; at first it holds revision 1 alone.

A run does these three for its own target. `scripts/release-tests
pod-package-prepare DIR all` does the first two once for every target,
before any machine starts, and `pod-package-vm DISTRO --prepared DIR`
then takes them; `all` does so. With `--release X.Y.Z WORK` (a
release's hooks), revision 1 is the release's own image and packages,
not built again, revisions 2 and 3 are built with `--release X.Y.Z`, and
the first run on `WORK` prepares them once, in
`WORK/pod-package-prepared`, for every later run.

In the machine, the full test (Debian 13, Ubuntu 26.04, Fedora 45):

1. `setup --repository URL btcreg`, the script alone, piped into bash as
   `curl ... | bash` runs it: the pod runs with no other step on Debian
   and Ubuntu. On Fedora, `setup --no-start` installs it off, not wanted
   at boot, and `setup` again, by default, starts it now and at boot. 101 blocks mined, and
   `/health` answers 200. Who runs which process is printed, and the
   programs must run as `haskoin-store`, with no pasta and no lingering;
   on Fedora, SELinux enforcing with no denial, checked again after each
   step below.
2. A reboot, nobody logged in: the pod is back, and follows a block
   more.
3. Revision 2 published, and the package manager's upgrade: the pod runs
   the new image, the store has the same height with no block mined, and
   Podman's events show the image loaded before the old node stopped.
4. The package removed: no unit nor image left, the two volumes and the
   user kept. Installed again, the store has the same height.
5. Revision 3 published, and the upgrade fails: the package manager
   says so, and the pod runs on, on the same image, never restarted.
6. `setup --uninstall --data --remove-repository`: no user, unit, file
   of the packages, nor repository left.

The short test (forky, sid, stonking) is step 1, then step 6. The direct
way (`fedora44`) installs the pod with `setup` from a copy of HEAD's
source, built with Nix from an empty store (`--no-cache`, `--nix-option
max-jobs 1` for 8 GB), `/health` 200, then `setup --uninstall --data`.

### What is not covered

- **The main networks and the testnets.** Only the two regtests run: a
  real chain takes days to download.
- **The upgrade** of the README's host install.
- **Case 1 of [fleet.md](fleet.md)** (each store with its own node) as a
  whole, and a fleet of more than one machine of stores; firewalls; a
  loss of the NFS server.
- **Another processor than x86-64**, and other distributions or older
  releases of these. The flake's outputs and the NixOS module allow ARM
  (aarch64), untested: no test builds or runs anything there
  ([nix.md](nix.md), "Processors").
- **The pod on the main networks**, its own Valkey and its Unix socket
  in a fresh machine: `scripts/pod-test` checks the user's own Valkey on
  the developer's machine only.
- **forky, sid and stonking in a machine**: the whole suite, and the
  install in a running system, were not run there.

## The benchmarks

The benchmarks measure; they do not pass or fail. A person compares
their figures with those of the last release.

```sh
scripts/bench-web.sh 1000 10s 8                    # the web API under wrk
stack bench haskoin-store:bench:haskoin-store-bench \
  --ba 'import +RTS -N4 -A64m'                     # the import of full blocks
```

- `scripts/bench-web.sh` starts the benchmark server (`bench/Main.hs`) on
  a made-up regtest chain, then runs wrk against a list of endpoints. It
  needs wrk and `REDIS_URL`. The README's "Development" and
  "Benchmarks" say more.
- `haskoin-store-bench` times the import of full blocks.

Both run on the release build, `stack bench`: never time the store with
`haskell-dev`, which builds without optimisation. `scripts/release-tests list` says how long they take.
