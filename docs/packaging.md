# The packages of Debian, Ubuntu and Fedora

The store is installed on Debian, Ubuntu and Fedora from packages of the
system, which the repositories of `packages.haskoin.com` serve, signed
([installing.md](installing.md), "From a package"). This page is for the maintainer: how the
packages are built, signed and published, what is in them and why, which
rules of each distribution they follow, and when they must be built
again.

## In short

At a release, `haskell-release` does all of this by itself, through the
hooks of [release.d](../release.d/README.md): it builds before the tag,
and signs and uploads once Hackage has the package. By hand, from a
clean checkout of the commit to publish, with Podman and git on the
machine and the armored secret key of the repositories in a file:

```sh
containers/pod/archive --out ~/haskoin-pod-images all
packaging/build --pod-images ~/haskoin-pod-images all
containers/pod/setup --stamp ~/haskoin-install.sh
packaging/repo --key /path/to/secret-key.asc --out ~/haskoin-packages-site --install-script ~/haskoin-install.sh
```

The first writes the image of each network's pod as a file, built by
Nix ([The pod packages](#the-pod-packages)). The second builds the
packages of every target, each in a container of its system, and the
pod packages from those files. The third writes the copy of
`containers/pod/setup` that is published as `install.sh`, with the
commit of HEAD written in. The fourth turns every package built so far
into the signed repositories, in the folder that is served as
`https://packages.haskoin.com/`, with `install.sh` and its signature by
the same key. Then upload that folder: the packages first, the indexes
next, `install.sh` last ([Publishing](#publishing)). Nothing else is needed on the machine: no
Stack, no GHC, no tool of Debian or Fedora. The network is used: the
images of the systems, their packages, Stack, GHC, every Haskell library,
and the archives of the nodes.

1. One package of the store for each target, with the store's Haskell
   libraries compiled in (Stack, as every build of the store) and the C
   libraries of the system (RocksDB, libsecp256k1, GMP, zlib, the C
   library) loaded when it runs; its dependencies on them are found by
   the system's own tools.
2. A package of Bitcoin Core and one of Bitcoin Cash Node on every
   target, the projects' official releases unchanged: Debian and Ubuntu
   have no Bitcoin Core, and Fedora's cannot start again under its own
   SELinux policy once it has a block index
   ([SELinux on Fedora](#selinux-on-fedora)).
3. Installing the store's package starts and enables nothing. Removing
   keeps every database.
4. **The pod packages**, `haskoin-store-pod-NETWORK`, one a network, are
   the default way to install on these systems: each carries the image
   of its pod and installs the pod as `containers/pod/install --system`
   does. On Debian and Ubuntu the pod starts at the install; on Fedora it
   is installed off. An upgrade of the package is the upgrade of the pod.
5. Before 3.0.0, every package is a pre-release, whose version sorts
   below 3.0.0 and above the pre-releases before it.

## Words used here

- **Target**: a release of a system that gets packages, a line of
  `packaging/targets`: `trixie`, `forky`, `sid` (Debian), `resolute`,
  `stonking` (Ubuntu), `fedora45`.
- **Package**: a `.deb` (Debian, Ubuntu) or `.rpm` (Fedora) file: the
  files to install, with the names of the packages it needs, recommends
  or conflicts with, and scripts that run around the install.
- **Repository**: a folder served over HTTPS that holds packages and
  **indexes**, the lists of what it holds, signed with a key that the
  user's machine trusts. APT (Debian, Ubuntu) and DNF (Fedora) each have
  their own layout.
- **Suite**: what a Debian user writes to choose a release: a code name
  (`forky`) or a name of its role (`testing`).
- **Conffile** (Debian), **`%config(noreplace)`** (Fedora): a file of
  settings in `/etc` that an upgrade does not overwrite if the
  administrator edited it.
- **Recommends**: a weak dependency, installed with the package by
  default, but not required: the administrator may remove it or decline
  it.
- **Unit**: a service of systemd. A **template** unit, `haskoin-store@`,
  has one instance for each network, `haskoin-store@btc`.
- **Pre-release**: a package built from the development branch before
  the release of its version.
- **Pod package**: `haskoin-store-pod-NETWORK`, the Podman pod of one
  network (README, "Running in a Podman pod") as a package, with
  `haskoin-store-pod-common`, what the pods share.
- **Image archive**: the image of a network's pod written as one file,
  `haskoin-pod-NETWORK.tar.xz`, by `containers/pod/archive`, or by
  `scripts/publish-images pod-check --out DIR`, which pulls the images
  that `containers/pod/images` names from ghcr.io: at a release the
  packages hold the published images, built once.

## The targets

| Target | System | Image | Suite | Our nodes |
| --- | --- | --- | --- | --- |
| `trixie` | Debian 13, stable | `debian:trixie` | `trixie`, `stable` | Bitcoin Core, Bitcoin Cash Node |
| `forky` | Debian 14, testing | `debian:forky` | `forky`, `testing` | Bitcoin Core, Bitcoin Cash Node |
| `sid` | Debian unstable | `debian:sid` | `sid`, `unstable` | Bitcoin Core, Bitcoin Cash Node |
| `resolute` | Ubuntu 26.04 LTS | `ubuntu:26.04` | `resolute` | Bitcoin Core, Bitcoin Cash Node |
| `stonking` | Ubuntu 26.10 | `ubuntu:26.10` | `stonking` | Bitcoin Core, Bitcoin Cash Node |
| `fedora45` | Fedora 45 | `fedora:45` | `45` | Bitcoin Core, Bitcoin Cash Node |

Only x86-64. `packaging/targets` is the table that every script reads; a
new target is a new line there ([When to build again](#when-to-build-again)).

### Debian 13 (stable)

Debian 13 gets packages. Its libraries are older than any the store had
run on (RocksDB 9.10.0, libsecp256k1 0.5.0, GMP 6.3.0, zlib 1.3.1), so
the trial was the whole test suite, not a build alone:
`scripts/release-tests suite-vm debian` builds the store with Stack in a
fresh machine of Debian 13 against those libraries and runs `haskell-dev
test --release`, with Debian's Podman 5.4.2 for the nodes and Valkey. On
9 December 2026 (commit 89e4f155 before the rebase onto `haskoin-lite`):

```
1535 examples, 0 failures, 2 pending
suite-vm debian: Debian 13 (trixie)
  haskell-dev test --release                       ok        51:55
```

A first run had failed 69 tests, each at Podman's first container ("sd-bus
call: Interactive authentication required"): the test's machine, not
Debian 13 (`suite_vm.py` now starts the user's systemd again with its
D-Bus, as a login would).

Debian 13's own compiler of Haskell cannot build the store at all, which
is why the packages use GHC 9.12.4 as Stack downloads it. With Debian
13's `ghc` 9.6.6 and `cabal-install` 3.10.3.0, `cabal build --dry-run
exe:haskoin-store` in `debian:trixie` refuses at once:

```
Error: cabal: Could not resolve dependencies:
[__0] next goal: haskoin-store (user goal)
[__0] rejecting: haskoin-store-3.0.0 (conflict: requires unknown language
GHC2024; did you mean GHC2021?)
```

and `base` 4.18 of that GHC is outside the bound `^>= 4.21.2.0` of
`package.yaml` too.

## What the packages hold

| Package | Files | Units | Settings |
| --- | --- | --- | --- |
| `haskoin-store` | `/usr/bin/haskoin-store`; README, CHANGELOG, licence in `/usr/share/doc/haskoin-store`, with the licences of the Haskell libraries compiled in (`haskell-licenses.txt`) | `haskoin-store@.service` | `/etc/haskoin-store/{btc,bch}/store.env` |
| `haskoin-bitcoin-core` | `/usr/bin/bitcoind`, `/usr/bin/bitcoin-cli`, their manual pages | `bitcoin.service` | `/etc/bitcoin/bitcoin.conf` |
| `haskoin-bitcoin-cash-node` | `/usr/bin/bitcoind`, `/usr/bin/bitcoin-cli`, their manual pages | `bitcoin-cash-node.service` | `/etc/bitcoin-cash-node/bitcoin.conf` |

The programs of the nodes are those of the official archive, byte for
byte (the build checks it), at the version and SHA-256 that
`packaging/nodes/releases` pins: one pin for both, which
`scripts/check-nix-pins` compares with Nix's. Only the server programs:
no wallet program, no graphical one, no test program.

`haskoin-store` **recommends** a node of Bitcoin (`bitcoind` on Debian
and Ubuntu, which `haskoin-bitcoin-core` provides; `haskoin-bitcoin-core`
on Fedora) and Valkey or Redis, and **suggests**
`haskoin-bitcoin-cash-node`. It requires neither: a node or a Redis
elsewhere will do. On Fedora 45, `dnf install` installs the recommended
packages unless told `--setopt=install_weak_deps=False`, as `apt-get
install` does on Debian and Ubuntu.

### The node's place, and the store's user

Fedora's package of Bitcoin Core, `bitcoin-core-server`, comes with its
unit, `bitcoin.service`: the user `bitcoin`, `-conf=/etc/bitcoin/bitcoin.conf`
(a file that the package does not ship, and without which the node does
not start), `-datadir=/var/lib/bitcoin`. Our node packages copy its
layout, so that the steps read alike on every system, and so that the
node's data stays where Fedora's policy expects it:

| | Bitcoin Core | Bitcoin Cash Node |
| --- | --- | --- |
| Unit | `bitcoin.service` | `bitcoin-cash-node.service` |
| User | `bitcoin` | `bitcoin` |
| Settings | `/etc/bitcoin/bitcoin.conf` | `/etc/bitcoin-cash-node/bitcoin.conf` |
| Data | `/var/lib/bitcoin` | `/var/lib/bitcoin-cash-node` |

The settings are those that the store needs (README, "The node"): the
index of coin statistics, the ZeroMQ messages on 127.0.0.1:28332, no
wallet, no Tor service, no port asked of the router. Bitcoin Cash Node
refuses an option of Bitcoin Core (`zmqpubsequence`) and Bitcoin Core
ignores those of Bitcoin Cash Node, so each node has its own file.

The store runs as the user `bitcoin`. Bitcoin Core 32 makes every file
readable by its own user alone, whatever the umask (it has no
`-sysperms` any more), and the store reads the node's block files and
its cookie: a shared group would not let it. Its home,
`/var/lib/haskoin/NET`, holds its database, and
`.bitcoin/bitcoin.conf` there links to the node's settings file. That
file names the node's data folder (`datadir`, the same as the unit
gives), so the store finds the node's RPC, cookie and block files as
`bitcoin-cli -conf=/etc/bitcoin/bitcoin.conf` would. A link to the data
folder itself would not do: the settings are in `/etc`, not in the data
folder, and the store would not see a port or a network changed there.

The two node packages install the same `/usr/bin/bitcoind`, and so
conflict: from packages, a machine runs one node. Both conflict with the
packages of other Bitcoin nodes of the systems (`bitcoind`,
`bitcoin-knots` on Debian; `bitcoin-core-server`, `bitcoin-core-utils`
and `bitcoin-core-selinux` on Fedora). When a
system adds its own package `bitcoind`, installing it replaces ours
(they conflict, and ours is named `haskoin-bitcoin-core` so that it is
never taken for the system's); `haskoin-store`'s recommendation is
then met by the system's package.

### The rules of each system, and how they are met

Installing enables and starts nothing. Fedora's rules for services
enabled by default (Packaging Guidelines, "DefaultServices") say: "The
service MUST NOT require configuration before it starts properly", and
"MUST NOT listen on a network socket for connections originating on a
separate physical or virtual machine": a node listens to its peers, and
the store needs its network chosen. Debian packages are built with
`dh_installsystemd --no-enable --no-start`; RPM packages call no
`%systemd_post`, which would apply the presets.

Debian Policy 10.7.3: "local changes must be preserved during a package
upgrade, and configuration files must be preserved when the package is
removed, and only deleted when the package is purged". Every file of
settings is a conffile in `/etc`. 10.7.4: "The maintainer scripts must
not alter a conffile of any package, including the one the scripts belong
to", and "Two packages that specify the same file as a conffile must
conflict". No script of ours edits a file of settings; the two node
packages own different files.

Fedora, "Configuration Files": "use `%config(noreplace)` instead of plain
`%config` unless your best, educated guess is that doing so will break
things", and "Don't use %config or %config(noreplace) under /usr". Every
file of settings is `%config(noreplace)` in `/etc`.

No package of ours changes a file of another package, so no diversion
(Debian), trigger (RPM) or edit by a script is needed: each file of
settings belongs to the package that installs it. The first design gave
Fedora's own node its settings by adding `/etc/bitcoin/bitcoin.conf`, a
file that `bitcoin-core-server` reads and does not ship; a drop-in of
its unit (`/usr/lib/systemd/system/bitcoin.service.d/`, which Fedora's
"Systemd" page allows: "Unit drop-ins *must* be shipped in appropriate
sub-directories" of `%{_unitdir}`, "and *must not* be marked as
`%config`") would have done too. Neither survived Fedora's SELinux
policy, below.

### SELinux on Fedora

The owner's rule: SELinux stays enforcing, with no permissive domain and
no policy module of ours. What was tried, in a fresh machine of Fedora 45
(SELinux enforcing), with `bitcoin-core-server` 32.1-2.fc45 and its
policy `bitcoin-core-selinux` 0.4-1.fc45, its unit unchanged and only
`/etc/bitcoin/bitcoin.conf` written (the trial script is not kept in the
repository; the denials are those of `/var/log/audit/audit.log`):

1. **Main network, ZeroMQ on 127.0.0.1:28332**: the node starts, but
   publishes nothing (`getzmqnotifications` answers `[]`):
   `avc: denied { name_bind } ... src=28332 scontext=system_u:system_r:bitcoin_t:s0
   tcontext=system_u:object_r:unreserved_port_t:s0 tclass=tcp_socket`.
   The policy lets the node bind the ports it labels `bitcoin_port_t`
   alone: 8332, 8333, 8334, 18332, 18333.
2. **Regtest, its default ports**: the node stops at once, "Binding RPC
   on address 127.0.0.1:18443 failed ... Permission denied (13)", the
   same denial for port 18443. Testnet4 (48332, 48333) is refused alike.
3. **Regtest on ports 18332 and 18333, ZeroMQ on 8334** (ports of the
   policy): the node's second start stops at "Fatal LevelDB error: IO
   error: /var/lib/bitcoin/regtest/blocks/index/000005.ldb: Permission
   denied", with
   `avc: denied { map } ... path="/var/lib/bitcoin/regtest/blocks/index/000005.ldb"
   scontext=system_u:system_r:bitcoin_t:s0 tcontext=system_u:object_r:bitcoin_var_lib_t:s0`.
   The policy allows the node to read and write its files but not to map
   them, and LevelDB maps its table files: once the block index has one,
   which happens on any network after a restart, Fedora's node no longer
   starts. The policy's rules, decompiled, have no `map` for
   `bitcoin_var_lib_t`.

A port could be labelled (`semanage port`), but the map of the node's own
files needs a rule that only a policy module can add. So Fedora 45 gets
`haskoin-bitcoin-core` too, as the owner allowed when Fedora's node is
unsuitable. It conflicts with `bitcoin-core-server`, `bitcoin-core-utils`
and `bitcoin-core-selinux`: without that policy, `/usr/bin/bitcoind` is an
ordinary program (`bin_t`), and the node runs as any service of the
system does (`unconfined_service_t`), with the same unit, user, settings
and data folder as Fedora's. The store runs in that domain too.

The pod packages need nothing of SELinux either. Their pods are started
by root's Podman (`conmon` as `container_runtime_t`), and the containers
run with Podman's usual label for containers (`container_t`, with
categories of their own); `scripts/release-tests pod-package-vm fedora`
finds no denial after the install, a reboot, an upgrade and the
uninstall. A pre-release whose system unit called the user manager of
`haskoin-store` was refused by SELinux, and needed `SELinuxContext=`; it
is gone.
`scripts/release-tests package-vm fedora` checks it with SELinux
enforcing. When Fedora's policy gains the map of the node's files, the
package can go, and `haskoin-store` recommend `bitcoin-core-server`
again.

Users are made by the system's own means: a `sysusers.d` file, which RPM
6 on Fedora 45 reads itself ("When `rpm` installs a package with such
`Provides`, it shall create the users and groups according to those
definitions", "Users and Groups"), and `dh_installsysusers` on Debian
and Ubuntu. The folders of data are `tmpfiles.d` lines. The user stays
after a removal, as both systems keep the users of packages.

Removing keeps the data: `/var/lib/haskoin` and the nodes' folders.
Debian's purge deletes the settings and prints what it kept, and the
command to delete it: a database takes hours to build again, and only
the administrator decides to delete one.

## The pod packages

The pod of a network, the node, Valkey and the store in a pod of root's
Podman, run by the machine's systemd, with the three programs running as
the system user `haskoin-store`, as a package of the system. The owner's
decision of 2026-12-09: the pod packages are the default way to install
on Debian, Ubuntu and Fedora, and how upgrades are delivered there: the
package manager upgrades the pod with the rest of the system, and
nothing else upgrades it.

### What they hold

| Package | Architecture | What it holds |
| --- | --- | --- |
| `haskoin-store-pod-common` | all | `containers/pod/install`, `uninstall` and what they read (`common.sh`, `networks`, `database`, the templates of the units) in `/usr/lib/haskoin-store-pod/`; a `sysusers.d` file for the system user `haskoin-store` (no home, no shell) |
| `haskoin-store-pod-NETWORK` (`btc`, `bch`, `btctest4`, `bchtest4`, `btcreg`, `bchreg`) | amd64 | the image archive of the network, `/usr/lib/haskoin-store-pod/images/haskoin-pod-NETWORK.tar.xz`, and its six Quadlet units in `/usr/share/containers/systemd/`, where Podman reads a distribution's units for root (podman-systemd.unit(5)) |

Sizes, of a pre-release: 43 MB a network of Bitcoin, 56 MB a network of
Bitcoin Cash, 103 kB (`.deb`) or 29 kB (`.rpm`) the common package. The
regtest packages are for tests and developers. The image is inside the
package, so the install needs no Nix, no build and no download but the
package, and the signature of the repository covers every byte that
runs.

`packaging/pod/stage` lays out the files of each package for the
`.deb` (`packaging/pod/debian/`) and the `.rpm` (`packaging/pod/rpm/`)
alike; the networks come from `containers/pod/networks`, so a network
added there gets a package. The `.deb` files are built once, in a
container of Debian 13, and serve every APT suite: they hold no program
of the distribution, and their dependencies have the same names on every
target. `packaging/repo` puts them in one pool of each family,
`pool/pod/`, which the indexes of every release of the family list
beside the release's own pool. The `.rpm` files are built for each
Fedora target, with its `%{?dist}`. Their dependencies: `podman (>=
5.4)` and `systemd`; Podman brings its bridge's helper, netavark. The
common package needs `passwd` (`useradd`, `userdel`). No `passt` and no
`uidmap`: a pod of root's Podman needs neither pasta nor sub-ids.

### What the package's scripts do

The pod runs exactly as `containers/pod/install --system` installs it
from a checkout: the same units, the same user. The scripts call that
installer and uninstaller, with two options for them: `--image FILE`,
the image from the package's archive in place of a build, and
`--packaged`, which leaves the units to the package and writes only the
drop-in of the ids of `haskoin-store`,
`/etc/containers/systemd/haskoin-NETWORK-.container.d/user.conf`
(docs/containers.md, "The units").

| When | Debian, Ubuntu | Fedora |
| --- | --- | --- |
| Install | the user made (`sysusers`), the image loaded into root's Podman, the drop-in of its ids written; the pod starts at boot (its `[Install]`) and is started now | the same, but the units have no `[Install]`: nothing starts, now or at boot, until the administrator says so (the script, which starts it unless told `--no-start`, or the drop-in of [installing.md](installing.md)) |
| Upgrade | the new image loaded while the pod runs; then a running pod restarted on it; then the pod started, as debhelper's packages start their services at an upgrade: a pod that was stopped starts, unless it was taken out of the boot or `policy-rc.d` forbids it | the new image loaded, a running pod restarted on it, a stopped one left stopped |
| Remove | the pod stopped; its containers, image and drop-in of ids removed, the units gone with the package; the volumes kept | the same |
| Purge (Debian) or the documented command (Fedora) | the volumes of the network and the drop-ins of its units deleted; with the last pod, the user | `sudo /usr/lib/haskoin-store-pod/uninstall --system --data NETWORK`, before `dnf remove`, which takes the common package with it (dnf removes what was installed as a dependency only), the same result |

What each rule asks, and how it is met:

- **Starting at install follows each system.** Debian Policy 9.3.3.1:
  "The default behaviour is to enable autostarting your package's
  daemon". The pod's service is written by Quadlet at each
  daemon-reload, so debhelper's tools, which enable and start the units
  of systemd's folders, have nothing to act on (`dh_installsystemd` is
  left out). The units' `[Install]` makes the pod start at boot, and the
  postinst starts it once its image is in, as `deb-systemd-invoke` would:
  not if `policy-rc.d` forbids it (an answer of 101), and not if the
  administrator took the pod out of the boot with a drop-in of an empty
  `WantedBy=`, Quadlet's way to disable a service. Fedora:
  "DefaultServices" forbids a service on by default that listens for
  other machines (above), and the owner chose what Fedora's users expect:
  off. Fedora's units are written with no `[Install]` (`install --units
  --no-boot`); Fedora's presets cannot enable a Quadlet service, which
  `systemctl enable` refuses. `containers/pod/setup`, run by the
  administrator, adds the `[Install]` in a drop-in of `/etc`
  (`haskoin-NETWORK.pod.d/boot.conf`) and starts the pod, unless told
  `--no-start`: the package stays off, and the person who runs the
  script decides. The scriptlets are plain: `%post` runs the
  installer, `%preun` (at the removal) stops the pod and runs the
  uninstaller, `%postun` reloads systemd, so that Quadlet writes the
  services again from the units that are left.
- **A failed upgrade changes nothing.** The installer loads the new image
  and checks it before it touches the pod: a failure ends the script with
  an error, and the pod runs on, on the old image (the old image stays
  tagged; the new units are written only after). On Debian the package
  is left half-configured and apt says so; on Fedora a failed `%post` is
  reported by RPM, which keeps the new package installed.
- **The units are files of the package**, in
  `/usr/share/containers/systemd/`, where Quadlet reads a distribution's
  units for root, not in `/etc/containers/systemd/`, which belongs to the
  administrator. What depends on the machine, the ids of `haskoin-store`
  that each machine picks, is the drop-in that the postinst writes into
  `/etc` (a drop-in of `/etc` applies to a unit of `/usr/share`:
  podman-systemd.unit(5)). `QuadletSpec` checks that the package's units
  are a checkout's system units without that drop-in.
- **The user.** Made by the systems' own means, a `sysusers.d` file (as
  the store's package, above): a system user, with no home and no shell.
  It needs no sub-ids and no lingering. Its comment is the installer's,
  so that `uninstall` knows it. The purge of the last pod package removes
  it, since nothing of it is then left.
- **SELinux stays enforcing** ([SELinux on Fedora](#selinux-on-fedora)),
  with nothing of ours: the pod is started by root's Podman as Fedora's
  policy expects of a system service in containers, and its containers
  get the usual labels of containers. No policy module, no permissive
  domain, no `SELinuxContext=`.
- **A pod of the machine is a package's or a checkout's.** `install
  --system` from a checkout refuses a network whose package is
  installed, and the package refuses a network installed from a
  checkout: remove that one first with `uninstall --system NETWORK`,
  which keeps the data, then install the package, which finds it.
- **Settings.** What an install from a checkout lets one change, the
  package lets one change the same way: drop-ins of the units in
  `/etc/containers/systemd/NAME.d/` (the
  store's port or a Unix socket, a Valkey of one's own, the node's RPC
  users: README, "Running in a Podman pod"), which no install or upgrade
  touches. No settings file of its own: Quadlet's drop-ins are the
  configuration of Quadlet units, and a second way would say the same
  thing twice. The data is in root's Podman's volumes,
  `/var/lib/containers/storage/volumes/`; a mount there moves it.
  `--replace-old-database` is not offered (below).

### The database at an upgrade

A package upgrade never deletes or replaces a database by itself. The
rule, confirmed by the owner on 2026-12-09:

1. Within Store 3, every release opens the database of the release
   before it, as it is or by a migration (CLAUDE.md, "Database
   migrations").
2. A release that could not would ship under new package names, as
   PostgreSQL's packages do for a major version (`postgresql-16`,
   `postgresql-17`): an ordinary upgrade can then never meet it, and the
   administrator moves to the new packages on purpose.
3. The script checks it anyway: each image carries, as labels, the
   version of the database that its store writes and the oldest that it
   opens (`containers/pod/database`); the installer refuses, before it
   touches the running pod, a new image that does not open the database
   of the running one. The pod runs on, and the package manager reports
   the failure.

**At a release**, before building: if `currentVersion` changed, check
that `containers/pod/database` says `oldest` at most the version of the
previous release (`VersionSpec` ties both lines to the code). If it
cannot, the pod packages of that release get new names, and the README
says how to move.

### The script that installs anywhere

`containers/pod/setup` is the one command of the README for any Linux,
published as `install.sh` and run as `curl -fsSL
https://packages.haskoin.com/install.sh | bash`. What a user sees of
it, its options and its questions, is in
[installing.md](installing.md), "The script". For the maintainer:

- It reads `/etc/os-release`. On a release of `packaging/targets` it
  adds the repository (the key is written in the script, the sources or
  `.repo` file written as the commands of installing.md write them) and
  installs `haskoin-store-pod-NETWORK`, or with `--native` the native
  packages. On any other Linux, a processor other than x86-64, or with
  `--direct`, it runs `containers/pod/install`. On NixOS it stops, and
  says where to look.
- It finds what is installed (the packages by `dpkg-query` or `rpm`, the
  pods of a checkout by their units), and offers to upgrade or remove
  it. `--uninstall` is the way back for each way; where nothing is
  installed, `--uninstall --remove-repository` removes the repository
  alone, with no source fetched. On Fedora that includes the key that
  dnf imported into rpm's keys (`rpmkeys --delete`).
- Before an install, it compares the room that the networks need with
  the free space where the data goes. The figures are a table in the
  script, measured on the owner's server; move them when a release
  finds the chains much larger.
- It is made to be piped into bash: every command is in `main`, called
  by the last line, so a download cut short runs nothing; its questions
  read `/dev/tty`, and its commands get the terminal or nothing as their
  input, never the rest of the script. `QuadletSpec` pipes it into bash
  cut at three places, and checks that nothing runs, and that each way is
  taken on its systems (`--dry-run`, with `HASKOIN_SETUP_OS_RELEASE` and
  `HASKOIN_SETUP_MACHINE`).

It is a script apart from the installer: the installer is what the
packages' scripts run, and must never add repositories nor call a
package manager.

Fetched alone, outside a checkout, its direct way needs the source of
its release: it fetches, with git, the commit written in its line
`release_commit`, and checks that it got that commit. Tags are not
used: they are not signed, and a commit id names its content.
`containers/pod/setup --stamp FILE` writes the copy to publish, with the
commit of HEAD, from a checkout with nothing uncommitted.
`QuadletSpec` checks that its list of releases is that of
`packaging/targets`.

### Publishing the script

The stamped copy is published as `install.sh`, at
`https://packages.haskoin.com/install.sh` (the address of the README and
of the script's header; on the server, `/srv/packages/install.sh`, plain
text, cached 5 minutes), at each release, last, after the repositories
and the packages that it installs, so that it never names a package that
is not there yet. People pipe it into bash, so it is the one file of a
release that nothing checks before it runs: hence its signature, for
those who download it first, and the address of the README, which
must keep serving the script of the newest release. It never pipes a
download into a shell itself: what it fetches is checked by git or by
the package manager.

**Its signature.** Beside it, `install.sh.asc` is its detached, armored
OpenPGP signature, by the key that signs the repositories
([The repositories](#the-repositories)). Hashes alone would say only
that a download is whole; a signature also says who wrote it, if the
reader checks the key's fingerprint against the page on GitHub
([installing.md](installing.md), "Reading and checking it first", says why the key fetched from the server proves
nothing alone). It is made where the key is already handled:
`packaging/repo --install-script FILE` copies the stamped file into its
output as `install.sh` and signs it in a container, with the key
imported into a GnuPG home in memory, then checks the signature against
the public key alone. One command signs everything, so that no second
place ever reads the secret key.

**Its upload** comes after the repositories (`release.d/packages/upload`,
then `install-script`). The server is reached by rsync alone, which
cannot rename files there, so the two files go in one rsync with
`--delay-updates`: rsync writes both aside on the server and renames them
into place together at the end. The alternative, the signature first and
the script a moment later, leaves a new signature beside the old script
for the time of a transfer; with `--delay-updates` a script and a
signature of two releases meet only between two renames. Either way, a
user who checks in that instant is refused, never misled.

## Versions

`packaging/version` prints the version of the commit HEAD, from
`package.yaml`:

- at a commit tagged `vX.Y.Z` (the version of `package.yaml`), `X.Y.Z`;
- otherwise `X.Y.Z~DATE.TIME.COMMIT`, the date and time of the commit
  in UTC and its first 8 hexadecimal digits:
  `3.0.0~20261209.093000.fd6e6602`;
- with `--release X.Y.Z` (`packaging/build --release X.Y.Z`), `X.Y.Z`
  before the tag exists: the hooks of a release build its packages
  before `haskell-release` makes the tag, and would otherwise build
  pre-releases. It refuses a version that is not `package.yaml`'s, and
  one whose tag names another commit, since that version was released
  from other code. An option rather than a variable of the environment,
  so that no shell left with a variable set builds a release by mistake.

`~` sorts before anything in both systems, so a pre-release sorts below
the release, and the date sorts later pre-releases above earlier ones;
the commit only tells apart two commits of the same second. The package
adds a revision and the target:

| System | Name of a pre-release |
| --- | --- |
| Debian, Ubuntu | `haskoin-store_3.0.0~20261209.093000.fd6e6602-1~ubuntu26.04_amd64.deb` |
| Fedora | `haskoin-store-3.0.0~20261209.093000.fd6e6602-1.fc45.x86_64.rpm` |

The target's part (`~debian14`, `~debiansid`, `~ubuntu26.04`, `.fc45`)
gives the same version two names on two targets, which share a pool
of files. A second build of one version for one target needs
`--revision 2`: a published file never changes under its name, since
the server and its clients keep `.deb` and `.rpm` files forever.

## Building

```sh
packaging/build [--work DIR] [--cache DIR] [--release X.Y.Z] [--revision N] [--only PACKAGE] [--test]
                [--pod-images DIR] TARGET... | all
```

For each target, in a fresh container of its image (at most 8
processors and 8 GB, `--cpus`, `--memory`), one after another:

1. the store, from `git archive HEAD` (changes not committed are left
   out): the system's build tools and C libraries installed, the pinned
   Stack (3.11.1, checked by SHA-256) builds it, then `dpkg-buildpackage`
   or `rpmbuild`, then `lintian` or `rpmlint`;
2. each node of the target's line, from its official archive, checked by
   SHA-256;
3. with `--test`, the store's test suite against the target's libraries
   ([What is tested where](#what-is-tested-where)). It runs as root of the
   container, so the one test that wants a folder the store cannot read is
   skipped, and the tests that need Podman report themselves pending;
4. with `--pod-images DIR`, the pod packages, from the image archives of
   `DIR` ([The pod packages](#the-pod-packages)): once for all APT
   targets (in `packages/pod-apt`), and for each Fedora target. About a
   minute and a half; `--only haskoin-store-pod` builds them alone.

The work folder (default `~/.cache/haskoin-packages`) holds the
downloads, a Stack root for each target (`stack/TARGET`: the Haskell
libraries, compiled against that target's C libraries, are never shared
between targets), the logs (`logs/TARGET.log`), and the packages
(`packages/TARGET`, with the reports of lintian and rpmlint in
`reports/`). A package already built is not built again without
`--force`. A first build of the store takes about 20 minutes for one
target; the next, with its Stack root, a few. `--cache DIR` keeps the
downloads and the Stack roots in `DIR` instead: a release builds into a
work folder of its own, which then holds its packages alone, and still
finds the libraries compiled before (`release.d/packages/build`).

### What lintian and rpmlint still say

What they report on the packages as built, and why it stays:

- **haskoin-store, no PIE, no BINDNOW, no FORTIFY:** GHC links the
  program itself, without the C compiler's hardening flags. The C code
  it calls is in the distribution's own libraries, built with them.
- **No manual page:** `haskoin-store --help` is the reference; the
  README is installed with the package.
- **systemctl in the maintainer scripts:** these lines are written by
  debhelper (`dh_installsystemd`), not by us.
- **The nodes' programs, `.comment` sections, embedded GMP and
  miniupnpc, manual pages "useless" or not compressed:** the programs
  are the official archives' own, byte for byte, as the README installs
  them; changing them would make them something else.
- **rpmlint, `/var/lib/...` 0750 and owned by `bitcoin`:** on purpose:
  the node's data and the store's are its user's alone, as in Fedora's
  own Bitcoin Core package.
- **rpmlint, spelling (mempool, bch, cli, conf, pre):** words of the
  trade, not mistakes.
- **rpmlint, `tmpfile-not-in-filelist`:** the stores' folders and the
  links to the node's settings are made by tmpfiles.d at install and
  boot, and stay with the data when the package goes.

## The repositories

```sh
packaging/repo --key FILE --out DIR [--work DIR] [--url URL] [--install-script FILE]
packaging/repo --key FILE --check-key
```

It takes every package of the work folder, signs, and writes into `DIR`,
laid out as served, with `install.sh` and its signature when given
`--install-script` ([Publishing the script](#publishing-the-script)):

```
DIR/debian/dists/{forky,sid,...}/      APT indexes: InRelease, Release, Release.gpg
DIR/debian/dists/{testing,unstable,...}/   the same indexes under the suite's role
DIR/debian/pool/RELEASE/main/h/PACKAGE/*.deb
DIR/debian/pool/pod/main/h/PACKAGE/*.deb   the pod packages, listed by every release
DIR/ubuntu/dists/{resolute,stonking}/  and ubuntu/pool/...
DIR/fedora/45/x86_64/                   signed RPMs, repodata/ with repomd.xml.asc
DIR/keys/haskoin-store.asc              the public key
DIR/keys/debian.sources, ubuntu.sources the APT sources (deb822, Signed-By)
DIR/keys/haskoin-store.repo             the DNF repository (gpgcheck=1, repo_gpgcheck=1)
DIR/install.sh, install.sh.asc          the stamped containers/pod/setup and its detached signature
```

The key of the repositories is ed25519, with the fingerprint
`41C5 E633 E172 F5F2 BB14  0A42 1220 3B59 9D72 65D7`; its public half
is `packaging/haskoin-store.asc`. APT (Debian 14, sid, Ubuntu 26.04 and
26.10) and RPM and DNF (Fedora 45) accept its signatures. `--key` is the
armored export of the secret key (`gpg --export-secret-keys --armor`),
read only inside the containers, imported into a GnuPG home in memory
that ends with them; nothing is left on the machine. `packaging/repo`
refuses a key other than the published one unless told `--other-key`
(the tests use a throwaway key). `--check-key` only sees that the key is
the published one and signs with no passphrase, in a container with no
network whose files are all in memory, and writes nothing: the check of
a release before its tag.

Debian's suites: each code name has its own indexes, with `Suite` the
role and `Codename` the code name, and the same indexes are copied under
the role's name, so that `Suites: forky` and `Suites: testing` both work
with files alone. APT checks that the code name of the indexes matches
what it saw last; when Debian makes forky the stable release, the copy
under `stable` changes code name, and a user who wrote `stable` is asked
by APT to accept it, as with Debian's own archive.

A later run adds to what `DIR` holds: package files are added, never
changed (a file of the same name but other content is refused) and never
removed; the indexes are written again with every version. A user of an
earlier package can always upgrade, or install that version again.

There is one exception, for the packages of the nodes
(`haskoin-bitcoin-core`, `haskoin-bitcoin-cash-node`). They repackage an
official archive, and their version does not change from one release of
the store to the next, so every release builds them again, and a build is
not the same byte for byte twice. For these two alone, a file of a name
that `DIR` holds already is not an error: the published file stays, the
new one is dropped, and the run prints a line that says so (`kept: ...
(a node package built again with other bytes: the file published
stays)`). That is safe because the name holds the node's version and the
package's revision: a change of the recipe in `packaging/nodes/` needs a
new `--revision`, which gives a new name, and so a new file is published.
The store's own packages and the pod packages keep the refusal, since a
different file under their name is always a mistake. (Keeping the built
node packages in `--cache`, or making them byte for byte reproducible,
would do the same with more machinery: the repositories folder already
holds the files that must not change.)

### Publishing

`DIR` is uploaded as it is, as the root of `https://packages.haskoin.com/`
(besides `/nix/`): first `debian/pool`, `ubuntu/pool` and the RPMs, then
the indexes (`dists/`, `repodata/`) and `keys/`, and `install.sh` with
its signature last. The server keeps package files in caches forever and
the rest for 5 minutes: in that order, an index never names a file that a
client cannot get. Every upload is `rsync -a --chmod=D755,F644`, never
`--delete`, so the old metadata files of DNF stay too. `DIR` is the same
folder at every release: the indexes are written from the packages that
it holds, and a folder that lacked the earlier ones would forget them.

At a release, `release.d/packages/upload` and `install-script` do this
in that order, then read back from `https://packages.haskoin.com/`
every signed index, compare it with what was sent and check its
signature against `packaging/haskoin-store.asc`, and ask for every
package file of the release ([release.d](../release.d/README.md)).

## When to build again

- **The pod packages** with every release of the store, and whenever
  the nodes, Valkey or the libraries of the flake move: the image is in
  the package. Write the images from the same commit
  (`containers/pod/archive all`; at a release, the hooks pull the
  published ones with `scripts/publish-images pod-check --out DIR`), then
  `packaging/build --pod-images`.

- **A new version of the store**: every target, `packaging/build all`.
- **A moved library** in Debian testing or unstable, or in a new Ubuntu
  or Fedora: when RocksDB, libsecp256k1 or another library that the
  program links gets a new soname, the package names the old one and
  stops installing. Build that target again with `--revision N+1` (or
  wait for the next commit), then `packaging/repo`. `apt-get install
  haskoin-store` in a fresh container of the target, or
  `scripts/release-tests package-install TARGET`, shows it.
- **A new Fedora** (46): a line
  `fedora46 fedora docker.io/library/fedora:46 46 - .fc46 core,cash` in
  `packaging/targets`, `packaging/build fedora46`; the `.repo` file
  needs no change, since it names `$releasever`.
- **A new Ubuntu**: a line for it; drop the line of a release past its
  end of life. `ubuntu.sources` names the first Ubuntu line of the
  table, the LTS.
- **A new Debian stable**: the code names move, the indexes under
  `stable`, `testing` follow the table's `Suite` column: change the
  column, add the new testing.
- **A new node** pinned in `packaging/nodes/releases`: its package on
  every target (`--only haskoin-bitcoin-core`).

## What is tested where

| Test | Where | What it proves |
| --- | --- | --- |
| `scripts/release-tests repo-sign` | packages of a few bytes, made in containers | `packaging/repo` alone, with a throwaway key: the key refused without `--other-key`, a repository made of the packages of one target alone, without those of Fedora, the indexes and `install.sh` signed and verified with the key's public half alone, the signature refused after one byte of the script changed and by the published key, a script not stamped refused; a node package built again with other bytes left as published, a store package with other bytes refused |
| `scripts/release-tests package-install all` | a fresh container of each target | the repository added with its key (and refused with another), the order of the versions, the install with recommendations, the libraries (`ldd`), the units (`systemd-analyze verify`), nothing enabled, an upgrade keeping data and edited settings, the nodes swapped, removal and purge |
| `scripts/release-tests package-vm ubuntu` | a fresh machine of Ubuntu 26.04 | the README's steps, from the repository served by the host: both nodes on regtest with their stores followed and healthy, a reboot, a removal |
| `scripts/release-tests package-vm fedora` | a fresh machine of Fedora 45, SELinux enforcing | the same, and the domains of SELinux of the node and the store |
| `scripts/release-tests package-suite forky sid stonking` | the build container of each | the test suite without Podman (the tests of the nodes and Valkey skip) |
| `scripts/release-tests suite-vm debian` | a fresh machine of Debian 13 | the whole suite against Debian 13's libraries |
| `scripts/release-tests pod-package-vm ubuntu` | a fresh machine of Ubuntu 26.04 (also debian, fedora) | the pod packages through `containers/pod/setup`: installed and healthy, a reboot, an upgrade to another image keeping the data, removed and installed again, an upgrade that fails leaving the old pod running, uninstalled leaving nothing |
| `scripts/release-tests pod-package-vm stonking` | a fresh machine of Ubuntu 26.10 (also forky, sid) | `setup`, the pod healthy, uninstalled |
| `scripts/release-tests pod-package-vm fedora44` | a fresh machine of Fedora 44, no package built for it | `setup`'s direct way: the pod built and installed, healthy, uninstalled |

forky, sid and stonking have no virtual machine here: the whole suite,
and the install in a running system, were not run there.

At a release, the hooks build the packages first, then run these tests
on those very files (`scripts/release-tests --release X.Y.Z WORK`,
[testing.md](testing.md), "Options"): the packages installed by the
tests are the ones published, built once.

## What a source package would take

These are binary packages only. A Debian source package (`.dsc`) or a
Fedora SRPM is built by the distributions' builders without the network,
from the sources it lists: it would need every Haskell library of the
store's snapshot and GHC 9.12.4 as sources of the package, or packaged
in the system, which none of these systems has at the versions the
store needs. Until then, the packages are built from git with the
network, as above.
