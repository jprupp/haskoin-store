# The images, the pod that runs them, and which Redis

A store needs two programs beside it: a full node, which it follows, and a Redis, where it keeps the data of
its fleet. It starts neither. This page says what the repository gives to run them: the Podman pod that
`containers/pod/install` installs to run all three under systemd, from one image for each network, which Nix
builds; how the tests run the nodes and Valkey in containers; and which Redis a store uses when it is told of
none. `Haskoin.Store.QuadletSpec` tests the units of the pod, `scripts/pod-test` the pod for real (its image,
installer and uninstaller; by hand before a release, not in CI: a first build of its image takes most of an
hour), and `Haskoin.Store.RedisChoiceSpec` and `Haskoin.Store.StartSpec` the choice of a Redis. How the flake
builds the programs is [nix.md](nix.md).

## In short

1. The store follows the node and the Redis of its settings, or finds them where they run by default on its
   machine. With none, it stops, and its error says what is missing and what to set ([node.md](node.md), the
   README, "Running").
2. `containers/pod/install` installs a pod for each network named, in Quadlet units that systemd runs: it
   starts the pod at boot, and starts again a container that stops. Nothing is fetched or built at boot; an
   upgrade is the installer run again, by hand. For one user, the pods run in that user's rootless Podman and
   systemd. For the whole machine (`--system`), they run in root's Podman as units of the machine's own
   systemd, and the programs inside run as the system user `haskoin-store`. No program runs as root of its
   container.
3. A pod's three containers run one image of its network, built by Nix from the repository's flake: the store,
   Valkey, the node, and their configuration files, which Nix writes from one table of settings. On x86-64 the
   installer pulls the release's image from ghcr.io, by digest ("Pulled, not built", below; README, "Checking
   the image"). Elsewhere, or with `--build`, Nix builds it on the machine in a rootless container of the
   image `docker.io/nixos/nix`, taking the packages of a release from the project's binary cache and compiling
   what it lacks. The machine needs Podman and nothing else.
4. The store is given no setting but its network, and each program only the path of its file and its data
   folder.
5. The tests have no images of their own: on Podman, they run the programs of the flake
   (`legacyPackages.SYSTEM.test-programs`), built by Nix in a container of `docker.io/nixos/nix`.

## Words used here

| Word | What it means here |
| --- | --- |
| **image**, **layer** | An image is the filesystem that a container starts from. A layer is one package of the Nix store in it: a file that Podman keeps once and reuses in every image whose layers below it are the same. |
| **pin** | A value that the repository fixes for good: the node's version and the SHA-256 of its source, the digest of a published image, the commit of nixpkgs in `flake.lock`. |
| **pod**, **volume** | A pod is a group of containers that share one network, so that each reaches the others on `127.0.0.1`. A volume is a folder that Podman keeps apart from any container: where state lives. |
| **Quadlet unit** | A `.pod`, `.container`, `.volume` or `.network` file that Podman's Quadlet turns into a systemd service. A **drop-in** is a file of a folder named after a unit with `.d` added, read after the unit, which changes some of its lines. |
| **rootless**, **rootful Podman** | Podman run by an ordinary user, whose containers get that user's ids and sub-ids; or by root, whose own processes (Podman, `conmon`, the network helpers) run as root, while a container's programs run as whatever user it is given. |
| **a user install**, **a system install** | The two ways of installing: pods of the user who runs the installer, in that user's rootless Podman and systemd; or, with `--system`, pods of the machine, in root's Podman and the machine's systemd, whose programs run as the system user `haskoin-store`. |
| **system user** | An account for a service, not a person: no password, no login shell, no home, an id under 1000. |
| **pasta**, **bridge** | Two ways for a pod to reach the network. pasta, a program of the user, copies traffic between the machine and a rootless pod. A bridge is a virtual network of the kernel that root's Podman makes (with its helper netavark); the machine forwards the published ports to the pod's address on it. |
| **the builder** | The container of `docker.io/nixos/nix` in which the installer runs Nix. |

## The files

```
containers/
  README.md                       what the files are
  pod/install, pod/uninstall      install and remove the pods of networks
  pod/setup                       the one-command installer, published as install.sh
  pod/archive                     writes the image of a network as a file, for the pod packages
  pod/images                      the pod images on ghcr.io: release, digest, content ID, written by publish-images pod
  pod/networks                    the table of the networks: their ports
  pod/units/                      the templates of the units of a pod
  pod/common.sh                   what the scripts share, the build among it
  pod/nix-cache                   the address and the key of the binary cache
  pod/database                    the versions of the database that the release opens
nix/pod.nix                       the image of each network's pod
scripts/publish-images            builds the pod's images and publishes them on ghcr.io
nix/settings.nix                  the files of the node and of Valkey, from the table
scripts/pod-test                  the test of the pods, for real
scripts/publish-nix-cache         writes the binary cache of a release
```

## What is pinned, and what is trusted

The pod's image is pinned by the flake: nixpkgs and the owner's libraries by their commits in `flake.lock`,
each Hackage package by the hash of its archive, and each node by the hash of its source ([nix.md](nix.md),
"The flake" and "The nodes"). The builder's image is pinned by the digest of its index of architectures in
`containers/pod/common.sh`. The nodes are those of haskoin-core's `nix/bitcoind.nix` and
`nix/bitcoin-cash-node.nix`, at the commit of haskoin-core that `flake.lock` pins: the same for the pod, the
packages and the tests.

## The pod's image

`nix/pod.nix` builds the image of each network's pod with `dockerTools.streamLayeredImage` of nixpkgs: the
flake's outputs `pod-btc`, `pod-bch`, `pod-btctest4`, `pod-bchtest4`, `pod-btcreg` and `pod-bchreg`. Each is a
stream: a script that writes the image's archive to its output, which the installer pipes into `podman load`,
so that no archive is kept in Nix's store. An image holds:

- the store (`haskoin-store`, the `-O2` build of the flake), Valkey, and the network's node, `bitcoind` and
  `bitcoin-cli` under those names (the flake's Bitcoin Cash Node renames its own; the image links them back),
  each in `/bin`, and the packages of the Nix store that they load, each in a layer of its own;
- a last layer of its own, of the network: `/etc/haskoin/bitcoin.conf` and `/etc/haskoin/valkey.conf`, which
  `nix/settings.nix` writes from the table `containers/pod/networks`; `/etc/passwd` and `/etc/group` with the
  user `haskoin`, 1001; and the folders `/home/haskoin/.bitcoin`, `/home/haskoin/.haskoin-store` and `/data`,
  owned by 1001;
- in its configuration, the user `1001:1001`, the environment of the store (`NET`, and `PATH`, `HOME`,
  `LANG`), `SIGINT` as the signal that stops a container, no entry point (each unit names its program), and
  the labels `org.haskoin.pod` (the network), `org.haskoin.pod.version` (the store's release) and
  `org.haskoin.pod.node` (the node and its version).

No shell, no coreutils, no package manager: what is not one of the three programs, their clients and their
libraries is not there. A layer is known by its content and by every layer under it, so the network's files
are copied into the last layer rather than linked into the Nix store: a file of the store would be a layer of
its own, which Nix places among those of the packages, and every layer above it would then be the network's
alone. So the images of all the networks of one chain share every layer but the last, and Podman keeps those
once.

The image is built by Nix and not from a Containerfile, so that the pod runs the programs of the flake, built
from source with every file pinned, and a change rebuilds only what it changes.

### Pulled, not built

On x86-64 the installer does not build. `scripts/publish-images pod`, run by the maintainer before a release
(release.d/README.md, "The images of the pods"), builds each network's image with Nix and pushes it to
`ghcr.io/jprupp/haskoin-pod-NETWORK`, then writes the table `containers/pod/images`: the commit, and for each
network its release, its reference by digest and its content ID. In step 2, `containers/pod/install` pulls
each image by that digest when the table is of this release and, in a git checkout, nothing but the table has
changed since its commit. It builds as below in every other case: on ARM and other processors, and with
`--build`, `--no-cache`, `--host-nix` or `--nix-option`. `containers/pod/setup` says which it will do.
`scripts/pod-test --pulled` tests the pulled install. The table is not among the files that the image is built
from, so the release's tag, on the commit that adds the table, builds the very image that was published
(README, "Checking the image").

### The builder

When it builds, `containers/pod/install` runs Nix in a rootless container of the image `docker.io/nixos/nix`,
pinned in `common.sh` by the digest of its index of architectures, with the volume `haskoin-nix` at `/nix`.
The same volume serves `nix/run`, so that a person who works on the store and installs a pod builds once. In
order:

1. The files of the checkout that git tracks, as they are in the working tree (without git, every file but the
   work folders of builds), are copied into a folder of the installer's (`~/.local/share/haskoin-pod/build`,
   or `/var/lib/haskoin-pod/build` for `--system`), mounted read only at `/src` of the builder. Nix reads it
   as the flake `path:/src`.
2. `nix build` of every network's image at once, with a link to each in the volume,
   `/nix/var/haskoin-pod/image-NETWORK`, which is also a root of Nix's garbage collector. It uses the four
   options of `nix/run` (docs/nix.md, "What rootless Podman needs"), `max-jobs = 2` and `cores = 0` unless
   `--nix-option` says otherwise (any setting of `nix.conf`).
3. One container more for each image runs its stream into `podman load`. The image comes in under the tag that
   Nix gives it, the hash of the image.

A pod for the whole machine builds in the rootless Podman of the person who runs `sudo` (`SUDO_USER`), with
that person's volume `haskoin-nix`, and the images are then loaded into root's Podman. The four options
(seccomp off, no SELinux label, the system's paths unmasked, the capability `SYS_ADMIN`) are harmless in a
rootless container, whose root is the person, but close to root's own power in a container of root. So
`install --system` refuses to run as plain root with no `SUDO_USER`, unless it is given `--host-nix` (the
machine's Nix, in its store; the images are the same) or `--image FILE` (an archive, as the pod packages do).
On NixOS the pod for the machine is the flake's module `nixosModules.pod` ([nixos.md](nixos.md)).

SELinux (Fedora): the builder runs with `label=disable`, which Nix's sandbox needs, and which lets it read the
copy of the source without relabelling it. The pod's own containers keep their labels: they mount only named
volumes, which Podman labels itself.

### The binary cache

A first install from source compiles the store, its Haskell libraries and the nodes: most of an hour. The
binary cache saves that: the maintainer compiles them once at a release, and every install downloads them. A
**binary cache** is a folder of files that a web server serves, from which Nix takes a package already built
(a **substituter**). Each package is a **narinfo** (its path, the hash of its content, the paths it refers to,
and signatures) and a **nar** (the compressed archive of its files, in `nar/`).

The address, `https://packages.haskoin.com/nix`, and the public key are pinned in `containers/pod/nix-cache`.
The builder gives them to Nix (`extra-substituters`, `extra-trusted-public-keys`, in `nix_config` of
`common.sh`), unless `install --no-cache`. Nix asks cache.nixos.org first and the cache of the project next
(priority 41 in its `nix-cache-info`, after cache.nixos.org's 40).

**What it holds.** The paths of the closure of the six images that cache.nixos.org does not serve, and the
outputs of the imports from derivations of the flake: the `.nix` files that cabal2nix writes for each Haskell
package, without which a first install downloads cabal2nix and GHC to write them. Their recipe asks to be
built where it is used (`allowSubstitutes = false`), so the builder sets `always-allow-substitutes = true`.

**Trust.** Nix takes a package only if a signature of its narinfo is by the pinned key, and checks the content
of every nar against the hash of its narinfo. The server is trusted for nothing: whoever controls it can serve
nothing, or old files, and Nix then compiles. Only the holder of the secret key can make Nix take a package;
`scripts/publish-nix-cache` takes the path of the key file, which never leaves it.

**When the cache fails.** No answer, a missing package or a broken nar never stops an install: Nix builds that
package (`fallback = true`). An address that leads nowhere costs the connection's limit (`connect-timeout =
15`). Nix's memory of what a cache lacks lives in the builder's home, which goes with the container, so every
install asks again.

**The same store paths.** The cache serves a package only to a build that asks for the same path, a hash of
the whole recipe. So the cache is written from the same flake, evaluated the same way:
`scripts/publish-nix-cache` builds in the installer's own builder (same copy of the files, same image of Nix,
same settings). The store's own source is a fixed list of files (`storeSource` of `flake.nix`), so a change of
`scripts/`, `docs/` or `containers/pod/` changes no package of the store; `README.md` and `CHANGELOG.md` are
in it, since Cabal installs them, so a checkout whose README differs compiles the store.

**Writing it.** At a release, the hooks of `haskell-release` write it before the tag
(`release.d/packages/build`) and upload it once Hackage has the package (`release.d/packages/upload`;
[release.d](../release.d/README.md)). By hand, from the checkout of the release:

```sh
scripts/publish-nix-cache --key /path/to/secret-key --out ~/haskoin-cache
```

The script builds the images of all six networks (seconds where `haskoin-nix` already holds them) and takes
their closure, the cabal2nix files and the Haskell libraries that the build compiled. It drops the paths that
cache.nixos.org serves (`nix-store --check-validity` against it) and those that the published cache already
serves (`--published`, by default the url of `containers/pod/nix-cache`; `none` for a cache that nothing
serves yet): a narinfo, once served, is never written again, since a new one for the same path could name
another archive. It writes the rest with `nix copy`, checks every signature and prints the size and count. A
folder written before is added to, and nothing in it is taken out. The folder holds what a client reads under
the cache's url and nothing else: `nix-cache-info`, the `.narinfo` files and `nar/`. The upload sends `nar/`
first, the `.narinfo` files next, `nix-cache-info` last, so that a client never reads a narinfo whose archive
is not there yet; it deletes nothing. The hook then fetches each `.narinfo` of the release from the cache's
address and checks that it is the one written and signed under the key's name.

**Checked by** `scripts/release-tests pod-cache ubuntu` ([testing.md](testing.md#pod-cache-the-binary-cache)):
it writes a cache with a key of its own, serves it from the host, and installs both regtest pods in a fresh
machine from it (nothing is built), then again with the address pointing at nothing (Nix warns and builds from
source).

## Users

The image runs every program as the user `haskoin`, 1001, which owns `/data` and `/home/haskoin` in it. Both
nodes write their block files readable by their owner alone, and the store reads them, so the node, Valkey and
the store run as one user.

- **A user install** maps 1001 to the user of the machine (`UserNS=keep-id:uid=1001,gid=1001`): the volumes'
  files are that user's, and so is a Unix socket of the store in a folder of the machine, which the user could
  not open if 1001 were one of the sub-ids.
- **A system install** gives every container the ids of the system user `haskoin-store` (Quadlet's `User=` and
  `Group=`, written by the installer into the drop-in `haskoin-NETWORK-.container.d/user.conf`), with no user
  namespace (Podman's default for rootful containers: podman-run(1), `--userns`) and so no sub-ids: the ids
  inside are the ids on the machine, and `ps` shows `haskoin-store`. Its volumes are mounted with `U`, by
  which Podman makes a volume the container user's. Quadlet takes no user for the service itself
  (podman-systemd.unit(5)), hence the drop-in. The store's mount of the node's files stays read only.
- **The system user** `haskoin-store` is made by `useradd --system` (or the package's `sysusers.d` file). It
  stays as long as a volume holds its files: a user made later could otherwise be given its id, and own them.
- **In security terms:** in a user install nothing of the pod runs as root, so a program that broke out would
  be an unprivileged user. In a system install, Podman's own processes (Podman, `conmon`, the pod's first
  process `catatonit`, the network helpers) run as root, as for every rootful container; the three programs
  run as `haskoin-store`, with no capabilities and no new privileges.
- **The containers of the tests** run their nodes as root of their containers: rootless, that root is the user
  of the tests, who reads the node's block files from the folder of the pod, and a container of a pod cannot
  be given `--userns=keep-id`.

## What a build needs, and the tests

The pod's image needs `docker.io` (the builder's image), `cache.nixos.org` (every package of nixpkgs that the
build does not change, GHC among them), `packages.haskoin.com` (the packages of the release, unless
`--no-cache`), `github.com` (nixpkgs and the owner's libraries, by the commits of `flake.lock`),
`hackage.haskell.org` (the Haskell packages that the flake takes in other versions than nixpkgs'),
`bitcoincore.org` (the source of Bitcoin Core) and GitHub (that of Bitcoin Cash Node); the three last only for
what the caches lack.

`Haskoin.Store.Integration.Image` names the programs of the tests: the attributes `bitcoind`,
`bitcoin-cash-node`, `valkey`, `coreutils`, `openssl` and `curl` of `legacyPackages.SYSTEM.test-programs`. On
Podman, podman-test realises each in its Nix volume (from the same caches) and runs it in a container of
`docker.io/nixos/nix`, with the volume's store mounted at `/nix`. The tests build nothing (podman-test's
`BuildsRefused`), so a missing program fails its test with the command that builds it.
`Haskoin.Store.Services` checks the version of each program against the release that the tests expect.

## Upgrading the pinned node

1. Take the new release's checksums file, and check its signatures: for Bitcoin Core, `SHA256SUMS` and
   `SHA256SUMS.asc` against the keys of `bitcoin-core/guix.sigs`; for Bitcoin Cash Node, the signed
   `SHA256SUMS` of its announcements against `contrib/gitian-signing/pubkeys.txt`.
2. Move the node in haskoin-core (`nix/bitcoind.nix` or `nix/bitcoin-cash-node.nix`), then pin that commit of
   haskoin-core in the store's `flake.nix` and `stack.yaml` ([nix.md](nix.md), "The nodes"), and raise
   `release` in `test/Haskoin/Store/Services.hs`. `scripts/check-nix-pins` fails while the flake and that
   table differ.
3. Move the archive that `docs/installing.md` downloads (its version and SHA-256, from the same checked
   checksums) and the one of `scripts/release-tests.d/fleet-package.sh`.
4. Run the whole suite: every node test runs the new node. Then `scripts/pod-test`, for the pod's node.

## The pod

`containers/pod/install` installs a pod of the node, Valkey and the store for each network named, in Quadlet
units that systemd runs, and `containers/pod/uninstall` removes them. How to use them is the README's "Running
in a Podman pod" and [installing.md](installing.md); this section says how they are made, and why.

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

Each container needs its volumes (Quadlet adds `Requires=` and `After=` for each), and is bound to the pod: it
stops with it. The store needs the node and wants Valkey. Every container has a read-only filesystem
(`ReadOnly=true`; Podman mounts a small writable `/tmp` and `/run`), no new privileges, no capabilities, and
the image's ordinary user. State lives in the two volumes only. All three run the image of their network that
the installer built, `localhost/haskoin-pod-btc:latest`, which the units never pull (`Pull=never`), each its
own program: `bitcoind -conf=/etc/haskoin/bitcoin.conf -datadir=/data`, `valkey-server
/etc/haskoin/valkey.conf`, `haskoin-store`.

The units are written from one set of templates, `containers/pod/units/`, and the table
`containers/pod/networks`, which holds what differs between networks: the chain, the node's flag, the three
ports on the machine, the node's own RPC port, and whether the peers' port and the store's are published on
every interface or on `127.0.0.1` alone (on regtest). Nix reads the same table for the node's file
(`nix/settings.nix`). A `@NAME@` of a template is a value of the table. A line that starts with `@user@` is
written for a user install alone, `@system@` for a system install alone, and `@boot@` (the pod's `[Install]`)
unless `--no-boot` (Fedora's packages). Every unit starts with the line `# Written by containers/pod/install
of haskoin-store.`, by which the uninstaller tells the installer's files from the user's. `install --units
DIR` writes them into a folder and does nothing else: `QuadletSpec` checks them so.

What differs between the two ways is a few lines: the user install's pod has
`UserNS=keep-id:uid=1001,gid=1001` and `Network=pasta:--host-lo-to-ns-lo`; the system install's has
`ServiceName=haskoin-btc`, its volumes are mounted with `U`, its node lets the bridge's gateway in on its RPC,
and it has one file more, the drop-in `haskoin-btc-.container.d/user.conf` with `User=` and `Group=` of
`haskoin-store` (a drop-in folder whose name ends in a dash applies to every unit whose name starts so:
podman-systemd.unit(5)). The units of a system install go to `/etc/containers/systemd/`, where Quadlet reads
an administrator's units for root. A pod package ships the same units in `/usr/share/containers/systemd/`,
where Quadlet reads a distribution's, without the drop-in, which names ids of the machine and is written by
the package's script into `/etc/containers/systemd/` ([packaging.md](packaging.md), "The pod packages").
`QuadletSpec` checks all of it.

### The layouts

A pod runs all three programs, or leaves Valkey out (`install --redis`), or the node and Valkey (`--node-rpc`
too): [installing.md](installing.md#the-three-layouts-of-a-pod) says how to choose, and where the installer
keeps the choice. The units are the same in every layout, so a pod package's serve all three; the installer
adds drop-ins of its own, each named `layout.conf` and marked with its first line:

| Drop-in | In which layout | What it does |
| --- | --- | --- |
| `haskoin-btc-valkey.container.d/layout.conf` | redis, store | `ConditionPathExists=!/`: the service is skipped |
| `haskoin-btc-node.container.d/layout.conf`, `haskoin-btc-node.volume.d/layout.conf` | store | The same, for the node and its volume |
| `haskoin-btc-store.container.d/layout.conf` | redis, store | `EnvironmentFile=` names `secrets.env` beside it; for the store alone, the store's volume and the node's blocks folder (`:ro`) in place of the node's volume (an empty `Volume=` clears the unit's), and `NODE_BLOCKS` |
| `haskoin-btc.pod.d/layout.conf` | store | Publishes the store's port alone (an empty `PublishPort=` clears the pod's three) |

**Why a condition, not a mask or a removed unit.** A unit whose condition fails is skipped, not failed, and a
unit that requires it starts all the same (systemd.unit(5), "Conditions and Asserts"): the store keeps
`Requires=` of the node. systemd cannot take a dependency away in a drop-in, so without the condition the
store's unit would need changing, and a package's units cannot be. A Quadlet unit cannot be masked by a link
to `/dev/null` (Quadlet refuses it: no image), and a unit removed from a package comes back at its upgrade.
The root folder always exists, so the condition never holds.

**The passwords.** `secrets.env` holds `REDIS_URL` and, for the store alone, `NODE_RPC`, with the passwords
from the files of `--redis-auth` and `--node-rpc-auth` (percent-escaped as the store reads them). It is
written with mode 600, and Quadlet ignores it: only files ending in `.conf` are drop-ins. No password is on a
command line or in a unit, which any user can read; the store never shows them in its errors.

**Kept, and checked.** The drop-ins are the record of the layout: an install without a layout option reads
them and writes them again; one with an option replaces them all. A changed layout restarts the pod. The
uninstaller removes them, and the firewall of a system install opens no peers' port for the store alone.
`QuadletSpec` checks each layout through `install --units`; `quadlet -dryrun` on such a folder shows the
services that systemd gets.

### Why it is made this way

- **Installed, not linked; nothing at boot.** The units and the images are on the machine, and nothing refers
  to the checkout: it can be deleted. A pod starts on what the installer put there, with no network and no
  build. An upgrade is the installer run again from a newer checkout, by a person who has read the release's
  notes: a machine never builds and runs, unattended, whatever a tag holds. Plain unit files work on every
  Podman from 5.4.
- **All or nothing; only what changed restarts.** The installer builds every image with Nix while the pods
  run, and loads each under the tag that Nix gave it, which no unit names. Only if all succeed is each tagged
  `:latest`, the units written, and the pods restarted; otherwise the loaded images lose their tag and nothing
  else changes. So the node always runs the version pinned by the same release as the store, and every pod of
  a mode runs one release (the pods already installed in the mode are taken along). Each image carries its
  release in the label `org.haskoin.pod.version`, by which the installer refuses an older one, and its network
  in `org.haskoin.pod`, by which it finds and removes the older builds that no container uses. Nix builds the
  same image from the same source, to the byte, so the installer restarts a pod only if its image or its units
  differ from those installed.
- **The store is given no setting but its network.** It looks where it looks on any machine
  ([node.md](node.md)), so the pod puts things there: the node's data folder is mounted read only at the
  store's `~/.bitcoin` (where its `bitcoin.conf`, cookie and blocks are), the node's RPC answers on its
  default port of the pod's loopback, Valkey on port 6379, and `NET` in the image's environment names the
  network. The store reads the cookie, the password that the node writes at each start, so no password is in a
  unit.
- **The machine's systemd, nothing between.** The pod's service is `haskoin-btc.service` (the `.pod`'s
  `ServiceName=`), so an administrator types `systemctl start|stop|restart|status haskoin-btc` and `journalctl
  -u haskoin-btc-store`. Quadlet applies a unit's `[Install]` itself, and `systemctl enable` and `disable`
  refuse the services it writes: the pod starts at boot because its unit says so, and a drop-in with an empty
  `WantedBy=` takes that away (or a drop-in with `[Install]` adds it: Fedora's packages).
- **What is published.** The node's peer port on every interface, the node's JSON-RPC on `127.0.0.1` alone,
  since it controls the node, and the store's HTTP port, and nothing else. A pod of regtest, a chain of the
  machine alone, publishes all three on `127.0.0.1`. ZeroMQ, which has no password (port 28330, which no
  network of either node uses), and Valkey listen on the pod's loopback alone. A node whose peer port on the
  machine is not its network's default listens on that port itself (`port=`), since a node tells its peers the
  port that it listens on.
- **The published JSON-RPC reaches the node, and no one else does.** A node with no `rpcallowip` listens for
  its RPC on `127.0.0.1` and `::1` alone. For one user, pasta delivers a connection made to the machine's
  loopback to the pod's with `Network=pasta:--host-lo-to-ns-lo`, and the node's RPC answers there. For the
  machine, the pods are on a bridge of their own, `haskoin-store` (10.89.88.0/24), and a connection to the
  port published on the machine's `127.0.0.1` arrives at the pod's address on the bridge, from the bridge's
  gateway, 10.89.88.1. So the system install's node also listens on every address of its pod
  (`-rpcbind=0.0.0.0`) and lets in that gateway alone (`-rpcallowip=10.89.88.1`). The pod's address is
  reachable only from the machine and its other containers on that bridge, and the cookie is still needed. For
  the firewall's side, see [The firewall of a system install](#the-firewall-of-a-system-install).
- **Ready means ready.** Neither node tells systemd when it is ready, so Podman asks the node's RPC every two
  seconds until it answers (`HealthStartupCmd`), then every five minutes (`HealthCmd`), and tells systemd at
  the first answer (`Notify=healthy`). Both are lists (`["bitcoin-cli", ...]`): Podman gives a plain line to
  `/bin/sh`, which the image has not. The store, which stops at once when no node answers, starts after that.
  Valkey tells systemd itself (`--supervised systemd`, `Notify=true`). No unit waits for a time.
- **Let it crash.** Every container is started again five seconds after it stops (`Restart=always`,
  `RestartSec=5s`): the store stops when it loses Redis or its node, and comes back when they do. The five
  seconds keep a store that cannot start from hitting systemd's limit of five starts in ten seconds.
- **A node stops slowly.** The node is given 600 seconds to write its caches and stop, as Bitcoin Core's own
  unit gives it, and systemd waits 630, so that Podman stops it, not systemd. It starts with no limit of time:
  loading the index of a large chain takes minutes.
- **The store stops on SIGINT.** GHC turns SIGINT into an exception that unwinds the program; the image's stop
  signal is `SIGINT`, on which the node and Valkey stop cleanly too. The program handles SIGTERM the same way
  (`stopOnTerminate` of `Haskoin.Store.Startup`), and ends a stop that was asked for with exit code 0 (`main`,
  `app/Main.hs`): as the first process of a container, the runtime's second SIGINT to itself is ignored, and
  it would exit with 255.
- **Valkey keeps nothing on disk, and has no volume.** What the store keeps there, the fleet's tip, the mirror
  of the node's mempool and the cache of extended public keys, is rebuilt when Valkey starts empty. Its file
  says so (`save ""`, `appendonly no`). A snapshot would bring back an older state, which could make the store
  answer from behind what it already showed ([one-fleet.md](one-fleet.md), "The fleet only moves forward"). An
  empty Valkey makes the store stop and start again, then work.
- **Valkey can be left out.** No unit requires it, and the store only wants it: the store is given another
  Redis by `REDIS_URL`, the one setting of the pod that is the user's and not Nix's. The image is the same
  with or without Valkey, so the choice needs no build. A Redis on the machine's own loopback is not the pod's
  `127.0.0.1`: for one user, pasta forwards a port of the pod's loopback to the machine's (`-T,6379` added to
  the pod's `Network=` in a drop-in); for the machine, the pod reaches the machine at the bridge's gateway,
  10.89.88.1, where that Redis must listen, and `REDIS_URL` names it. A Valkey bound there needs
  `net.ipv4.ip_nonlocal_bind=1`, else it fails at boot: the bridge exists only while a pod runs (tested by
  `pod-layouts`, [testing.md](testing.md)).
- **The uninstaller keeps the data.** A synced chain is days of work, so the volumes go only with `--data`. It
  removes only the files that start with the installer's line, and every step tolerates what is already gone,
  so it finishes a half-made install and runs from any checkout. With the last pod of a mode go what the
  installer made for its builds (the builder's image and the volume `haskoin-nix`, unless they were there
  before; the file `made` of `~/.local/share/haskoin-pod/` or `/var/lib/haskoin-pod/` says what it made), and,
  for a system install, the user `haskoin-store`, once no volume of the pods is left.
- **The node: what the store needs, a plain peer, and nothing more.** Its options are in a file that Nix
  writes, not on its command line. `nix/settings.nix` names every option, on or off, even where the node's
  default agrees, so that a new default changes nothing; what differs between the nodes is in its table
  `chains`. The wallet, Tor, UPnP and the indexes that the store does not read are off; an option that a node
  does not know stops it, so each comes from `bitcoind -help -help-debug` of the pinned version. `QuadletSpec`
  checks that the units give the node its file and its data folder alone; `scripts/pod-test` asks the running
  nodes for their indexes, ZeroMQ topics, wallet and services, and fails if a node logs an option refused or
  ignored, Tor, or a mapping.
- **`REPLACE_OLD_DATABASE`, only when asked.** `install --replace-old-database` writes it into the store's
  unit (a line of the template that starts with `@replace@`), so that a release whose database the store
  cannot convert deletes it and builds it again from the node's files rather than refuse to start. It is an
  option of the installer, not a drop-in: one word at the upgrade that needs it, gone at the next install
  without it.
- **The database checked before the swap.** Each image carries, as the labels
  `org.haskoin.pod.database.current` and `.oldest`, the version of the database that its store writes and the
  oldest that it opens (`containers/pod/database`, which `Haskoin.Store.Database.VersionSpec` checks against
  `currentVersion`). Without `--replace-old-database`, the installer refuses a new image whose store does not
  open the database that the running store writes, after the build and before it changes anything: the pods
  run on. An image without these labels counts as one that does not open it.
- **An image from a file.** `install --image FILE NETWORK` takes the place of the build with `podman load` of
  an archive, and then does what an install does after its build, for that network alone: the checks of its
  labels (network, release not older than the running image's, database), the units, the swap and the restart.
  It is the installer of the pod packages, which carry the archive, so that a package installs with no Nix and
  no network and its signature covers every byte that runs. Root gives the file to Podman on its input, so a
  file that `haskoin-store` cannot read is no obstacle. `containers/pod/archive` writes the archives at a
  release: the streams of `nix_build`, compressed in the builder with xz `-9` (the smallest of xz, zstd and
  gzip; Podman reads all three), with a block size of 64 MiB, so that two runs on one commit give one SHA-256.

### Which Podman

Podman 5.4 or later. The units use `.pod` units, drop-in folders, `Notify=healthy` and `StopTimeout=` of a
container (Podman 5.0), and `UserNS=` of a pod (5.3). Nothing newer than what Ubuntu 26.04 ships is used:
`StopTimeout=` of a pod (5.7) is left out, since the containers stop before the pod; and the network unit of a
system install names its bridge with `Options=com.docker.network.bridge.name=haskoin-store`, not with
`InterfaceName=`, which the Quadlet of Podman 5.4.2 refuses. Quadlet's dry run accepts the units of both ways,
for every network, on the Podman of Debian 13, Ubuntu 26.04 and Fedora 45.

In a drop-in, an empty value clears a list, as in systemd: `PublishPort=` removes the pod's ports, and the
lines after it are the new list. A key that takes one value, such as `Exec=`, takes the last one.

### The firewall of a system install

A port that a rootful pod publishes is not a socket of a program on the machine: netavark writes it into the
kernel's firewall (its nftables driver, on Debian 13, Ubuntu 26.04, Fedora 45 and NixOS 26.11).

- **The pods' network.** Every pod of a system install is on one Podman network, `haskoin-store` (the Quadlet
  unit `haskoin-store.network`, the bridge interface of the same name, subnet 10.89.88.0/24, with no DNS of
  Podman's on the gateway: a pod uses the machine's resolvers). A firewall can name that interface and no
  other traffic of Podman's. A change of the subnet (a drop-in of the unit) needs the node's `-rpcallowip` to
  name the new gateway.
- **nftables.** netavark keeps its rules in a table of its own, `inet netavark`: a destination NAT from each
  published address and port to the pod's address on the bridge, and a masquerade of what the pod sends out,
  so that its node reaches its peers. `sudo nft list table inet netavark` shows them.
- **firewalld (Fedora).** netavark puts the pods' network in the `trusted` zone ("All subnets of
  Podman-managed networks will be automatically added to the trusted zone", netavark-firewalld(7)), and
  firewalld's forward chain accepts DNATed traffic: the published ports (the peers' port, the store's port)
  are reached from other machines with the zone `public` and no port opened; opening them there changes
  nothing. The pods' own outbound traffic (DNS, peers) works. The installer adds no rule. To keep a port to
  this machine, publish it on `127.0.0.1` in a drop-in of the pod (`PublishPort=` empty, then the list, as
  regtest does). `StrictForwardPorts=yes` of firewalld is the other way, but a rootful pod that publishes
  ports no longer starts under it (netavark-firewalld(7)): keep it off, its default.
- **ufw (Ubuntu).** ufw sets the forward policy to drop. With ufw on and no rule, the pods' traffic out is
  dropped (the node resolves nothing and has no peers), and so is a published port from outside, whether or
  not `ufw allow PORT/tcp` was given: that rule is for the machine's own ports (the INPUT chain), not for
  forwarded ones. The node's RPC, published on `127.0.0.1`, is dropped from outside by both firewalls. Debian
  has no firewall on by default.

**What the installer does for ufw.** When `ufw status` says active at the install (the installer with
`--system`, and the postinst or `%post` of a pod package), the installer adds these rules, each with a
comment, and prints one line that says what it added:

```sh
# the pods out
sudo ufw route allow in on haskoin-store comment haskoin-store-pod
# the store's port, inside the pod
sudo ufw route allow out on haskoin-store to any port 3000 proto tcp comment haskoin-store-pod-api
# the peers' port of each public network (here btc)
sudo ufw route allow out on haskoin-store to any port 8333 proto tcp comment haskoin-store-pod-btc
```

The ports are those inside the pods, where netavark's NAT has sent the traffic: 3000 for the store (one rule
serves all the networks), and the peers' port of each network that publishes on every interface (none for
regtest). The first rule goes with the last pod. The uninstaller removes the rules of the pods it removes
(`sudo ufw show added | grep haskoin-store-pod` lists them), and never those that it did not add. If ufw is
off or absent at the install, the installer adds nothing: when you turn it on later, run the lines above for
your networks (the peers' port is in `containers/pod/networks`), or install again (for a pod package, `sudo
apt install --reinstall haskoin-store-pod-NETWORK` or `sudo dnf reinstall haskoin-store-pod-NETWORK`).

To keep the store's port to the machine whatever the firewall, publish it on `127.0.0.1` in a drop-in of the
pod (`PublishPort=` empty, then the list). A user install is simpler: pasta holds a socket, and the machine's
firewall decides as for any program.

### The layout before 3.0.0

A pre-release of 3.0.0 installed the machine's pods another way: in the rootless Podman of `haskoin-store`,
with a home in `/var/lib/haskoin-store`, sub-ids, lingering, and a system unit
`/etc/systemd/system/haskoin-NETWORK.service` that called that user's systemd (with `SELinuxContext=` on
Fedora). The installer of this release looks for it (that system unit, the lingering of `haskoin-store`, its
units in `~/.config/containers/systemd/`, its volumes) and stops, with one message, rather than install beside
it. The uninstaller of this release still removes it:

```sh
sudo containers/pod/uninstall --system btc
```

Without `--data` it keeps the old volumes, and with them the user and its home. Nothing carries them over to
the new layout: remove the rest with `sudo containers/pod/uninstall --system --data btc`, and an install
starts from nothing. The node downloads and checks the chain again (days on Bitcoin's main network, less on
Bitcoin Cash), and the store builds its database from the node's files once it has them ([Where the data
is](../README.md#where-the-data-is)). The uninstaller also kills what that user still runs first, since
`userdel` refuses a user whose rootless Podman keeps a pause process outside its user manager.

### Store 2

The installers stop when they find a Store 2 on the machine (it has to be removed by hand):
[installing.md](installing.md#an-installation-already-there).

## Which Redis: the user's or the machine's

`chooseRedis` (`Haskoin.Store.RedisChoice`) decides, and does nothing else: no write, only a probe of the
default port. In order:

1. **A Redis that the user set** (`--redis-url`) is used as set, and not probed.
2. **A Redis on the default port**: something accepts a connection on `127.0.0.1:6379`, or, when that is
   refused, on `[::1]:6379`. It is asked `PING`, and used if it answers `+PONG` (tested on both addresses,
   with Valkey).
3. **Nothing there**: both connections refused (or the machine has no `::1`). The store does not start
   (`RedisMissing` of `Haskoin.Store.Resolve`), and its error names `--redis-url` and the README's section
   "Running in a Podman pod" (tested).

Anything else on the default port is an error that says what to do, never a guess:

| What the default port does | Error | Tested with |
| --- | --- | --- |
| answers, and not as Redis | `DefaultNotRedis`, with its first line | a server that sends an SSH banner |
| demands a password | `DefaultNeedsCredentials`: set the address with them | Valkey with `requirepass` |
| answers `PING` with another error | `DefaultRefusedPing` | not tested |
| accepts and says nothing for 5 s | `DefaultSilent` | a server that never answers |
| fails otherwise than refused | `DefaultUnreachable` | not tested |

The wait of 5 seconds is the `busy-reply-threshold` of Redis and Valkey.

Unix sockets are not looked at. A distribution's Redis or Valkey may listen on one
(`/run/redis/redis-server.sock`, `/run/valkey/valkey.sock`) and on no port: set it as the store's Redis to use
it.

### Sharing a Redis with other programs

Finding a Redis on the default port means that the store may share it. What the store's code does there (read,
not tested against a shared server):

- Every key, and the stream `fleet:events` in which the fleet's events travel, are under the prefix
  `hs3:NETWORK:` (`cachePrefix`), and nothing writes outside it.
- Nothing calls `FLUSHDB`, `FLUSHALL`, `SCAN`, `CONFIG` or the commands of persistence. It uses database 0
  unless the address names another.
- Nothing walks the keyspace. The emptying of the pool deletes its few keys by name (`docs/concurrency.md`,
  "The index of an area"). What it costs depends on the store's keys, and not on what else the database holds.
- The store does not set the eviction policy. It refuses a server whose policy may evict keys with no expiry
  (`allkeys-*`), whatever its `maxmemory` now, since the store's keys have none (`evictionProblem` of
  `Haskoin.Store.Startup`, read from `INFO memory`).

