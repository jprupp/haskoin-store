# The images, the pod that runs them, and which Redis

A store needs two programs beside it: a full node, which it follows, and
a Redis, where it keeps the data of its fleet. It starts neither. This
page says what the repository gives to run them and the store itself:
the Podman pod that `containers/pod/install` installs to run all three
under systemd, from one image a network that Nix builds; the images of
the nodes and of Valkey in `containers/`, which the tests run; and which
Redis a store uses when it is told of none. The images of the tests are
tested by every test of a node or of Valkey, which runs them
(`Haskoin.Store.Integration.Image`), and their files by
`Haskoin.Store.ContainersSpec`; the units of the pod by
`Haskoin.Store.QuadletSpec`, the pod for real (its image, its
installer and its uninstaller) by `scripts/pod-test`, run by hand
before a release (not in CI: a first build of its image takes most of an
hour), and both by the runs of [What was run](#what-was-run); the choice
of a Redis by `Haskoin.Store.RedisChoiceSpec` and
`Haskoin.Store.StartSpec`. How the flake builds the programs is
[nix.md](nix.md).

## In short

1. The store follows the node and the Redis of its settings, or finds
   them where they run by default on its machine. With none, it stops,
   and its error says what is missing and what to set
   ([node.md](node.md), the README, "Running").
2. `containers/pod/install` installs a pod for each network named, in
   Quadlet units that systemd runs: it starts the pod at boot, and starts
   again a container that stops. Nothing is fetched or built at boot. An
   upgrade is the installer run again, by hand. The pods always run in
   rootless Podman: the user's own, or, with `--system`, those of the
   system user `haskoin-store`, each with a system unit that starts,
   stops and follows it.
3. A pod's three containers run one image of its network, which Nix
   builds from the repository's flake in a rootless container of the
   image `docker.io/nixos/nix`, with its store in the Podman volume
   `haskoin-nix`: the store, Valkey, the network's node, and their
   configuration files, which Nix writes from one table of settings. Nix
   downloads the packages of a release from the project's binary cache,
   each checked against a pinned key, and compiles what it lacks. The
   machine needs Podman and nothing else.
4. Each program is given the path of its file and its data folder, and
   nothing more. The store is given no setting but its network, and
   finds the node and Valkey where it looks on any machine.
5. `containers/` also has a Containerfile for each of Bitcoin Core,
   Bitcoin Cash Node and Valkey, which the tests build and run: the
   official release of each node, refused unless its SHA-256 is the one
   pinned, on Ubuntu 26.04 named by its digest, with packages from a dated
   snapshot of the Ubuntu archive. The pod does not use them.
6. No program runs as root of its container.

## Words used here

| Word | What it means here |
| --- | --- |
| **container** | A program run by Podman in a filesystem of its own, from an image. |
| **image** | The filesystem that a container starts from: built from a **Containerfile**, its recipe, for the tests; built by Nix for the pod. |
| **stage** | A part of a Containerfile that starts with `FROM`. Only the last one is the image; the others make files that it copies. |
| **layer** | What one step of a Containerfile adds, or one package of the Nix store in an image of the pod. Podman keeps each layer once, and reuses it in every image whose layers below it are the same. |
| **pin** | A value that the repository fixes for good: the node's version and the SHA-256 of its archive, the digest of a base image, the date of the snapshot, the commit of nixpkgs in `flake.lock`. |
| **pod** | A group of containers that share one network, so that each reaches the others on `127.0.0.1`. |
| **volume** | A folder that Podman keeps apart from any container, and mounts into those that name it: where state lives. |
| **unit** | A file that tells systemd how to run a service. A **Quadlet unit** (`.pod`, `.container`, `.volume`, `.network`) is one that Podman's Quadlet turns into a systemd service when systemd reloads. |
| **drop-in** | A file of a folder named after a unit with `.d` added, which is read after the unit and changes some of its lines. |
| **rootless Podman** | Podman run by an ordinary user, whose containers get that user's ids and sub-ids, never root's. |
| **a user install**, **a system install** | The two ways of installing: pods of the user who runs the installer, in that user's Podman and systemd; or, with `--system`, the same pods for the system user `haskoin-store`, with a **system unit** each. |
| **system unit** | `/etc/systemd/system/haskoin-NETWORK.service`, a unit of the machine's systemd that starts the pod of `haskoin-store` and stays active while it runs. |
| **user manager** | The systemd of one user (`systemctl --user`), which runs that user's units; **lingering** keeps it running from boot with no one logged in. |
| **sub-ids** | The ranges of user and group ids that `/etc/subuid` and `/etc/subgid` give a user, for the users inside its containers. |
| **the builder** | The container of `docker.io/nixos/nix` in which the installer runs Nix. |

## The files

```
containers/
  README.md                       what each folder is, and how to build it
  bitcoin-core/Containerfile      Bitcoin Core, for the tests
  bitcoin-cash-node/Containerfile Bitcoin Cash Node, for the tests
  valkey/Containerfile            Valkey, for the tests
  pod/install, pod/uninstall      install and remove the pods of networks
  pod/archive                     writes the image of a network as a file, for the pod packages
  pod/networks                    the table of the networks: their ports
  pod/units/                      the templates of the units of a pod
  pod/wrapper.service             the template of a system unit
  pod/common.sh                   what the scripts share, the build among it
  pod/nix-cache                   the address and the key of the binary cache
  pod/database                    the versions of the database that the release opens
nix/pod.nix                       the image of each network's pod
nix/settings.nix                  the files of the node and of Valkey, from the table
scripts/pod-test                  the test of the pods, for real
scripts/publish-nix-cache         writes the binary cache of a release
```

Build an image of the tests from its folder:

```sh
podman build --tag haskoin-store-bitcoin-core containers/bitcoin-core
```

A node's image runs `bitcoind` with its data directory at `/data`:

```sh
podman run --volume bitcoin-data:/data localhost/haskoin-store-bitcoin-core
```

Arguments after the image replace the default ones (`-datadir=/data
-printtoconsole=1`). The store needs more of the node than its defaults:
its ZeroMQ topics, and `-coinstatsindex=1` for a bootstrap (the README,
"The node"). Valkey's image runs `valkey-server`, which keeps its
snapshot in `/var/lib/valkey`.

Where these images should live, now that only the tests use them: they
are the tests' own, and could move under `integration/` beside
`Haskoin.Store.Integration.Image`, which embeds them, or be replaced by
images that Nix builds; the owner has put that on hold, so they stay
here.

## What is pinned, and what is trusted

The pod's image is pinned by the flake: nixpkgs and the owner's
libraries by their commits in `flake.lock`, each Hackage package by the
hash of its archive, and each node by the hash of its source
([nix.md](nix.md), "The flake" and "The nodes"). The builder's image is
pinned by the digest of its index of architectures in
`containers/pod/common.sh`. What follows is of the images of the tests.

| What | How it is fixed | Who vouches for it |
| --- | --- | --- |
| The node's binary | SHA-256 of the release archive, for each node and architecture | Us (below) |
| The base image | Ubuntu 26.04, by the digest of its multi-architecture index | The digest itself |
| Ubuntu's packages | The Ubuntu archive at a fixed snapshot date, and no other source | Ubuntu's signatures, checked by apt |

The pins of a node are the first lines of its Containerfile, as build
arguments (`ARG VERSION`, `ARG SHA256_AMD64`, `ARG SHA256_ARM64`): one
place for each node. The base and the snapshot (`ARG BASE`, `ARG
SNAPSHOT`) are the same in every file, which
`Haskoin.Store.ContainersSpec` checks.

The node's binary is the only thing pinned by its own hash: the hash was
checked against the signed checksums of the release when it was pinned.
No signature is checked at the build, and nothing is built from source:
the owner chose a hash checked once, by hand, against the signatures of
the release's builders, over a check of signatures at every build. A
build argument can be changed on the command line of `podman build`; the
images of the repository are those of the values in the files.

The base is named by its digest, not by the tag `26.04`. A build months
later gives the same base, even after Ubuntu has published newer images
under that tag. The price: security fixes of the base come only with a
change of the pin.

Where the archives come from:

- **Bitcoin Core**: `https://bitcoincore.org/bin/bitcoin-core-32.1/`, the
  project's own site, by a versioned URL.
- **Bitcoin Cash Node**: the project's own site has no versioned folder
  for 29.2.0 (`download.bitcoincashnode.org/releases/` stops at 29.1.0;
  29.2.0 is only under `latest/`, which moves with the next release). So
  the recipe uses the versioned URL that the project's download page links
  to, on its GitHub releases. The pinned hash guards either.

Ubuntu's packages come from the snapshot and from nowhere else. The base
image lists the live archive (`archive.ubuntu.com`,
`security.ubuntu.com`), whose indexes change while a build reads them and
at times disagree with themselves for hours: a build that reads them
fails then, through no fault of its own, as the job of GitHub did three
times on 9 December 2026. apt's own `--snapshot` option, which these
recipes used before, does not avoid it: it adds the snapshot to the live
archive and reads both. So the first step of the base writes the list of
sources again, to name `snapshot.ubuntu.com` at the pinned date alone,
with `Check-Valid-Until: no`, since the indexes of a snapshot are past
their date by design. The snapshot is served over HTTPS only, and the
base has no certificates: that one step, which installs
`ca-certificates`, does not check the server's certificate. It checks
what matters, as every step does: Ubuntu's signature on the index, and
the hash of each package in it. Every later step checks the certificate
as well. `Haskoin.Store.ContainersSpec` checks that no recipe names the
live archive or uses `--snapshot`.

What the images need beside the node comes from Ubuntu's own packages:
`ca-certificates` for the HTTPS of the snapshot and of the download,
`curl` for the download (in a stage that is not the image), `sha256sum`
(in the base) for the check, `libatomic1` for Bitcoin Cash Node's daemon,
and `valkey-server` for Valkey. Nothing comes from a third-party
repository.

## Stages and layers: a download happens once

Every image starts with the same two steps: the base, then its
certificates. Podman reuses a layer when the step and those before it are
the same, so these are fetched once for all three images (checked: the
second and third builds take both from the cache).

A node's image has four stages:

1. **Base.** Ubuntu and its certificates.
2. **Fetch.** Install `curl`, and download the archive. This stage names
   no hash.
3. **Check.** Compare the archive's SHA-256 with the pin. A mismatch stops
   the build with a line that names both hashes. Then unpack it.
4. **The image.** The base, the library that the daemon loads and the
   base lacks (`libatomic1` for Bitcoin Cash Node, none for Bitcoin Core,
   checked with `ldd`), and what was unpacked, copied in. The archive and
   `curl` are in no layer of the image.

Because the fetch names no hash, a build that differs only in its hash
finds the download in Podman's cache, and runs the check alone (checked:
a build with a wrong `SHA256_AMD64` took the download from the cache and
stopped at the check, naming both hashes).

Valkey's image is the base and Ubuntu's `valkey-server`. It is used
rather than the Valkey project's image so that one base is pinned and
trusted for all.

## The pod's image

`nix/pod.nix` builds the image of each network's pod with
`dockerTools.streamLayeredImage` of nixpkgs: the flake's outputs
`pod-btc`, `pod-bch`, `pod-btctest4`, `pod-bchtest4`, `pod-btcreg` and
`pod-bchreg`. Each is a stream: a script that writes the image's archive
to its output, which the installer pipes into `podman load`, so that no
archive is kept in Nix's store. An image holds:

- the store (`haskoin-store`, the `-O2` build of the flake), Valkey, and
  the network's node, `bitcoind` and `bitcoin-cli` under those names
  (the flake's Bitcoin Cash Node renames its own; the image links them
  back), each in `/bin`, and the packages of the Nix store that they
  load, each in a layer of its own;
- a last layer of its own, of the network: `/etc/haskoin/bitcoin.conf`
  and `/etc/haskoin/valkey.conf`, which `nix/settings.nix` writes from the
  table `containers/pod/networks`; `/etc/passwd` and `/etc/group` with the
  user `haskoin`, 1001; and the folders `/home/haskoin/.bitcoin`,
  `/home/haskoin/.haskoin-store` and `/data`, owned by 1001;
- in its configuration, the user `1001:1001`, the environment of the
  store (`NET`, and `PATH`, `HOME`, `LANG`), `SIGINT` as the signal that
  stops a container, no entry point (each unit names its program), and
  the labels `org.haskoin.pod` (the network), `org.haskoin.pod.version`
  (the store's release) and `org.haskoin.pod.node` (the node and its
  version).

No shell, no coreutils, no package manager: what is not one of the three
programs, their clients and their libraries is not there. A layer is
known by its content and by every layer under it, so the network's files
are copied into the last layer rather than linked into the Nix store: a
file of the store would be a layer of its own, which Nix places among
those of the packages, and every layer above it would then be the
network's alone. So the images of all the networks of one chain share
every layer but the last, and Podman keeps those once. The two chains
share the layers below the first package that only one of them has
(22 of 51 for Bitcoin Core and 55 for Bitcoin Cash Node, in the order
that Nix gives them, by how many packages need each).

| Image | Layers | Size |
| --- | --- | --- |
| Bitcoin (`btc`, `btctest4`, `btcreg`) | 51 | 216 MB |
| Bitcoin Cash (`bch`, `bchtest4`, `bchreg`) | 55 | 270 MB |

The images of the pod of the earlier form, on Ubuntu 26.04, were
200 MB for the store, 328 MB for Bitcoin Core, 204 MB for Bitcoin Cash
Node and 144 MB for Valkey, about 0.8 GB for one chain with the layers
of Ubuntu shared, and their builds kept about 6 GB of layers more.

The image is built by Nix and not from a Containerfile, so that the pod
runs the programs of the flake, the same that `nix build` gives, built
from source with what the store needs, with every file pinned by the
flake, and so that a change rebuilds only what it changes. A Nix image
with a Containerfile around it (`FROM` it, to add a user) was not
needed: what a Containerfile would add, a file and an owner, the last
layer gives.

### The builder

`containers/pod/install` runs Nix in a rootless container of the image
`docker.io/nixos/nix`, pinned in `common.sh` by the digest of its index
of architectures, with the volume `haskoin-nix` at `/nix`. The first
time, Podman fills the empty volume with the image's own `/nix`. The
same volume serves `nix/run`, so that a person who works on the store
and installs a pod builds once. In order:

1. The files of the checkout that git tracks, as they are in the
   working tree (without git, every file but the work folders of
   builds), are copied into a folder of the installer's
   (`~/.local/share/haskoin-pod/build`, or `/var/lib/haskoin-store/build`
   for `--system`, which its user can read: it cannot read the checkout of
   the person who runs `sudo`), mounted read only at `/src` of the
   builder. Nix reads it as the flake `path:/src`: the files that a git
   flake would give.
2. `nix build` of every network's image at once, with a link to each
   in the volume, `/nix/var/haskoin-pod/image-NETWORK`, which is also a
   root of Nix's garbage collector: the packages of the last images
   stay. With the four options of `nix/run` (docs/nix.md, "What rootless
   Podman needs"); `max-jobs = 2` and `cores = 0` by default, which
   `--nix-option` overrides, as any setting of `nix.conf`. In a
   terminal the builder gets one, and Nix shows its bar.
3. One container more for each image, which runs its stream into
   `podman load`. The image comes in under the tag that Nix gives it,
   the hash of the image.

A pod for the whole machine builds in the Podman of `haskoin-store`,
with its own volume `haskoin-nix`: a first system install builds
everything once more, or downloads it again from the binary cache.

`--host-nix` builds with the machine's Nix instead, in its store, with
the same settings less those that its daemon refuses from a user that it
does not trust; the images are the same. On NixOS the pod for the
machine is the flake's module, which builds the image in the machine's
store too ([nixos.md](nixos.md)).

### The binary cache

A first install from source compiles the store, its Haskell libraries
and the nodes: most of an hour. The binary cache saves that: the
maintainer compiles them once at a release, and every install downloads
them.

Words used here:

- **Binary cache**: a folder of files that a web server serves, from
  which Nix takes a package already built instead of building it. Nix
  calls a store that it takes packages from a **substituter**.
- **narinfo**: the small file of the cache that describes one package:
  its path in the Nix store, the hash of its content, the paths that it
  refers to, and signatures. **nar**: the archive of the package's files,
  in `nar/`, compressed.
- **Signature**: a narinfo is signed with the secret half of a key. Nix
  takes a package only if one of its signatures is by a key that its
  settings trust (`trusted-public-keys`).

The address, `https://packages.haskoin.com/nix`, and the public key are
pinned in `containers/pod/nix-cache`. The builder gives them to Nix
(`extra-substituters`, `extra-trusted-public-keys`, in `nix_config` of
`common.sh`), unless `install --no-cache`. Nix asks cache.nixos.org first
and the cache of the project next: the cache says priority 41 in its
`nix-cache-info`, after cache.nixos.org's 40.

**What it holds.** The paths of the closure of the six images that
cache.nixos.org does not serve, and the outputs of the imports from
derivations of the flake: the `.nix` files that cabal2nix writes for each
Haskell package of the flake as Nix reads the flake. Those must be there,
or a first install downloads cabal2nix and GHC to write them. Their
recipe asks to be built where it is used (`allowSubstitutes = false`), so
the builder sets `always-allow-substitutes = true`, which lets Nix take
them from a cache. For the tree of 3.0.0 before its release (9 December
2026): 57 paths, 26 MB, of a closure of 122 paths; the store is 6.9 MB of
it, Bitcoin Core 7.1 MB, Bitcoin Cash Node 4.4 MB, and the sources that
the cabal2nix files name 6.5 MB.

**Trust.** Nix checks the signature of every narinfo against the pinned
key, and the content of every nar against the hash of its narinfo. The
server is trusted for nothing: whoever controls it can serve nothing, or
old files, and Nix then compiles. Only the holder of the secret key can
make Nix take a package. `scripts/publish-nix-cache` takes the path of the
key file and gives the path to Nix; the key never leaves that file.

**When the cache fails.** No answer, or a missing package, never stops
an install: Nix builds that package. Checked on 9 December 2026 against
the builder's Nix, 2.36.0, with a small package and caches made for the
check:

| The cache | What Nix does |
| --- | --- |
| Answers and holds the package | Downloads it and checks it: two pods in a fresh container, nothing built, 39 s |
| No server at the address (connection refused) | Warns, leaves the cache out for 60 s, builds: 1 s lost |
| An address that leads nowhere (no answer) | The same after 15 s, the connection's limit (`connect-timeout`, named so that a newer builder keeps it) |
| Lacks the package (404), or answers 500 for its narinfo | Builds it |
| Lists the package, but its nar is missing (404) | Builds it |
| Lists the package, but its nar fails (500) | Builds it with `fallback = true`; without it the build stops ("try --fallback") |

The settings `narinfo-cache-negative-ttl` and `-positive-ttl`, how long
Nix remembers what a cache lacks or holds, are not set: Nix keeps that
memory in the builder's own home, which goes with the container at the
end of each install, so every install asks again.

**The same store paths.** The cache serves a package only to a build that
asks for the same path, and the path is a hash of the whole recipe. So
the cache must be written from the same flake, evaluated the same way.
`scripts/publish-nix-cache` builds in the installer's own builder: the
same copy of the checkout's files, the same image of Nix, the same
settings (with `--no-cache`). It was also checked against another Nix:
on 9 December 2026, Nix 2.35.6 on the workstation, from the git checkout
(`nix eval .#pod-btcreg.outPath`), and the builder's 2.36.0, from the copy
(`path:/src`), gave the same six paths. The store's own source is a
fixed list of files (`storeSource` of `flake.nix`), so a change of
`scripts/`, `docs/` or `containers/pod/` changes no package of the store.
`README.md` and `CHANGELOG.md` are in that list, since Cabal installs
them: the cache of a release serves the files of its tag, and a checkout
whose README differs compiles the store.

**Writing it.** At a release, the hooks of `haskell-release` write it
before the tag (`release.d/packages/build`) and upload it once Hackage has
the package (`release.d/packages/upload`; [release.d](../release.d/README.md)).
By hand, from the checkout of the release:

```sh
scripts/publish-nix-cache --key /path/to/secret-key --out ~/haskoin-cache
```

It builds the images of all six networks (the same build as the
installer's, so seconds where the volume `haskoin-nix` already holds
them), takes their closure and the cabal2nix files, asks cache.nixos.org
which of those paths it serves (`nix-store --check-validity` against it:
exact, where the signatures of the paths would not be, since a path that
the build compiled has none even if cache.nixos.org serves it), writes
the closure with `nix copy` (a binary cache takes a path only once it
holds the paths that it refers to), takes out again the narinfo and nar
of each path that cache.nixos.org serves, checks the signature of every
path kept, and prints the size and count. It also reads the cache as it is
served (`--published`, by default the url of `containers/pod/nix-cache`;
`none` for a cache that nothing serves yet), and leaves out every path
that it already serves: a narinfo, once served, is never written again,
since the server lets clients keep one for a day, and a new one for the
same path could name another archive. A cache that does not answer stops
the script. A folder that it wrote before is added to, and nothing in it
is taken out.

The folder holds what a client reads under the cache's url and nothing
else: `nix-cache-info`, the `.narinfo` files and `nar/`. Nix's own
`file://` store also makes `log/` and `build-trace-v2/` (empty here); the
script removes them, and stops if one is not empty. The upload is
another step (`release.d/packages/upload` at a release): the archives of
`nar/` first, the `.narinfo` files next, `nix-cache-info` last, so that a
client never reads a narinfo whose archive is not there yet; it deletes
nothing. The hook then fetches each `.narinfo` of the release from the
cache's address and checks that it is the one written and signed under
the name of the key of `containers/pod/nix-cache`. A run
against the cache served while it held the paths of this run wrote none,
and a run into a folder that held them added none.

Checked on 9 December 2026 against `https://packages.haskoin.com/nix`,
live and empty (a placeholder `nix-cache-info` and 404 for every
narinfo): the installer's default settings in a fresh builder built a
small package in 1 s, and a dry run of `pod-btcreg` asked the cache for
every path and planned to build the 64 that it lacks, with no wait.

**The proof.** `scripts/release-tests pod-cache ubuntu`
([testing.md](testing.md#pod-cache-the-binary-cache)) writes a cache with a key of its
own, serves it from the host, and installs both regtest pods in a fresh
machine from it, then again with the address pointing at nothing.
Run on 9 December 2026 in Ubuntu 26.04 (8 processors, 8 GB): the cache,
57 paths and 26 MB, was written in 25 s; the first install of both
regtest pods took 110 s, took 44 paths from it and built nothing; with
the address of a port where nothing listens, Nix warned that the cache
did not answer and built from source a path that the cache holds.

## Users

- **The pod.** Every program of the pod's image runs as the user
  `haskoin`, 1001, which owns `/data` and `/home/haskoin`. Both nodes write
  their block files readable by their owner alone, and the store reads
  them, so the node and the store run as one user. The pod maps 1001 to
  the user of the machine whose pod it is
  (`UserNS=keep-id:uid=1001,gid=1001`): the user who installed it, or
  `haskoin-store` for a system install (the README, [The pod from a
  checkout](../README.md#the-pod-from-a-checkout)).
- **The images of the tests.** The node runs as the user `bitcoin`,
  with the fixed ids 1001 and 1001, which owns `/data`; Valkey as the
  user `valkey` of its package. None runs as root of its container
  (checked by `Haskoin.Store.ContainersSpec` on the files). The tests run
  their nodes as root of their containers instead: rootless, that root
  is the user of the tests on the machine, who reads the node's block
  files from the folder of the pod, and a container of a pod cannot be
  given `--userns=keep-id`, which would map `bitcoin` to that user.

## What a build needs

The pod's image: `docker.io` for the builder's image; `cache.nixos.org`
for every package of nixpkgs that the build does not change, GHC among
them; `packages.haskoin.com` for the packages of the release, unless
`--no-cache` (everything below then only for what it lacks);
`github.com` for nixpkgs and the owner's libraries, by the commits of
`flake.lock`; `hackage.haskell.org` for the Haskell packages that the
flake takes in other versions than nixpkgs'; `bitcoincore.org` for the
source of Bitcoin Core, and GitHub for that of Bitcoin Cash Node.

The images of the tests: `docker.io` for the base,
`snapshot.ubuntu.com` for the packages, and
`bitcoincore.org` or `github.com` for the node. The snapshot service
sometimes answers 503: apt tries each file again eight times, and a
build that still fails can be run again, from the step that failed.

## The tests

`Haskoin.Store.Integration.Image` reads each Containerfile into the test
program when it is compiled, and podman-test builds the image the first
time a test needs it, tagged by a hash of the file: an image is built
again only when its file changes, and the images of older files stay for
older branches. The nodes of the tests run the image's `bitcoind` with
their own arguments, and their Valkeys the image's `valkey-server`. The
test of HTTPS runs `openssl` and `curl` in the image of Valkey with
`curl` added, which no user builds.

## Upgrading the pinned node

1. Take the new release's checksums file, and check its signatures: for
   Bitcoin Core, `SHA256SUMS` and `SHA256SUMS.asc` against the keys of
   `bitcoin-core/guix.sigs`; for Bitcoin Cash Node, the signed
   `SHA256SUMS` of its announcements against
   `contrib/gitian-signing/pubkeys.txt`.
2. Change `VERSION`, `SHA256_AMD64` and `SHA256_ARM64` at the top of
   `containers/bitcoin-core/Containerfile` or
   `containers/bitcoin-cash-node/Containerfile`, and the URL if the
   project moved it.
3. Move the pod's node with it: `bitcoindPin` in `flake.nix`, or the
   version and hash of the source in `nix/bitcoin-cash-node.nix`
   ([nix.md](nix.md), "The nodes"). `scripts/check-nix-pins` fails while
   the two differ.
4. Run `haskell-dev test Containers`, then the whole suite: the new file
   is a new tag, so the tests build the new image and run every node test
   on it. Then `scripts/pod-test`, for the pod's node.

## The pod

`containers/pod/install` installs a pod of the node, Valkey and the store
for each network named, in Quadlet units that systemd runs, and
`containers/pod/uninstall` removes them. How to use them is the README's
"Running in a Podman pod"; this section says how they are made, and why.

### The units

The installer writes, for a network, `btc` here:

| Unit | systemd service | What it does |
| --- | --- | --- |
| `haskoin-btc.pod` | `haskoin-btc-pod` | Makes the pod: its user namespace, its network, and the three ports it publishes. Starts at boot (`WantedBy=default.target`), and starts the containers that join it |
| `haskoin-btc-node.volume` | `haskoin-btc-node-volume` | Makes the volume of the node's data folder |
| `haskoin-btc-node.container` | `haskoin-btc-node` | Runs the node, with the options that the store needs |
| `haskoin-btc-valkey.container` | `haskoin-btc-valkey` | Runs Valkey on the pod's loopback, with nothing on disk |
| `haskoin-btc-store.volume` | `haskoin-btc-store-volume` | Makes the volume of the store's database |
| `haskoin-btc-store.container` | `haskoin-btc-store` | Runs the store, with no setting but its network |

Each container needs its volumes (Quadlet adds `Requires=` and `After=`
for each), and is bound to the pod: it stops with it. The store needs the
node and wants Valkey. Every container has a read-only filesystem
(`ReadOnly=true`; Podman mounts a small writable `/tmp` and `/run`), no
new privileges, no capabilities, and the image's ordinary user. State
lives in the two volumes only. All three run the image of their network
that the installer built, `localhost/haskoin-pod-btc:latest`, which the
units never pull (`Pull=never`), each its own program: `bitcoind
-conf=/etc/haskoin/bitcoin.conf -datadir=/data`, `valkey-server
/etc/haskoin/valkey.conf`, `haskoin-store`.

The units are written from one set of templates, `containers/pod/units/`,
and the table `containers/pod/networks`, which holds what differs
between networks: the chain, the node's flag, the three ports on the
machine, the node's own RPC port, and whether the peers' port and the
store's are published on every interface or on `127.0.0.1` alone (on
regtest). Nix reads the same table for the node's file
(`nix/settings.nix`): its peer port, its network and its chain. A
`@NAME@` of a template is a value of the table, and the lines that start
with `@boot@`, the pod's `[Install]`, are written for a user install
alone. Every unit
starts with the line `# Written by containers/pod/install of
haskoin-store.`, by which the uninstaller tells the installer's files
from the user's. `install --units DIR` writes them into a folder and does
nothing else: `QuadletSpec` checks them so, in both ways.

A system install adds, for each network, the system unit
`haskoin-btc.service`, written from `containers/pod/wrapper.service`
into `/etc/systemd/system/`. A pod package ships the same unit in
`/usr/lib/systemd/system/`, but for the three lines that name the id of
`haskoin-store` (those that start with `@uid@`), which a generator of the
packages adds on each machine ([packaging.md](packaging.md), "The pod
packages"); `install --system --packaged --units DIR` writes that unit,
and `QuadletSpec` checks that it differs from the system install's by
those lines alone.

### Why it is made this way

- **Installed, not linked.** The units and the images are on the machine,
  and nothing refers to the checkout: it can be deleted. An earlier form
  linked a folder of the checkout into systemd's folder and built the
  images from the checkout at the first start after each boot; deleting
  the checkout then broke the pod. Plain files that the installer writes
  work on every Podman from 5.4. Template units of systemd (`name@.pod`)
  were left out: they are not needed, and were not checked for pods,
  volumes and their names on 5.4.
- **Nothing at boot; an upgrade by hand.** A pod starts on the images
  and units that the installer put there, with no network and no build.
  For a while the pods had an update at boot, a service that built the
  images again and moved them to the newest release tag of the
  repository before the pods started. The owner found it too risky and
  had it removed: a machine built and ran, unattended, whatever a tag
  held. An upgrade is now the installer run again from a newer checkout,
  by a person who has read the release's notes.
- **All or nothing.** The installer builds every image with Nix while
  the pods run, and loads each under the tag that Nix gave it, which no
  unit names. Only if all succeed is each tagged `:latest`, the units
  written, and the pods restarted; otherwise the loaded images lose their
  tag and nothing else changes. So the node always runs the version
  pinned by the same release as the store: both are built from that
  release's flake. The pods already installed in the mode are taken
  along with those named, so that every pod of a mode runs one release.
  Each image carries its release in the label `org.haskoin.pod.version`,
  which is also how the installer knows the release installed and
  refuses an older one.
- **Only what changed restarts.** Nix builds the same image from the
  same source, to the byte, so an install again of a release loads an
  image of the same id as the one that runs. The installer compares the
  image and the units of each pod with those installed, and restarts a
  pod only if one changed; it starts the others, which does nothing to
  one that runs. A first measure of the trial's image found 57 of 59
  layers the same after a change of one line of the store.
- **Built by Nix, in a container.** The owner chose Nix for the pod:
  every program built from source, pinned by the flake, its
  configuration written by Nix, more of each image shared between
  builds, and only what changed built again. Nix runs in a container,
  so that the machine needs no Nix ([The builder](#the-builder)). The
  images of the earlier form, on Ubuntu, brought their packages up to
  date at each install (`apt-get upgrade`); the Nix image changes only
  with the flake's pins, so a fix of a library reaches the pods with a
  release of the store.
- **Images and their labels.** Each image carries the label
  `org.haskoin.pod`, whose value is its network, so that the scripts find
  its older builds, which no tag names. The installer removes the older
  builds that no container uses, after it has restarted the pods.
- **Every network is a pod of its own,** with its own image, volumes and
  ports on the machine, so that all six run at once. `QuadletSpec` checks
  that no two networks share a port or a name. An earlier form
  moved a chain's pod to a test network with drop-ins, in its volumes, at
  the main network's port of the store.
- **The store is given no setting but its network.** It looks where it
  looks on any machine ([node.md](node.md)), so the pod puts things there.
  The node's data folder is mounted at the store's `~/.bitcoin`, read
  only, where `bitcoin-cli` of the store's user would look for the node's
  `bitcoin.conf`, its cookie and its blocks; the node's RPC answers on its
  default port of the pod's loopback; Valkey answers on port 6379 there.
  `NET`, in the image's environment, names the network, so that the
  store looks in its folder of `~/.bitcoin` at its default port. The store reads the cookie, the
  password that the node writes at each start, so no password is written
  in a unit.
- **One user for the node and the store.** Both nodes write their files
  readable by their owner alone, so the image runs every program as
  1001. The pods map 1001 to the user of the machine
  (`UserNS=keep-id:uid=1001,gid=1001`): the volumes' files are that
  user's, and so is a Unix socket of the store in a folder of the
  machine, which the user could not open if 1001 were one of the
  sub-ids.
- **One way to run: rootless Podman.** For a while a system install ran
  the pods in root's Podman, with a bridge network for each pod, maps of
  ids onto the system user (`UIDMap=`, `GIDMap=`), and the node's RPC
  opened to the bridge's end. The owner chose one way only: rootless,
  with pasta, even if slower, so that nothing of Podman runs as root and
  both ways of installing run the same units. A system install is now a
  user of its own, `haskoin-store` (`useradd --system
  --add-subids-for-system`, with a home in `/var/lib/haskoin-store` for
  its Podman's storage, and lingering, so that its user manager runs
  from boot), whose pods are those of a user install. The user stays as
  long as a volume holds its files: a user made later could otherwise be
  given its id, and own them.
- **The system unit.** So that the machine's `systemctl` still controls
  the pod, each network has an ordinary system unit, written by the
  installer. Its main process is `systemctl --user start --wait
  haskoin-btc-pod.service`, run as `haskoin-store` (`User=`, and
  `XDG_RUNTIME_DIR` of its user manager): it asks the user manager to
  start the pod and returns when the pod stops, so the system unit is
  active exactly while the pod is, whoever starts or stops it
  (`Type=exec`). Its `ExecStop=` stops the
  pod. It `Requires=` and comes `After=` the user manager
  (`user@UID.service`), which it would start if lingering had not. In a
  system install the pod's own unit has no `[Install]`: the system unit
  alone starts it at boot, so `systemctl enable` and `disable` of it
  decide. Seen in the VM with a small pod: start, stop, restart, a stop
  of the pod by its user's `systemctl`, which the system unit followed,
  and two reboots, one enabled (the pod ran, the system unit came after
  `user@UID.service`) and one disabled (nothing started). That form ran
  `systemctl --user --machine=haskoin-store@` as root, which needs
  systemd-machined (the package `systemd-container`, missing from the
  cloud images of Ubuntu 26.04 and Debian 13). Run as the user, it needs
  nothing more than the user manager; in the VM, with the real pods, it
  went inactive one second after the pod's stop by the user's own
  `systemctl`. On Fedora, SELinux runs a process of a system unit as
  `init_t`, which may not write to the socket of a user's bus: the
  `systemctl --user` of the unit failed with "Operation not permitted"
  (the denial is in the journal once `semodule -DB` shows the hidden
  ones). The unit gives its process the context of the user's own
  manager, `SELinuxContext=unconfined_u:unconfined_r:unconfined_t:s0`,
  which systems without SELinux ignore; seen in a machine of Fedora 45,
  enforcing.
- **The logs of a system install** are in the machine's journal, under
  each container's name (`journalctl -t haskoin-btc-store`, its
  `SYSLOG_IDENTIFIER`). `journalctl --user-unit` as root looks for root's
  own user units and finds nothing. The system unit carries no log of
  the containers: that would need a process of its own to copy them.
- **What is published.** The pod publishes the node's peer port on every
  interface, the node's JSON-RPC on `127.0.0.1` alone, since it controls
  the node, and the store's HTTP port, and nothing else; no container
  publishes a port of its own. A pod of regtest, a chain of the machine
  alone, publishes all three on `127.0.0.1`: no other machine has a
  reason to reach it. ZeroMQ, which has no password, and Valkey
  listen on the pod's loopback alone. ZeroMQ is on port 28330, which no
  network of either node uses. Inside the pod each node's RPC is on its
  network's default port, where the store looks. A node whose peer port
  on the machine is not its network's default listens on that port itself
  (`port=` of its file): a node tells its peers the port that it listens
  on.
- **The published JSON-RPC reaches the node, and no one else does.** A
  node with no `rpcallowip` listens for its RPC on `127.0.0.1` and `::1`
  alone. pasta carries the published ports, and delivers a connection to
  the pod's other address by default, where nothing listens.
  `Network=pasta:--host-lo-to-ns-lo` delivers a connection made to the
  machine's loopback to the pod's, and the node's RPC answers there, with
  no change to the node. The cookie is still needed. A published port is
  a socket that pasta holds on the machine, so a firewall treats it as
  any port of the machine.
- **Ready means ready.** Neither node tells systemd when it is ready (no
  `sd_notify` in either release), so Podman asks the node's RPC every two
  seconds until it answers (`HealthStartupCmd`), then every five minutes
  (`HealthCmd`), and tells systemd at the first answer
  (`Notify=healthy`). Both are lists (`["bitcoin-cli", ...]`), which
  Podman runs as they are: a plain line it gives to `/bin/sh`, which the
  image has not. The store, which stops at once when no node
  answers, starts after that. Valkey tells systemd itself
  (`--supervised systemd`, `Notify=true`). No unit waits for a time.
- **Let it crash.** Every container is started again five seconds after
  it stops (`Restart=always`, `RestartSec=5s`), as long as that lasts:
  the store stops when it loses Redis or its node, and comes back when
  they do. The five seconds keep a store that cannot start from hitting
  systemd's limit of five starts in ten seconds, after which systemd
  would give up until `systemctl reset-failed`.
- **A node stops slowly.** The node is given 600 seconds to write its
  caches and stop, as Bitcoin Core's own unit
  (`contrib/init/bitcoind.service`) gives it, and systemd waits 630, so
  that Podman stops it, not systemd. It starts with no limit of time,
  as that unit does: loading the index of a large chain takes minutes. A
  container stops before its pod, so the pod's own wait of ten seconds
  is over nothing.
- **The store stops on SIGINT.** GHC turns SIGINT into an exception that
  unwinds the program, and the image's stop signal is `SIGINT`, on which
  the node and Valkey stop cleanly too. The
  program handles SIGTERM the same way (`stopOnTerminate` of
  `Haskoin.Store.Startup`), for a store that systemd runs directly.
- **Valkey keeps nothing on disk, and has no volume.** What the store
  keeps there, the fleet's tip, the mirror of the node's mempool and the
  cache of extended public keys, is rebuilt when Valkey starts empty: the
  tip from the store's database, the mempool from the node, the cache as
  requests ask. Its file, which Nix writes, says so (`save ""`,
  `appendonly no`). A snapshot would bring back an older state, which could
  make the store answer from behind what it already showed
  ([one-fleet.md](one-fleet.md), "The fleet only moves forward"). An
  empty Valkey makes the store stop and start again, then work.
- **Valkey can be left out.** No unit requires it, and the store only
  wants it: `systemctl mask` of its service leaves it out, and the store
  is given another Redis by `REDIS_URL` in a drop-in: the one setting of
  the pod that is the user's and not Nix's, since only the user knows it.
  The image is the same with Valkey or without it, so the choice needs
  no build: an image of its own without Valkey would save Valkey's few
  megabytes, and cost a second image to build and keep for each
  network. A Redis on the
  machine's own loopback is not the pod's `127.0.0.1`: pasta forwards a port of the pod's loopback to the machine's
  (`-T,6379` added to the pod's `Network=` in a drop-in), and the store
  finds it where it looks by default.
- **The uninstaller keeps the data.** A synced chain is days of work, so
  the volumes go only with `--data`. It removes only the files that start
  with the installer's line, and the user's drop-in folders only with
  `--data`. Every step tolerates what is already gone, so it finishes a
  half-made install, and runs from any checkout. With the last pod of a
  mode go what the installer made for its builds: the builder's image
  and the volume `haskoin-nix`, unless they were there before its first
  install (the file `made` of `~/.local/share/haskoin-pod/` or
  `/var/lib/haskoin-store/.local/share/haskoin-pod/` names what it made),
  with that folder. A volume of `nix/run`'s stays.
- **The node: what the store needs, a plain peer, and nothing more.** The
  owner asked for a node without frills, and its options in a file that
  Nix writes, not on its command line. `nix/settings.nix` names every
  option, on or off, even where the node's default agrees, so that a new
  default changes nothing; what differs between the nodes is in its
  table `chains`. The flake's nodes are compiled lean, with the wallet
  kept for the tests; the file turns the wallet off. Each option was
  taken from `bitcoind -help -help-debug` of the pinned version (Bitcoin Core 32.1, Bitcoin Cash Node
  29.2.0), and seen to work: with them, `getindexinfo` lists the index of
  coin statistics alone, `getnetworkinfo` no longer offers `BLOOM`
  (Bitcoin Cash Node serves Bloom filters by default), and the log has no
  line of Tor's control port and no mapping of the port; without them,
  Bitcoin Core probed `127.0.0.1:9051` every few seconds and mapped its
  port on the router by PCP. Bitcoin Core 32 has no UPnP, Bitcoin Cash Node
  has no I2P, CJDNS, block filters or index of spenders: an option that a
  node does not know stops it. `QuadletSpec` checks that the units give
  the node its file and its data folder alone; `scripts/pod-test` asks
  the running nodes for their indexes, their ZeroMQ topics, their wallet
  and their services, and fails if a node logs an option refused or
  ignored, Tor, or a mapping. An upgrade writes the new release's units
  with its images, so a node always runs with the options of its own
  release.
- **`REPLACE_OLD_DATABASE`, only when asked.** `install
  --replace-old-database` writes it into the store's unit (a line of the
  template that starts with `@replace@`), so that a release whose
  database the store cannot convert deletes it and builds it again from
  the node's files rather than refuse to start. An option of the
  installer rather than a drop-in: one word at the upgrade that needs
  it, and gone at the next install without it. Without it, the store
  refuses such a database and says why, as anywhere else.
- **The database checked before the swap.** Each image carries, as the
  labels `org.haskoin.pod.database.current` and `.oldest`, the version of
  the database that its store writes and the oldest that it opens
  (`containers/pod/database`, which `Haskoin.Store.Database.VersionSpec`
  checks against `currentVersion`). Without `--replace-old-database`,
  the installer refuses a new image whose store does not open the
  database that the store of the running image writes, after the build
  and before it changes anything: the pods run on. An image without these
  labels, of a build before them, counts as one that does not open it.
- **An image from a file.** `install --image FILE NETWORK` takes the
  place of the build (step 2) with `podman load` of an archive, and then
  does what an install does after its build, for that network alone: the
  checks of its label `org.haskoin.pod` (the network), of the release (not
  older than the running image's) and of the database, then the units, the
  swap and the restart. It is the installer of the pod packages, which
  carry the archive, so that a package installs with no Nix and no
  network and the package's signature covers every byte that runs. Root
  opens the file and gives it to Podman on its input, so a file that
  `haskoin-store` cannot read is no obstacle. `containers/pod/archive`
  writes the archives at a release: the streams of `nix_build`,
  compressed in the builder with the xz of the pinned nixpkgs, `-9` with
  a block size of 64 MiB. Checked: two runs on one commit gave one
  SHA-256, xz gave the same bytes with 2 and 8 threads, and `podman load`
  reads the file. xz rather than zstd or gzip: of the image of `btcreg`
  (216 MB as a tar), xz `-9` made 42 MB, zstd `-19` 50 MB and gzip `-9`
  71 MB; it unpacks in under 2 s, and Podman reads all three.

### Which Podman

Podman 5.4 or later. What the units use, and the release of Podman that
brought it (its release notes):

| What | Podman |
| --- | --- |
| `.pod` units, drop-in folders, `Notify=healthy`, `StopTimeout=` of a container | 5.0 |
| `UserNS=` of a pod | 5.3 |

Quadlet's dry run accepted the units of both ways, for every network,
in 5.4.2 (Debian 13), 5.7.0 (Ubuntu 26.04) and 6.2.1 (Fedora 45). Nothing newer than what
Ubuntu 26.04 ships is used: `StopTimeout=` of a pod, which came in 5.7,
is left out, since the containers stop before the pod.

### Traps

- **A health command given as a line runs in `/bin/sh`.** The image has
  no shell, so `HealthCmd=bitcoin-cli ...` failed at every try, with no
  output, and the node stayed "starting" for ever. A list in the form of
  JSON runs the program itself.
- **A file of the Nix store in an image is a layer of its own**, among
  those of the packages: the network's files linked from the store made
  every layer above them the network's, and nothing was shared between
  networks. They are copied into the last layer.
- **A program of GHC stopped as the first process of a container exits
  with 255.** On `UserInterrupt` the runtime of GHC sends SIGINT to
  itself again, to die by it; the first process of a namespace ignores
  it, and the runtime then exits with 255, which systemd took for a
  failure at each stop of the pod. The store now ends a stop asked for
  with 0 (`main`, `app/Main.hs`).
- **`podman top` names the user by its id** (`1000`, not the name), as
  the user namespace sees it.
- **No `cat` in the image.** A test or a person reads a file of a volume
  on the machine (`podman volume inspect` names its folder), and a file
  of the image with `podman cp`.

- **An empty argument of `Exec=` drops the rest of the line.**
  `--save ""` gave `--save` and nothing after it. Valkey's `--save` with
  no value, last on the line, means no snapshot, which is what the unit
  needs.
- **An empty value clears a list**, as in systemd: `PublishPort=` in a
  drop-in removes the pod's ports, and the lines after it are the new
  list. A key that takes one value, such as `Exec=`, takes the last one.
- **`systemctl enable` and `disable` refuse a service that Quadlet
  wrote** ("transient or generated"). The pod starts at boot because its
  unit says `WantedBy=` in `[Install]`; a drop-in with an empty
  `WantedBy=` takes that away (checked with `systemctl
  list-dependencies default.target`).
- **A test or a script must run Podman as the user of the pods**: for a
  system install, `haskoin-store`, from a folder that it can read
  (`runuser -u haskoin-store` in the scripts, with `XDG_RUNTIME_DIR` of
  its user manager). `sudo podman ps` shows root's containers, which are
  none.
- **An interrupted `podman build` leaves its working containers**, which
  `podman ps --all --external` shows and which keep their images in use:
  `podman rm --force` them by their id.

### What was run

Measured on 8 December 2026, with Podman 6.2.1 on Fedora 45 and 5.7.0
in the Ubuntu 26.04 VM of `ci-local`, on the forms that came before
this one (root's Podman for `--system`, then an update at boot):

| What | Time |
| --- | --- |
| A first install of one chain's pod: four images, the store compiled | 25 to 32 minutes, two builds at once on one machine |
| A build again of the same release: four images from the cache, each with a fresh `apt-get upgrade` layer | 48 to 92 seconds |
| `scripts/pod-test`, both regtest pods, from nothing to nothing, in the VM of `ci-local` (8 cores, alone) | 39 minutes, before the dependencies' layer left the version out |

On those forms the VM showed: the node and the store running as
`haskoin-store`, a store on a Unix socket answering on it, a store
waiting while its Valkey was masked, the storage of Podman keeping its
size from one build to the next (6.9 GB for one chain, with the cache),
and the uninstaller with `--data` leaving nothing behind; the RPC was
never reached from another machine, and a port of rootless Podman was
opened by `ufw allow`.

Of the present form, a system install of rootless pods with a system
unit each, the VM showed, by hand: the system unit with a small pod of
an Ubuntu image (start, stop, restart, a stop of the pod by its user's
`systemctl` followed by the system unit, a reboot enabled and one
disabled); and the installer of this form on images that stand in for
the real ones (the user made, lingering on, the images built as
`haskoin-store`, the units and the system units written and enabled, a
second install restarting both pods, the uninstaller disabling the
system unit). `scripts/pod-test`, in either way, has not been run on
this form: the owner deferred it.

## Which Redis: the user's or the machine's

`chooseRedis` (`Haskoin.Store.RedisChoice`) decides, and does nothing
else: no write, only a probe of the default port. In order:

1. **A Redis that the user set** (`--redis-url`) is used as set, and not
   probed.
2. **A Redis on the default port**: something accepts a connection on
   `127.0.0.1:6379`, or, when that is refused, on `[::1]:6379`. It is
   asked `PING`, and used if it answers `+PONG` (tested on both
   addresses, with Valkey).
3. **Nothing there**: both connections refused (or the machine has no
   `::1`). The store does not start (`RedisMissing` of
   `Haskoin.Store.Resolve`), and its error names `--redis-url` and the
   README's section "Running in a Podman pod" (tested).

Anything else on the default port is an error that says what to do,
never a guess:

| What the default port does | Error | Tested with |
| --- | --- | --- |
| answers, and not as Redis | `DefaultNotRedis`, with its first line | a server that sends an SSH banner |
| demands a password | `DefaultNeedsCredentials`: set the address with them | Valkey with `requirepass` |
| answers `PING` with another error | `DefaultRefusedPing` | not tested |
| accepts and says nothing for 5 s | `DefaultSilent` | a server that never answers |
| fails otherwise than refused | `DefaultUnreachable` | not tested |

The wait of 5 seconds is Redis's and Valkey's own `busy-reply-threshold`
(formerly `lua-time-limit`): after it, even a server that runs a long
script answers its other clients, with `BUSY`.

Unix sockets are not looked at. A distribution's Redis or Valkey may
listen on one (`/run/redis/redis-server.sock`, `/run/valkey/valkey.sock`)
and on no port: set it as the store's Redis to use it.

### Sharing a Redis with other programs

Finding a Redis on the default port means that the store may share it.
What the store's code does there (read, not tested against a shared
server):

- Every key and its two pub/sub channels (`fleet:built` and
  `fleet:cleared`) are under the prefix `hs3:NETWORK:` (`cachePrefix`),
  and nothing writes outside it.
- Nothing calls `FLUSHDB`, `FLUSHALL`, `SCAN`, `CONFIG` or the commands of
  persistence. It uses database 0 unless the address names another.
- Nothing walks the keyspace. The emptying of the pool and of the cache
  (the `!WIPE` step of `atomic.lua`) deletes the keys of an index that
  the same script keeps, one set for `pool:` and one for `fx:`, under
  `hs3:NETWORK:areas:` (`docs/concurrency.md`, "The index of an area").
  What it costs depends on the store's keys, and not on what else the
  database holds.
- The store does not set the eviction policy. It refuses a server whose
  policy may evict keys with no expiry (`allkeys-*`), whatever its
  `maxmemory` now, since the store's keys have none (`evictionProblem` of
  `Haskoin.Store.Startup`, read from `INFO memory`).
