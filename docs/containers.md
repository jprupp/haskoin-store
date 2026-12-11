# The images, the pod that runs them, and which Redis

A store needs two programs beside it: a full node, which it follows, and
a Redis, where it keeps the data of its fleet. It starts neither. This
page says what the repository gives to run them and the store itself:
the Podman pod that `containers/pod/install` installs to run all three
under systemd, from one image a network that Nix builds; the images of
the nodes and of Valkey that the tests run, built by Nix and published on
ghcr.io; and which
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
   upgrade is the installer run again, by hand. For one user, the pods
   run in that user's rootless Podman and systemd. For the whole machine
   (`--system`), they run in root's Podman as units of the machine's own
   systemd, the way Podman documents system services, and the programs
   inside them run as the system user `haskoin-store`, never as root.
3. A pod's three containers run one image of its network, which Nix
   builds from the repository's flake: the store, Valkey, the network's
   node, and their configuration files, which Nix writes from one table
   of settings. On x86-64 the installer pulls the release's image from
   ghcr.io, by digest, as the maintainer built and published it ("Pulled,
   not built", below; README, "Checking the image", says how anyone can
   check it). Elsewhere, or with `--build`, Nix builds it on the machine
   in a rootless container of the image `docker.io/nixos/nix`, with its
   store in the Podman volume `haskoin-nix`, downloading the packages of
   a release from the project's binary cache, each checked against a
   pinned key, and compiling what it lacks. The machine needs Podman and
   nothing else.
4. Each program is given the path of its file and its data folder, and
   nothing more. The store is given no setting but its network, and
   finds the node and Valkey where it looks on any machine.
5. The tests run four small images, built by Nix and published on
   ghcr.io: Bitcoin Core, Bitcoin Cash Node, Valkey and the test tools.
   `containers/test-images` names each by its digest. The pod does not
   use them.
6. No program runs as root of its container.

## Words used here

| Word | What it means here |
| --- | --- |
| **container** | A program run by Podman in a filesystem of its own, from an image. |
| **image** | The filesystem that a container starts from: built by Nix, for the tests and for the pod. |
| **layer** | One package of the Nix store in an image. A layer is a file that a registry stores once. Podman keeps each layer once, and reuses it in every image whose layers below it are the same. |
| **pin** | A value that the repository fixes for good: the node's version and the SHA-256 of its archive, the digest of a published image, the commit of nixpkgs in `flake.lock`. |
| **pod** | A group of containers that share one network, so that each reaches the others on `127.0.0.1`. |
| **volume** | A folder that Podman keeps apart from any container, and mounts into those that name it: where state lives. |
| **unit** | A file that tells systemd how to run a service. A **Quadlet unit** (`.pod`, `.container`, `.volume`, `.network`) is one that Podman's Quadlet turns into a systemd service when systemd reloads. |
| **drop-in** | A file of a folder named after a unit with `.d` added, which is read after the unit and changes some of its lines. |
| **rootless Podman** | Podman run by an ordinary user, whose containers get that user's ids and sub-ids, never root's. |
| **rootful Podman** | Podman run by root. Its own processes (Podman, its monitor `conmon`, the network helpers) run as root; a container's programs run as whatever user it is given. |
| **a user install**, **a system install** | The two ways of installing: pods of the user who runs the installer, in that user's rootless Podman and systemd; or, with `--system`, pods of the machine, in root's Podman and the machine's systemd, whose programs run as the system user `haskoin-store`. |
| **system user** | An account for a service, not a person: no password, no login shell, no home, an id below those of people (under 1000). |
| **user manager** | The systemd of one user (`systemctl --user`), which runs that user's units; **lingering** keeps it running from boot with no one logged in. A user install needs it; a system install does not use one. |
| **sub-ids** | The ranges of user and group ids that `/etc/subuid` and `/etc/subgid` give a user, for the users inside its rootless containers. A system install needs none. |
| **pasta**, **bridge** | Two ways for a pod to reach the network. pasta, a program of the user, copies traffic between the machine and a rootless pod. A bridge is a virtual network of the kernel that root's Podman makes (with its helper netavark); the pod gets an address on it and the machine forwards the published ports to it. |
| **the builder** | The container of `docker.io/nixos/nix` in which the installer runs Nix. |

## The files

```
containers/
  README.md                       what the files are, and how to run a test image
  test-images                     the tests' images on ghcr.io: tag, digest, content ID
  pod/install, pod/uninstall      install and remove the pods of networks
  pod/archive                     writes the image of a network as a file, for the pod packages
  pod/images                      the pod images on ghcr.io: release, digest, content ID, written by publish-images pod
  pod/networks                    the table of the networks: their ports
  pod/units/                      the templates of the units of a pod
  pod/common.sh                   what the scripts share, the build among it
  pod/nix-cache                   the address and the key of the binary cache
  pod/database                    the versions of the database that the release opens
nix/pod.nix                       the image of each network's pod
nix/test-images.nix               the four images of the tests
scripts/publish-images            builds the tests' images and the pod's, and publishes them on ghcr.io
packaging/nodes/releases          the nodes' versions and archive SHA-256s, for the node packages
nix/settings.nix                  the files of the node and of Valkey, from the table
scripts/pod-test                  the test of the pods, for real
scripts/publish-nix-cache         writes the binary cache of a release
```

A node's test image runs `bitcoind` with its data directory at `/data`:

```sh
podman run --volume bitcoin-data:/data "$(awk '$1 == "bitcoin-core" {print $3}' containers/test-images)"
```

Arguments after the image replace the default ones (`-datadir=/data
-printtoconsole=1`). The store needs more of the node than its defaults:
its ZeroMQ topics, and `-coinstatsindex=1` for a bootstrap (the README,
"The node"). Valkey's image runs `valkey-server`, which keeps its
snapshot in `/var/lib/valkey`.

## What is pinned, and what is trusted

The pod's image is pinned by the flake: nixpkgs and the owner's
libraries by their commits in `flake.lock`, each Hackage package by the
hash of its archive, and each node by the hash of its source
([nix.md](nix.md), "The flake" and "The nodes"). The builder's image is
pinned by the digest of its index of architectures in
`containers/pod/common.sh`. What follows is of the images of the tests
and of the node packages.

| What | How it is fixed | Who vouches for it |
| --- | --- | --- |
| A test image | Its digest on ghcr.io, in `containers/test-images` | The digest itself |
| What is in it | Its content ID, which anyone can compute from the source (below) | The build by Nix, which is the same bit for bit anywhere |
| The node's release archive | SHA-256 of the archive, for each node and architecture, in `packaging/nodes/releases` | Us (below) |

The tests' images hold the nodes that the flake builds from source, the
same as the pod's, so no archive is downloaded for them. The release
archives are pinned for the node packages (`packaging/build`,
[packaging.md](packaging.md), "The nodes"), which hold the project's own
binaries. The hash of an archive was checked against the signed checksums
of the release when it was pinned. No signature is checked at the build,
and nothing is built from source there: the owner chose a hash checked
once, by hand, against the signatures of the release's builders, over a
check of signatures at every build.

Where the archives come from:

- **Bitcoin Core**: `https://bitcoincore.org/bin/bitcoin-core-32.1/`, the
  project's own site, by a versioned URL.
- **Bitcoin Cash Node**: the project's own site has no versioned folder
  for 29.2.0 (`download.bitcoincashnode.org/releases/` stops at 29.1.0;
  29.2.0 is only under `latest/`, which moves with the next release). So
  the build uses the versioned URL that the project's download page links
  to, on its GitHub releases. The pinned hash guards either.

## The tests' images

`nix/test-images.nix` builds four images, each a program and what it
links to, and nothing else: `bitcoin-core`, `bitcoin-cash-node`, `valkey`
and `tools` (`openssl`, `curl` and `sleep`, for the test of HTTPS). Each
package is a layer of its own, so the images share the layers of common
packages, and a machine downloads each once. Every file has the same date
and the layers come in the same order, so a build gives the same image,
bit for bit, anywhere. No program runs as root of its container.

`scripts/publish-images test` builds them on the maintainer's machine and
publishes them as `ghcr.io/jprupp/haskoin-test-NAME`, with layers
compressed with zstd at level 19: 59 MB to download for all four.
Nothing builds or pushes images in CI. A tag, once published, never
changes: a new version of a program is a new tag in `nix/test-images.nix`.
The script writes `containers/test-images`: for each image its name, tag,
reference by digest, and content ID.

The content ID is the SHA-256 of the image's configuration, which names
the SHA-256 of every uncompressed layer, written as canonical JSON. It is
the same for the image that Nix built and for the one on ghcr.io. To check
a published image against the source, run the commands in the header of
`scripts/publish-images`.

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

### Pulled, not built

On x86-64 the installer does not build. `scripts/publish-images pod`,
run by the maintainer before a release (release.d/README.md, "The images
of the pods"), builds each network's image with Nix
and pushes it to `ghcr.io/jprupp/haskoin-pod-NETWORK`, then writes the
table `containers/pod/images`: the commit, and for each network its
release, its reference by digest and its content ID. In step 2,
`containers/pod/install` pulls each image by that digest when the table
is of this release and, in a git checkout, nothing but the table has
changed since its commit. It builds as below in every other case: on
ARM and other processors, and with `--build`, `--no-cache`, `--host-nix`
or `--nix-option`. `containers/pod/setup` says which it will do.
`scripts/pod-test --pulled` tests the pulled install. The table is not
among the files that the image is built from, so the release's tag, on
the commit that adds the table, builds the very image that was published
(README, "Checking the image").

### The builder

When it builds, `containers/pod/install` runs Nix in a rootless container of the image
`docker.io/nixos/nix`, pinned in `common.sh` by the digest of its index
of architectures, with the volume `haskoin-nix` at `/nix`. The first
time, Podman fills the empty volume with the image's own `/nix`. The
same volume serves `nix/run`, so that a person who works on the store
and installs a pod builds once. In order:

1. The files of the checkout that git tracks, as they are in the
   working tree (without git, every file but the work folders of
   builds), are copied into a folder of the installer's
   (`~/.local/share/haskoin-pod/build`, or `/var/lib/haskoin-pod/build`
   for `--system`, given to the person who builds), mounted read only at
   `/src` of the builder. Nix reads it as the flake `path:/src`: the files that a git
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

A pod for the whole machine builds in the rootless Podman of the person
who runs `sudo` (`SUDO_USER`), with that person's volume `haskoin-nix`,
and the images are then loaded into root's Podman. The builder needs
Nix's sandbox, which needs four options that loosen a container
(seccomp off, no SELinux label, the system's paths unmasked, the
capability `SYS_ADMIN`): harmless in a rootless container, whose root is
the person, but close to root's own power in a container of root. So
`install --system` refuses to run as plain root with no `SUDO_USER`,
unless it is given `--host-nix` (the machine's Nix) or `--image FILE`
(an archive, as the pod packages do). That person needs a working
rootless Podman: sub-ids, and pasta for the downloads.

`--host-nix` builds with the machine's Nix instead, in its store, with
the same settings less those that its daemon refuses from a user that it
does not trust; the images are the same. On NixOS the pod for the
machine is the flake's module `nixosModules.pod`, which builds the image
in the machine's store too; the default there is no pod, the store, its
node and Valkey as services of the machine ([nixos.md](nixos.md)).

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
them), takes their closure and the cabal2nix files, and what their build
used that the volume holds (the Haskell libraries that the flake
compiles, and their sources: a developer's build of the store from a
release's checkout then compiles nothing else), asks cache.nixos.org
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

- **The pod.** The image runs every program as the user `haskoin`,
  1001, which owns `/data` and `/home/haskoin` in it. Both nodes write
  their block files readable by their owner alone, and the store reads
  them, so the node, Valkey and the store run as one user. A user
  install maps 1001 to the user of the machine
  (`UserNS=keep-id:uid=1001,gid=1001`). A system install gives every
  container the ids of the system user `haskoin-store` instead (Quadlet's
  `User=` and `Group=`, written by the installer into the drop-in
  `haskoin-NETWORK-.container.d/user.conf`), with no user namespace: the
  ids inside are the ids on the machine, so `ps` on the machine shows
  `haskoin-store`. Its volumes are mounted with `U`, by which Podman makes
  a volume the container user's (podman-run(1): "If the container needs a
  writable mounted volume by a non root user inside the container, use
  the U option"). The image was checked to run under an id given from
  outside: nothing in it needs 1001 but the ownership of folders that the
  volumes cover.
- **The images of the tests.** The node runs as the user `bitcoin`,
  with the fixed ids 1001 and 1001, which owns `/data`; Valkey as the
  user `valkey` of its package. None runs as root of its container
  (set in `nix/test-images.nix`). The tests run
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

The images of the tests: `ghcr.io`, for the four images, 59 MB the
first time. Nothing is built.

## The tests

`Haskoin.Store.Integration.Image` reads `containers/test-images` into the
test program when it is compiled, and podman-test pulls each image by its
digest the first time a test needs it. Podman keeps it for the next run.
The nodes of the tests run the image's `bitcoind` with their own
arguments, and their Valkeys the image's `valkey-server`. The test of
HTTPS runs `openssl` and `curl` in the `tools` image.
`Haskoin.Store.ContainersSpec` checks the table.

## Upgrading the pinned node

1. Take the new release's checksums file, and check its signatures: for
   Bitcoin Core, `SHA256SUMS` and `SHA256SUMS.asc` against the keys of
   `bitcoin-core/guix.sigs`; for Bitcoin Cash Node, the signed
   `SHA256SUMS` of its announcements against
   `contrib/gitian-signing/pubkeys.txt`.
2. Change the version and the two SHA-256 hashes of the node in
   `packaging/nodes/releases`, and the URL in `packaging/build` if the
   project moved it.
3. Move the pod's node with it: `bitcoindPin` in `flake.nix`, or the
   version and hash of the source in `nix/bitcoin-cash-node.nix`
   ([nix.md](nix.md), "The nodes").
4. Raise the tag of the node's test image in `nix/test-images.nix`, then
   run `scripts/publish-images test`. It publishes the new image and
   rewrites `containers/test-images`.
   `scripts/check-nix-pins` fails while the flake, that file and
   `packaging/nodes/releases` differ.
5. Run `haskell-dev test Containers`, then the whole suite: the tests pull
   the new image and run every node test on it. Then `scripts/pod-test`,
   for the pod's node.

## The pod

`containers/pod/install` installs a pod of the node, Valkey and the store
for each network named, in Quadlet units that systemd runs, and
`containers/pod/uninstall` removes them. How to use them is the README's
"Running in a Podman pod"; this section says how they are made, and why.

### The units

The installer writes, for a network, `btc` here:

| Unit | systemd service | What it does |
| --- | --- | --- |
| `haskoin-btc.pod` | `haskoin-btc-pod` for one user, `haskoin-btc` for the machine (`ServiceName=`) | Makes the pod: its user namespace (one user), its network, and the three ports it publishes. Starts at boot (`WantedBy=default.target` for one user, `multi-user.target` for the machine), and starts the containers that join it |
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
`@NAME@` of a template is a value of the table. A line that starts with
`@user@` is written for a user install alone, one that starts with
`@system@` for a system install alone, and those that start with
`@boot@`, the pod's `[Install]`, unless `--no-boot` (Fedora's packages).
Every unit
starts with the line `# Written by containers/pod/install of
haskoin-store.`, by which the uninstaller tells the installer's files
from the user's. `install --units DIR` writes them into a folder and does
nothing else: `QuadletSpec` checks them so, in both ways.

What differs between the two ways is a few lines: the user install's
pod has `UserNS=keep-id:uid=1001,gid=1001` and
`Network=pasta:--host-lo-to-ns-lo`; the system install's has
`ServiceName=haskoin-btc`, its volumes are mounted with `U`, its node
lets the bridge's gateway in on its RPC, and it has one file more, the
drop-in `haskoin-btc-.container.d/user.conf` with `User=` and `Group=`
of `haskoin-store` (a drop-in folder whose name ends in a dash applies to
every unit whose name starts so: podman-systemd.unit(5)). The units of a
system install go to `/etc/containers/systemd/`, where Quadlet reads an
administrator's units for root. A pod package ships the same units in
`/usr/share/containers/systemd/`, where Quadlet reads a distribution's,
without the drop-in, which names ids of the machine and is written by the
package's script into `/etc/containers/systemd/` ([packaging.md](packaging.md),
"The pod packages"). `QuadletSpec` checks all of it.

### The layouts

A pod runs all three programs, or leaves Valkey out (`install --redis`),
or the node and Valkey (`--node-rpc` too): [docs/installing.md](installing.md#the-three-layouts-of-a-pod)
says how to choose. The units are the same in every layout, so a pod
package's serve all three; the installer adds drop-ins of its own, each
named `layout.conf` and marked with its first line, in the folder where
it puts the ids' drop-in (`/etc/containers/systemd/` for the machine's
pods, a package's too):

| Drop-in | In which layout | What it does |
| --- | --- | --- |
| `haskoin-btc-valkey.container.d/layout.conf` | redis, store | `ConditionPathExists=!/`: the service is skipped |
| `haskoin-btc-node.container.d/layout.conf`, `haskoin-btc-node.volume.d/layout.conf` | store | The same, for the node and its volume |
| `haskoin-btc-store.container.d/layout.conf` | redis, store | `EnvironmentFile=` names `secrets.env` beside it; for the store alone, the store's volume and the node's blocks folder (`:ro`) in place of the node's volume (an empty `Volume=` clears the unit's), and `NODE_BLOCKS` |
| `haskoin-btc.pod.d/layout.conf` | store | Publishes the store's port alone (an empty `PublishPort=` clears the pod's three) |

**Why a condition, not a mask or a removed unit.** A unit whose condition
fails is skipped, not failed, and a unit that requires it starts all the
same (systemd.unit(5), "Conditions and Asserts"): the store keeps
`Requires=` of the node. systemd cannot take a dependency away in a
drop-in, so without the condition the store's unit would need changing,
and a package's units cannot be. A Quadlet unit cannot be masked by a link
to `/dev/null` (Quadlet refuses it: no image), and a unit removed from a
package comes back at its upgrade. The root folder always exists, so the
condition never holds.

**The passwords.** `secrets.env` holds `REDIS_URL` and, for the store
alone, `NODE_RPC`, with the passwords from the files of `--redis-auth`
and `--node-rpc-auth` (the node's user and password percent-escaped, as
the store reads them; Redis's must be letters, digits and `-._~`, which a
URL of Redis takes as they are). It is written with mode 600, and Quadlet
ignores it: only files ending in `.conf` are drop-ins. No password is on a
command line or in a unit, which any user can read; the store never
shows the values of `REDIS_URL` and `NODE_RPC` in its errors.

**Kept, and checked.** The drop-ins are the record of the layout: an
install without a layout option reads them (the blocks folder from the
store's `Volume=` line), writes them again, and copies `secrets.env`; one
with an option replaces them all. A changed layout restarts the pod, as a
changed unit does. The uninstaller removes them, and the firewall of a
system install opens no peers' port for the store alone. `QuadletSpec`
checks each layout through `install --units` (that the drop-ins skip what
they must, the volumes and ports, the passwords in `secrets.env` alone,
mode 600, the layout kept and taken away, the refusals); `quadlet
-dryrun` on such a folder shows the services that systemd gets.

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
  readable by their owner alone, so every program runs as one user. A
  user install maps 1001 to the user of the machine
  (`UserNS=keep-id:uid=1001,gid=1001`): the volumes' files are that
  user's, and so is a Unix socket of the store in a folder of the
  machine, which the user could not open if 1001 were one of the
  sub-ids. A system install runs every program as `haskoin-store`
  ([Users](#users)); the owner chose one account for the three, the
  simplest, and the store's mount of the node's files stays read only.
- **Two ways, each Podman's own.** For one user, rootless Podman in
  the user's systemd, with pasta: Podman's standard way for a person. For
  the machine, rootful Quadlet in the machine's systemd, which is how
  podman-systemd.unit(5) describes system services ("Podman rootful unit
  search path": `/etc/containers/systemd/` for an administrator's files,
  `/usr/share/containers/systemd/` for a distribution's), with the
  programs inside run as a non-root user. The owner asked not to go
  beyond what Podman supports: "If Podman for system services would
  recommend running the service as rootful and then using a service
  inside the container that is not running as root and nothing else,
  that's fine for me."
- **What differs in security.** In a user install, nothing of the pod
  runs as root: a program that broke out of its container would be the
  user, an unprivileged account. In a system install, Podman's own
  processes (Podman as it starts the pod, `conmon`, which watches each
  container, the first process of the pod, `catatonit`, and the network
  helpers) run as root, as for every rootful container; the node, Valkey
  and the store run as `haskoin-store`, with no capabilities and no new
  privileges, so a program that broke out would be that system user, not
  root, unless it also broke the kernel or Podman. The second is the
  usual shape of a system service in containers; the first gives away
  less.
- **No user namespace, no sub-ids.** Podman's default for rootful
  containers is to share the machine's ids (podman-run(1), `--userns`:
  "Otherwise, `--userns=host` is assumed"). `--userns=auto` would give
  each container ids of its own, but needs a range for the user
  `containers` in `/etc/subuid` and `/etc/subgid`; Podman documents it
  as an option, not as the recommended way for a system service. The
  owner chose the simplest: none, and nothing added to `/etc/subuid`.
- **The system user.** `haskoin-store` is made by `useradd --system`
  (or the package's `sysusers.d` file): no home, no shell, an id that
  the system's range gives (under 1000, so it cannot be a person's).
  Quadlet does not take a user for the service ("Quadlet units do not
  support running as a non-root user by defining the User, Group, or
  DynamicUser systemd options": podman-systemd.unit(5)): the user is
  given to the containers, by `User=` and `Group=` of `[Container]`. The
  user stays as long as a volume holds its files: a user made later could
  otherwise be given its id, and own them.
- **The machine's systemd, nothing between.** The pod's service is
  `haskoin-btc.service` (the `.pod`'s `ServiceName=`, checked on Podman
  5.4.2), so an administrator types `systemctl start|stop|restart|status
  haskoin-btc` and `journalctl -u haskoin-btc-store`. Quadlet applies a
  unit's `[Install]` itself, and `systemctl enable` and `disable` refuse
  the services it writes ("Enabling unit files" of
  podman-systemd.unit(5)): the pod starts at boot because its unit says
  so, and a drop-in with an empty `WantedBy=` takes that away (or, the
  other way, a drop-in with `[Install]` adds it: Fedora's packages).
- **The logs** are in the machine's journal, under each container's
  service: `journalctl -u haskoin-btc-store`, as for any service.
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
  alone. For one user, pasta carries the published ports, and delivers a
  connection to the pod's other address by default, where nothing
  listens. `Network=pasta:--host-lo-to-ns-lo` delivers a connection made
  to the machine's loopback to the pod's, and the node's RPC answers
  there, with no change to the node. For the machine, the pods are on a
  bridge of their own, `haskoin-store` (10.89.88.0/24), and a connection to
  the port published on the machine's `127.0.0.1` arrives at the pod's
  address on the bridge, from the bridge's gateway, 10.89.88.1. So the
  system install's node also listens on every address of its pod
  (`-rpcbind=0.0.0.0`) and lets in that gateway alone
  (`-rpcallowip=10.89.88.1`). The pod's address is reachable only from the
  machine itself and its other containers on that bridge, and the cookie
  is still needed. The owner chose a bridge for the machine and pasta
  for one user, who cannot have a bridge.
- **What the firewall sees.** For one user, a published port is a socket
  that pasta holds on the machine, so a firewall treats it as any port of
  the machine. For the machine, nothing listens on the published port:
  netavark, Podman's network helper, adds rules to the kernel's firewall
  (nftables, its own table `netavark`) that send the port to the pod
  (destination NAT), and that let the pod's traffic out (masquerade). See
  [The firewall of a system install](#the-firewall-of-a-system-install).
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
  machine's own loopback is not the pod's `127.0.0.1`. For one user,
  pasta forwards a port of the pod's loopback to the machine's
  (`-T,6379` added to the pod's `Network=` in a drop-in), and the store
  finds it where it looks by default. For the machine, the pod reaches
  the machine at the bridge's gateway, 10.89.88.1, where that Redis must
  listen, and `REDIS_URL` names it. A Valkey bound there needs
  `net.ipv4.ip_nonlocal_bind=1`, else it fails at boot: the bridge exists
  only while a pod runs, and Valkey starts before the pods (tested by
  `pod-layouts`, [testing.md](testing.md)).
- **The uninstaller keeps the data.** A synced chain is days of work, so
  the volumes go only with `--data`. It removes only the files that start
  with the installer's line, and the user's drop-in folders only with
  `--data`. Every step tolerates what is already gone, so it finishes a
  half-made install, and runs from any checkout. With the last pod of a
  mode go what the installer made for its builds: the builder's image
  and the volume `haskoin-nix`, unless they were there before its first
  install (the file `made` of `~/.local/share/haskoin-pod/` or
  `/var/lib/haskoin-pod/` names what it made, and as whom), with that
  folder. A volume of `nix/run`'s stays. With the last pod of a system
  install goes the user `haskoin-store`, once no volume of the pods is
  left.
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

`ServiceName=` of a pod, a drop-in folder ending in a dash read from
another folder of the search path, `User=` and `Group=` written as
`--user UID:GID`, and the volume option `U` were checked with Quadlet's
dry run of 5.4.2. Quadlet's dry run accepted the units of both ways, for
every network, in 5.4.2 (Debian 13), 5.7.0 (Ubuntu 26.04) and 6.2.1
(Fedora 45). Nothing newer than what
Ubuntu 26.04 ships is used: `StopTimeout=` of a pod, which came in 5.7,
is left out, since the containers stop before the pod. For the same
reason the network unit of a system install names its bridge with
`Options=com.docker.network.bridge.name=haskoin-store`, not with
`InterfaceName=`, which the Quadlet of Podman 5.4.2 refuses ("unsupported
key"; the VM test of Debian 13 found it, 10 Dec 2026).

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
- **SELinux (Fedora).** The builder runs with `label=disable`: Nix's
  sandbox needs it among its four options, and it lets the builder read
  the copy of the source, a folder of the machine, without relabelling it
  (`:Z` would relabel the installer's folder for one container). The
  stream of an image is run the same way, since its script and layers are
  in the volume. The pod's own containers keep their labels: they mount
  only named volumes, which Podman labels itself, and no folder of the
  machine. A system install needs nothing of SELinux: the pods are
  started by Podman as Fedora's policy expects of a system service, and
  the tests find no denial (`ausearch -m avc -ts boot`). The layout
  before 3.0.0, whose system unit called the user manager of
  `haskoin-store`, needed `SELinuxContext=` to be let through.
- **`until_within 30 ... test "$(systemctl is-active X)" = inactive`**
  asks the same frozen answer each time: the shell expands `$(...)` once,
  when the call is made. A check asked again goes in a function.
- **userdel refused the user of the layout before 3.0.0** while the
  pause process of its rootless Podman ran outside its user manager; the
  uninstaller kills what the user still runs first.
- **`podman top` names the user by its id** (`1000`, not the name) in a
  rootless pod, as the user namespace sees it; in root's Podman, with no
  user namespace, by its name (`haskoin-store`).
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
- **A test or a script must run Podman as the owner of the pods**: for
  a system install, root (`sudo podman ps`); the person's own `podman
  ps` shows that person's containers, which are none.
- **An interrupted `podman build` leaves its working containers**, which
  `podman ps --all --external` shows and which keep their images in use:
  `podman rm --force` them by their id.

### The firewall of a system install

A port that a rootful pod publishes is not a socket of a program on the
machine: netavark writes it into the kernel's firewall. Seen on the
machines of the tests (Debian 13 with Podman 5.4.2, Ubuntu 26.04, Fedora
45, NixOS 26.11), netavark used its nftables driver on each:

- **The pods' network.** Every pod of a system install is on one Podman
  network, `haskoin-store` (the Quadlet unit `haskoin-store.network`, the
  bridge interface of the same name, subnet 10.89.88.0/24, with no DNS of
  Podman's on the gateway: a pod uses the machine's resolvers). A firewall
  can name that interface and no other traffic of Podman's. A change of
  the subnet (a drop-in of the unit) needs the node's `-rpcallowip` to name the new
  gateway.
- **nftables.** netavark keeps its rules in a table of its own, `inet
  netavark`: a destination NAT from each published address and port to
  the pod's address on the bridge, and a masquerade of what the pod sends
  out, so that its node reaches its peers. `sudo nft list table inet
  netavark` shows them.
- **firewalld (Fedora).** netavark puts the pods' network in the `trusted`
  zone ("All subnets of Podman-managed networks will be automatically
  added to the trusted zone", netavark-firewalld(7)), and firewalld's
  forward chain accepts DNATed traffic: the published ports (the peers'
  port, the store's port) are reached from other machines with the zone
  `public` and no port opened; opening them there changes nothing. The
  pods' own outbound traffic (DNS, peers) works. Seen on Fedora 45, from
  outside the VM, before and after a reboot. The installer adds no rule.
  To keep a port to this machine, publish it on `127.0.0.1` in a drop-in
  of the pod (`PublishPort=` empty, then the list, as regtest does).
  `StrictForwardPorts=yes` of firewalld is the other way (the ports
  are then closed unless the zone opens them), but a rootful pod that
  publishes ports no longer starts under it (netavark-firewalld(7)); the
  pods publish ports, so they need it off, its default.
- **ufw (Ubuntu).** ufw sets the forward policy to drop. With ufw on and
  no rule, the pods' traffic out is dropped (the node resolves nothing and
  has no peers), and so is a published port from outside, whether or not
  `ufw allow PORT/tcp` was given: that rule is for the machine's own ports
  (the INPUT chain), not for forwarded ones. The node's RPC, published on
  `127.0.0.1`, is dropped from outside by both firewalls. Debian has no
  firewall on by default; this was not tried there.

**What the installer does for ufw.** When `ufw status` says active at the
install (the installer, `--system`, and the postinst or `%post` of a pod
package, which run it), the installer adds these rules, each with a
comment, and prints one line that says what it added:

```sh
# the pods out
sudo ufw route allow in on haskoin-store comment haskoin-store-pod
# the store's port, inside the pod
sudo ufw route allow out on haskoin-store to any port 3000 proto tcp comment haskoin-store-pod-api
# the peers' port of each public network (here btc)
sudo ufw route allow out on haskoin-store to any port 8333 proto tcp comment haskoin-store-pod-btc
```

The ports are those inside the pods, where netavark's NAT has sent the
traffic: 3000 for the store, whatever its published port, which all the
networks have, so one rule serves them all (comment `haskoin-store-pod-api`,
there while a public network is installed); the peers' port of each network
that publishes on every interface (the comment ends with the network's
name; none for regtest, which publishes on `127.0.0.1` alone and needs no
rule). The first rule belongs to every pod and goes with the last. The
uninstaller removes the rules of the pods it removes (`sudo ufw show added
| grep haskoin-store-pod` lists what is there; whether ufw is on or not),
and the rules that it did not add, never. Installing again is the way to
change them. If ufw is off or absent at the install, the installer adds
nothing: when you turn it on later, run the three lines above for the
networks you have (the peers' port from `containers/pod/networks`), or the
installer again (`sudo containers/pod/install --system NETWORK...`; for a
pod package, `sudo apt install --reinstall haskoin-store-pod-NETWORK` or
`sudo dnf reinstall haskoin-store-pod-NETWORK`).

To keep the store's port to the machine whatever the firewall, publish
it on `127.0.0.1` in a drop-in of the pod (`PublishPort=` empty, then
the list). A user install is simpler: pasta holds a socket, and the
machine's firewall decides as for any program.

### The layout before 3.0.0

A pre-release of 3.0.0 installed the machine's pods another way: in the
rootless Podman of `haskoin-store`, with a home in
`/var/lib/haskoin-store`, sub-ids, lingering, and a system unit
`/etc/systemd/system/haskoin-NETWORK.service` that called that user's
systemd (with `SELinuxContext=` on Fedora). The installer of this
release looks for it (that system unit, the lingering of
`haskoin-store`, its units in `~/.config/containers/systemd/`, its
volumes) and stops, with one message, rather than install beside it.
The uninstaller of this release still removes it:

```sh
sudo containers/pod/uninstall --system btc
```

Without `--data` it keeps the old volumes, and with them the user and
its home. Nothing carries them over to the new layout: remove
the rest with `sudo containers/pod/uninstall --system --data btc`, and an
install starts from nothing. The node downloads and checks the chain
again (days on Bitcoin's main network, less on Bitcoin Cash), and the
store builds its database from the node's files once it has them
([Where the data is](../README.md#where-the-data-is)).

### Store 2

Store 3 never replaces Store 2, and nothing converts its database. Store 2
had no standard way to be installed, so there is no automated replacement
either. The installer (`install.sh`, and `containers/pod/install`) looks
for a `haskoin-store` program whose `--version` says 2.x (on the `PATH`,
in `/usr/local/bin`, `/usr/bin`, `/opt/haskoin-store/bin`, `~/.local/bin`
and `~/.cabal/bin`, and the program of a running `haskoin-store`), and
stops, with `--yes` and `--dry-run` too, saying that Store 2 is there and
must be removed by hand: stop its service, delete its program, and its
data if it is not wanted. Then run the installer again. A pod of Store 3
runs its store inside a container, and a program of Store 3 (the static
build of Nix, say) says 3.x, so neither is taken for Store 2. `--uninstall` is not stopped.

### What was run

Measured on 9 December 2026, with Podman 6.2.1 on Fedora 45 (SELinux
enforcing), on this form of the pod, the image built by Nix:

| What | Time |
| --- | --- |
| A first build from an empty volume `haskoin-nix`, on 8 threads (the trial of [nix.md](nix.md)) | about 50 minutes, half of it downloads |
| A first system install, both regtest pods, from an empty volume, in the Ubuntu 26.04 VM of `ci-local` (8 processors, 12 GB; Nix's defaults of the installer) | 22 to 25 minutes, in four runs |
| An install of both regtest pods, the store compiled again after a change of its source | 109 seconds |
| An install of both regtest pods with nothing to build | 23 to 30 seconds, of which loading the two images into Podman is most |
| An install again of the same checkout, both pods running | 16 to 20 seconds; no pod restarted |
| The image of a second network of a chain already built (`pod-btc` after `pod-btcreg`) | 5 seconds to build, 11 to load into Podman |
| An upgrade of both pods to a release made up by the test (its version changed): the store compiled again at `-O2` | 102 to 132 seconds, with `max-jobs 3` and `cores 8` |
| `scripts/pod-test`, from nothing to nothing, with the volume holding a build | 3 minutes |

`scripts/pod-test` passed on the workstation, as an ordinary user, for
both regtest pods (Bitcoin Core and Bitcoin Cash Node) at once: the
install; the node's RPC on `127.0.0.1` with the cookie; 101 blocks
mined to a fixed address and one more, followed by the store, whose
`/health` answered 200 within 3 seconds; the node's files asked of the
nodes themselves (`getindexinfo`, `getzmqnotifications`, `listwallets`
refused, no `BLOOM`) and their logs without an option refused or
ignored, Tor or a mapping; the node and the store running as the user;
the three ports of each pod on `127.0.0.1` and nothing on the machine's
other address; the pod stopped and started with `systemctl --user`,
each of its services `inactive` after the stop; the store on a Valkey
of the user's own, with the pod's masked, and back; the install again,
which restarted no container; the upgrade; the install of the older
release refused; and the uninstaller with `--data`, after which no unit,
container, pod, volume or image of the pods was left, and the volume
`haskoin-nix`, there before, stayed. It passed again on the last commit,
after the rebase.

Of the machine's pod as rootful Quadlet, on 9 and 10 December 2026,
each in a fresh machine of `scripts/release-tests` (6 processors, 8 GB),
its first install compiling from an empty Nix store:

| Test | Machine | Result | Time |
| --- | --- | --- | --- |
| `pod-system ubuntu` | Ubuntu 26.04, Podman 5.7 | passed | 24 min 45 s |
| `pod-system fedora` | Fedora 45, Podman 6.2, SELinux enforcing | passed | 28 min 17 s |
| `pod-user debian`, for one user, unchanged | Debian 13, Podman 5.4.2 | passed (after the test started tester's bus of the user, which Debian's `dbus-user-session` gives only at the next login) | 23 min 46 s |

`scripts/pod-test --system` there: the made-up install of the layout
before 3.0.0 refused with one message and removed (see
[The layout before 3.0.0](#the-layout-before-300)) and
its file found in the new pod, owned by `haskoin-store`; both regtest
pods healthy; the node, Valkey and the store running as
`haskoin-store` by name, `conmon` and `catatonit` as root, no pasta; no
lingering, no sub-ids, no `/var/lib/haskoin-store`, no system unit of the
old layout; each pod's service generated by Quadlet from
`/etc/containers/systemd/haskoin-NETWORK.pod` and wanted at boot; a stop
of one pod stopping its three containers and leaving the other, a start,
and a restart that started the node again; the node killed (`kill
-KILL`) and started again by its service after 6 to 7 seconds, the store
restarted with it (its unit `Requires=` the node), then the store killed
and started again after 7 seconds, the chain followed through both; the
install again, the upgrade and the refused older release, as for one
user; after a reboot with nobody logged in, both pods back and healthy
at block 102; then the uninstall, with nothing left. On Fedora, SELinux
was enforcing with no denial (`ausearch -m avc,user_avc,selinux_err -ts
boot`) after the install, the upgrade and the reboot; `/usr/bin/podman`
is labelled `container_runtime_exec_t` and `/usr/bin/conmon`
`conmon_exec_t`; `conmon` runs as `container_runtime_t`, and the pod's
processes, `catatonit` (as root) and the three programs (as
`haskoin-store`), as `container_t` with categories of their pod, the
usual confinement of a container. On both, netavark used its nftables driver (the table
`inet netavark`), and firewalld (Fedora) and ufw (Ubuntu) were not
running, as their cloud images ship them; with them on, the machine's pods
and the installer's rules for ufw were run by hand, see
"The firewall of a system install" above.

Not run on this form: `pod-system` on Debian 13 (its pod packages were,
below in testing.md), the pods of the main networks and of testnet4, a
store on a Unix socket in either way, a Valkey or Redis of one's own for
the machine, and anything reaching a published port from another
machine.

Of the form that came before, on Ubuntu (root's Podman for `--system`,
then an update at boot, then the rootless pods of this form built from
Containerfiles), measured on 8 December 2026 with Podman 6.2.1 on Fedora
45 and 5.7.0 in the Ubuntu 26.04 VM of `ci-local`: a first install of one
chain's pod took 25 to 32 minutes, a build again 48 to 92 seconds, and
`scripts/pod-test` 39 minutes in the VM. What an earlier measure of the
pod's cost used, from that form (since replaced by the measure below):

One install of that form for the user, `containers/pod/install btcreg`
on the workstation (Podman 6.2.1, Fedora 45), took 53 minutes, while
the store was also compiled natively beside it. The store's image took
45 minutes of it: 10 for the base and the tools, 27 for the store's
dependencies (GHC included), 3 for the store itself, 5 for the final
stage and 2 to bring its packages up to date. Valkey's and the node's
images came from the cache in seconds, then took 2 to 3 minutes each to
bring their packages up to date. Writing the units and starting the pod
took 3 seconds. The pod then showed:

- its node reached by its RPC on `127.0.0.1:18443` with the cookie of
  its data folder, and not at all on the machine's other address;
- `podman port` listing three ports and no other: 18444 and 3004 on
  every address, 18443 on `127.0.0.1`, as pasta's own command line did;
- its node taking 232 blocks from a node outside the pod through the
  published peer port, and the store's `/health` saying it had every
  block of its node;
- no line of the node's log about Tor, a mapping of its port, or an
  option refused or unknown.

After that measure, `containers/pod/uninstall --data btcreg` left
no unit, pod, container, volume or image of the installer, and no cache
of its builds. It also removed a container started by hand on the pod's
image of the store: it removes its images with `--force`,
which takes with them any container that uses them.

### Native or pod: the measure

The README's part "Native or pod?" sums this up. The question: what does
each way of running the store cost the clients of its web API? Four
stores answered the same requests:

- **N**, native: the store compiled with Stack and run outside any
  container, as in "On the host" of [installing.md](installing.md).
- **U**, the pod for one user, as `containers/pod/install btcreg` leaves
  it. Rootless Podman: every connection from the machine to the store
  passes through **pasta**, a program that copies the traffic between the
  machine's network and the pod's.
- **M**, the pod for the whole machine, as `containers/pod/install
  --system btcreg` leaves it. Root's Podman: no pasta, but Podman's
  **bridge**, a virtual network inside the kernel; the kernel rewrites the
  address of each packet sent to a published port (netavark's nftables
  rules) and passes it to the pod through a virtual network card.
- **H**, the pod's image of the store, run by hand with `podman run
  --network host`: the same program as in the pods, with no pasta and no
  bridge. U against H is the cost of pasta, M against H the cost of the
  bridge, and H against N the cost of the image (its libraries) and of the
  container itself.

**The machine.** A virtual machine, since the pod for the whole machine
needs root and the workstation gives none: QEMU with KVM on an AMD Ryzen
9 3900X (12 cores, Fedora 45, Linux 7.3.8), made by the machinery of
`scripts/release-tests` (`vm.py`) from Fedora 45's cloud image. 6
virtual processors, each held to a core of its own on the host (cores 6
to 11; their second threads and the other cores ran the rest of the
workstation), and 8 GB. Linux 7.2.11 in the machine, SELinux enforcing.
All four stores, their nodes and Valkeys, and the client ran in that one
machine, on 10 December 2026. Figures on hardware without a virtual
machine may differ: see "What it shows".

**The versions.** Every store from commit 0e4f5db4. The image: `nix
build .#pod-btcreg` on the workstation, written to a file and installed
in the machine with `containers/pod/install --image` (for U, and with
`--system` for M); the store built by Nix with GHC 9.12.4 and the flags
of `stack.yaml`, RocksDB 10.10.1, Valkey 9.2.0, Bitcoin Core 32.1. N:
`stack build --copy-bins` on the workstation, GHC 9.12.4, and Fedora
45's libraries in the machine (RocksDB 11.1.1), with Fedora's Valkey
9.1.4. Podman 6.1.3, pasta of 28 July 2026 (`passt-0^20260728`),
netavark 2.1.0 with its nftables driver, crun 1.29.1. wrk 4.2.0.

**The chain.** One chain of regtest, Bitcoin Core's private test
network, made by a node outside the pods
(Bitcoin Core 32.1, the release's binaries, with a wallet): 232 blocks;
an address paid by 3,000 transactions; an xpub of 300 addresses holding
6,000 coins; a block of 5,001 transactions (1.1 MB on disk; 5.4 MB as
JSON, 2.2 MB in hex). Each pod's node took the chain from that node
through the pod's published peer port; N and H followed that node
itself. Before the measure, the four stores were at the same tip and
gave the same bytes, plain and compressed, to every request measured.

**How each ran.**

- N: the binary, run by the machine's user `tester` (`systemd-run
  --user`), with `NET=btcreg`, `PORT=3010` and the machine's Valkey; its
  node's files in `~/.bitcoin`.
- U: installed by `tester`, units untouched, API on `127.0.0.1:3004`.
- M: installed with `sudo`, then its three `PublishPort=` lines in
  `/etc/containers/systemd/haskoin-btcreg.pod` moved to other ports of the
  machine (API on `127.0.0.1:3104`), so that it ran beside U; nothing
  else changed.
- H: `podman run --network host --userns keep-id:uid=1001,gid=1001` by
  `tester`, with `PORT=3011`, the node's folder mounted read-only, and
  the image's Valkey in a second container on the host's network, port
  6380.

**The method.** The processors were shared out with `taskset`, once all
was running: the four stores on processors 0 to 2; Valkey, the nodes,
Podman's helpers and everything else on 3; pasta alone on 4; wrk on 5.
Each store's runtime (GHC's `-N`) had started with as many worker threads
as the machine has processors, 6, before it was held to 3: the same for
all four. For each request, the four stores in turn,
in an order that turned by one at each round: 2 seconds of wrk not
counted, then 10 seconds counted. Four rounds with 8 clients at once
(`wrk -t2 -c8`), then four with 64. Each figure is the median of the four
rounds; the spread is half the distance from the lowest round to the
highest, as a share of the median. The CPU time of a request is the CPU
time (user and system) of the store, or of pasta, in the 10 seconds,
divided by the requests answered. The machine's CPU time is that of
every processor of the virtual machine but idle time, divided the same
way: it counts wrk, Valkey and the kernel's work too, and so the work of
the bridge, which belongs to no program. MB/s is wrk's figure, in units
of 2^20 bytes.

In the table, Store, Pasta and Machine are milliseconds of CPU time a
request, as above; Pasta is U's alone. p50 and p99 are the times within
which half, and 99 in 100, of the requests were answered. "vs N" and
"vs H" compare the
requests a second with those of N and of H. All answers were 200.

| Clients | Request | Run | Req/s (spread) | p50 ms | p99 ms | MB/s | Store | Pasta | Machine | vs N | vs H |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 8 | health | U | 17,163 (±1%) | 0.36 | 5.31 | 39.2 | 0.155 | 0.012 | 0.211 | +1% | +2% |
| 8 | health | M | 18,456 (±1%) | 0.31 | 5.44 | 42.2 | 0.141 | - | 0.180 | +9% | +9% |
| 8 | health | H | 16,859 (±0%) | 0.37 | 5.49 | 38.6 | 0.159 | - | 0.197 | -1% | +0% |
| 8 | health | N | 16,949 (±1%) | 0.37 | 5.47 | 38.7 | 0.159 | - | 0.196 | +0% | +1% |
| 8 | addr-balance | U | 24,150 (±0%) | 0.30 | 1.65 | 8.0 | 0.093 | 0.011 | 0.165 | +2% | +3% |
| 8 | addr-balance | M | 24,895 (±0%) | 0.29 | 1.59 | 8.2 | 0.089 | - | 0.146 | +5% | +6% |
| 8 | addr-balance | H | 23,453 (±0%) | 0.31 | 1.57 | 7.8 | 0.097 | - | 0.153 | -1% | +0% |
| 8 | addr-balance | N | 23,716 (±0%) | 0.30 | 1.57 | 7.8 | 0.096 | - | 0.151 | +0% | +1% |
| 8 | addr-txs | U | 7,277 (±0%) | 1.01 | 2.96 | 80.3 | 0.358 | 0.013 | 0.452 | +6% | +4% |
| 8 | addr-txs | M | 7,365 (±0%) | 1.00 | 2.89 | 81.2 | 0.353 | - | 0.429 | +8% | +5% |
| 8 | addr-txs | H | 7,026 (±0%) | 1.05 | 3.08 | 77.5 | 0.373 | - | 0.444 | +3% | +0% |
| 8 | addr-txs | N | 6,837 (±0%) | 1.08 | 3.13 | 75.4 | 0.385 | - | 0.457 | +0% | -3% |
| 8 | xpub-summary | U | 1,188 (±1%) | 6.29 | 13.56 | 0.4 | 0.697 | 0.016 | 1.634 | -2% | -1% |
| 8 | xpub-summary | M | 1,182 (±0%) | 6.33 | 16.93 | 0.4 | 0.694 | - | 1.650 | -3% | -1% |
| 8 | xpub-summary | H | 1,195 (±0%) | 6.25 | 17.02 | 0.4 | 0.700 | - | 1.639 | -2% | +0% |
| 8 | xpub-summary | N | 1,215 (±0%) | 6.19 | 11.46 | 0.4 | 0.675 | - | 1.556 | +0% | +2% |
| 8 | block-txs-small | U | 340 (±0%) | 22.91 | 41.03 | 104.5 | 8.277 | 0.120 | 10.138 | -1% | +2% |
| 8 | block-txs-small | M | 337 (±0%) | 23.05 | 41.58 | 103.6 | 8.203 | - | 9.969 | -1% | +1% |
| 8 | block-txs-small | H | 334 (±0%) | 23.24 | 42.80 | 102.7 | 8.268 | - | 9.966 | -2% | +0% |
| 8 | block-txs-small | N | 342 (±0%) | 22.90 | 40.22 | 105.1 | 8.229 | - | 9.858 | +0% | +2% |
| 8 | block-txs-large | U | 17 (±0%) | 454.12 | 667.06 | 87.7 | 161.623 | 1.829 | 193.835 | -1% | +0% |
| 8 | block-txs-large | M | 17 (±0%) | 456.22 | 655.42 | 87.7 | 160.059 | - | 190.882 | -1% | +0% |
| 8 | block-txs-large | H | 17 (±0%) | 454.56 | 664.91 | 87.3 | 160.916 | - | 191.269 | -1% | +0% |
| 8 | block-txs-large | N | 17 (±1%) | 451.73 | 643.88 | 88.3 | 159.825 | - | 188.947 | +0% | +1% |
| 8 | block-raw-large | U | 1,156 (±0%) | 6.58 | 14.50 | 2447.4 | 2.267 | 0.428 | 3.810 | +4% | +5% |
| 8 | block-raw-large | M | 1,067 (±0%) | 7.08 | 16.05 | 2263.0 | 2.246 | - | 3.440 | -4% | -3% |
| 8 | block-raw-large | H | 1,103 (±0%) | 6.86 | 15.48 | 2339.8 | 2.333 | - | 3.356 | -1% | +0% |
| 8 | block-raw-large | N | 1,113 (±0%) | 6.79 | 15.52 | 2355.2 | 2.312 | - | 3.335 | +0% | +1% |
| 8 | block-raw-large-zstd | U | 497 (±0%) | 15.03 | 34.80 | 230.3 | 5.697 | 0.220 | 6.750 | -1% | +1% |
| 8 | block-raw-large-zstd | M | 489 (±0%) | 15.17 | 36.54 | 226.6 | 5.693 | - | 6.463 | -3% | +0% |
| 8 | block-raw-large-zstd | H | 491 (±0%) | 15.20 | 36.58 | 227.4 | 5.745 | - | 6.459 | -2% | +0% |
| 8 | block-raw-large-zstd | N | 502 (±0%) | 14.86 | 34.58 | 232.6 | 5.629 | - | 6.323 | +0% | +2% |
| 64 | health | U | 25,926 (±2%) | 1.51 | 18.16 | 59.2 | 0.108 | 0.011 | 0.148 | +9% | +9% |
| 64 | health | M | 23,783 (±1%) | 1.77 | 18.48 | 54.3 | 0.112 | - | 0.141 | +0% | +0% |
| 64 | health | H | 23,812 (±0%) | 1.55 | 19.26 | 54.4 | 0.117 | - | 0.141 | +0% | +0% |
| 64 | health | N | 23,848 (±1%) | 1.67 | 18.70 | 54.5 | 0.117 | - | 0.141 | +0% | +0% |
| 64 | addr-balance | U | 36,271 (±1%) | 1.40 | 7.83 | 12.0 | 0.070 | 0.010 | 0.128 | -2% | +2% |
| 64 | addr-balance | M | 36,315 (±1%) | 1.13 | 9.58 | 12.0 | 0.067 | - | 0.114 | -2% | +2% |
| 64 | addr-balance | H | 35,456 (±1%) | 1.06 | 10.59 | 11.7 | 0.071 | - | 0.116 | -4% | +0% |
| 64 | addr-balance | N | 37,000 (±0%) | 1.14 | 10.28 | 12.2 | 0.071 | - | 0.115 | +0% | +4% |
| 64 | addr-txs | U | 8,552 (±0%) | 6.89 | 25.29 | 94.3 | 0.333 | 0.015 | 0.435 | +9% | +5% |
| 64 | addr-txs | M | 8,480 (±0%) | 6.97 | 25.77 | 93.5 | 0.332 | - | 0.411 | +8% | +4% |
| 64 | addr-txs | H | 8,165 (±0%) | 7.20 | 27.83 | 90.0 | 0.348 | - | 0.424 | +4% | +0% |
| 64 | addr-txs | N | 7,836 (±0%) | 7.52 | 28.41 | 86.4 | 0.363 | - | 0.439 | +0% | -4% |
| 64 | xpub-summary | U | 1,191 (±0%) | 52.77 | 96.56 | 0.4 | 0.706 | 0.019 | 1.632 | -2% | +0% |
| 64 | xpub-summary | M | 1,183 (±0%) | 52.38 | 100.97 | 0.4 | 0.704 | - | 1.607 | -3% | -1% |
| 64 | xpub-summary | H | 1,194 (±0%) | 52.34 | 99.16 | 0.4 | 0.711 | - | 1.599 | -2% | +0% |
| 64 | xpub-summary | N | 1,220 (±0%) | 51.61 | 90.35 | 0.4 | 0.685 | - | 1.552 | +0% | +2% |
| 64 | block-txs-small | U | 301 (±1%) | 166.81 | 1125.00 | 92.8 | 9.418 | 0.152 | 11.460 | -1% | +0% |
| 64 | block-txs-small | M | 302 (±0%) | 167.89 | 1175.00 | 93.1 | 9.317 | - | 11.177 | +0% | +0% |
| 64 | block-txs-small | H | 301 (±0%) | 163.29 | 1065.00 | 92.9 | 9.390 | - | 11.168 | -1% | +0% |
| 64 | block-txs-small | N | 303 (±0%) | 166.06 | 970.36 | 93.5 | 9.327 | - | 11.072 | +0% | +1% |
| 64 | block-txs-large | U | 12 (±3%) | 1800.00 | 1960.00 | 73.3 | 225.834 | 3.210 | 275.145 | +0% | -2% |
| 64 | block-txs-large | M | 12 (±9%) | 1810.00 | 1930.00 | 73.2 | 218.253 | - | 262.820 | +2% | +0% |
| 64 | block-txs-large | H | 12 (±3%) | 1835.00 | 1975.00 | 73.3 | 220.402 | - | 263.377 | +2% | +0% |
| 64 | block-txs-large | N | 12 (±3%) | 1845.00 | 1985.00 | 73.3 | 224.672 | - | 268.238 | +0% | -2% |
| 64 | block-raw-large | U | 972 (±1%) | 61.29 | 199.56 | 2058.2 | 2.626 | 0.508 | 4.368 | +3% | +3% |
| 64 | block-raw-large | M | 905 (±1%) | 61.53 | 351.76 | 1920.0 | 2.610 | - | 3.848 | -4% | -4% |
| 64 | block-raw-large | H | 944 (±1%) | 56.20 | 290.35 | 2001.9 | 2.679 | - | 3.737 | +0% | +0% |
| 64 | block-raw-large | N | 942 (±1%) | 56.38 | 326.31 | 1996.8 | 2.680 | - | 3.727 | +0% | +0% |
| 64 | block-raw-large-zstd | U | 455 (±1%) | 110.43 | 695.11 | 211.4 | 6.123 | 0.277 | 7.344 | +0% | +2% |
| 64 | block-raw-large-zstd | M | 447 (±1%) | 110.19 | 776.65 | 207.6 | 6.145 | - | 6.974 | -2% | +0% |
| 64 | block-raw-large-zstd | H | 448 (±1%) | 114.73 | 952.89 | 207.9 | 6.209 | - | 6.978 | -1% | +0% |
| 64 | block-raw-large-zstd | N | 454 (±1%) | 115.30 | 800.24 | 210.8 | 6.122 | - | 6.844 | +0% | +1% |

Requests: `health` is `/health`; `addr-balance` is
`/address/A/balance`; `addr-txs` is `/address/A/transactions?limit=100`
(11 kB); `xpub-summary` is `/xpub/X?derive=segwit`; `block-txs-small`
and `block-txs-large` are `/transactions/block/H` of a block of 301
transactions (0.3 MB) and of the large one (5.4 MB);
`block-raw-large` is `/block/H/raw` of the large block (2.2 MB), and
`block-raw-large-zstd` the same with `Accept-Encoding: zstd, gzip`
(0.5 MB). With 64 clients, the large block as JSON took about 1.8
seconds to answer, near wrk's limit of 2 seconds: in every store and
round, wrk counted about 100 requests as timed out beside some 120
answered, and that row compares nothing.

**What it shows.**

- **No way loses clients' requests.** Neither pod was ever more than 4%
  slower than the native store. The largest losses, 3% to 4%, were the
  machine's pod's, on the summary of the xpub and on the large raw block,
  plain or compressed. The spreads were 2% or less, but for the row
  above.
- **The image costs nothing measurable.** H, the pod's store on the
  host's network, was within 4% of N everywhere, both ways: Nix's
  libraries and RocksDB 10.10 serve as Fedora's and RocksDB 11.1 do.
- **Pasta costs CPU, on a processor of its own.** For a request whose
  answer is at most 11 kB it spent 0.010 to 0.019 ms, 2% to 14% of what
  the store spent; for the 2.2 MB block, 0.43 to 0.51 ms, a fifth of the
  store's. Counted over the whole machine, U used up to 17% more CPU
  time a request than N (the large raw block with 64 clients).
  Since pasta ran on a processor that nothing else used, that cost did
  not slow the store.
- **The bridge costs almost nothing.** Counted over the whole machine,
  the machine's pod used between 8% less and 6% more CPU time a request
  than the native store, and 3% more for the large raw block: the
  kernel's work of rewriting and passing the packets is too small to tell
  from the differences between the stores themselves.
- **Pasta needs a processor that is not busy.** In a first run of the
  whole measure, pasta shared processor 5 with Valkey, which the store
  asks at every request, and wrk had processors 3 and 4. U then answered
  24% fewer requests a second than N for the balance of an address with
  8 clients, 39% fewer with 64, and 7% fewer for `/health` with 8
  clients, while M, H and N answered as in the run of the table. Pasta is one
  thread on the path of every request, both ways: when it waits for a
  processor, every request waits. A machine whose processors are all busy
  will see the per-user pod slow down first.
- **Not explained.** The machine's pod answered `/health` 9% faster than
  the native store with 8 clients, in both runs, and both pods answered
  the transactions of an address 6% to 9% faster than N (H 3% to 4%).
  These are no cost, but no gain to count on either.

An earlier measure of this kind, on the workstation itself without a
virtual machine and with the pod's images then built on Ubuntu, found
the per-user pod 23% slower on the large raw block with 64 clients
(1.8 GB a second against 2.3 GB), and no loss elsewhere. This one did
not see that loss: in the virtual machine every store carried at most
2.4 GB a second, and pasta kept up. Whether the loss comes back on
hardware that carries more, it did not measure.

**For a reader choosing.** For most users none of the three ways costs
anything they would notice. The pod for the whole machine adds nothing
measurable to the native store. The pod for one user spends some CPU
time in pasta, on top of the store's, and needs a processor with time to
spare for it: on a machine kept busy, run natively or as the machine's
pod, or have clients ask for compressed answers, which pasta carries for
less.

**What was not measured.** Clients on another machine, whose requests
cross the machine's real network card as well (the pods of regtest
publish their ports on `127.0.0.1` alone); TLS; a store on a Unix
socket, which uses neither pasta nor the bridge; the pods of Debian or
Ubuntu; hardware without a virtual machine; a mainnet database, whose
cost is the disk, the same in every way. The store following its node,
its Valkey and its node's RPC and ZeroMQ stay inside the pod, on its own
loopback, and never pass through pasta or the bridge; the node's peer
traffic does, at tens of MB a second at most, far under what either
carried here. Memory: pasta took 14 MB and each container's `conmon`
3 MB, beside 0.9 GB for each store.

**To measure again.** Boot a machine with `vm.py` of
`scripts/release-tests.d` (6 processors, 8 GB); in it, start a Bitcoin
Core node with a wallet on other ports than the pods' and make the
chain; install the pod both ways from one image file and move M's
published ports; start N and H against the node, each with a Valkey of
its own; have the source node `addnode` each pod's peer port. Check
that every store gives the same bytes, pin the processes, then run, for
each request, in turn on each store:

```sh
taskset -apc 3 PID              # every process
taskset -apc 0-2 STORE_PID      # each of the four stores
taskset -apc 4 PASTA_PID        # the pasta of U
taskset -c 5 wrk -t2 -c8 -d2s URL > /dev/null
taskset -c 5 wrk -t2 -c8 -d10s --latency URL
awk '{ print $14 + $15 }' /proc/STORE_PID/stat   # before and after: CPU ticks
getconf CLK_TCK                                    # ticks a second
```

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
