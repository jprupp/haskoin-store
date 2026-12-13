# The packages of Debian, Ubuntu and Fedora

The store is installed on Debian, Ubuntu and Fedora from a package of the
system, the pod of its network, which the repositories of
`packages.haskoin.com` serve, signed ([installing.md](installing.md), "The
pod package"). There is no package of the store alone, linked to the
libraries of the system: the store comes in the pod, and, as one static
file, from Nix. This page is for the maintainer: how the packages are
built, signed and published, what is in them and why, which rules of
each distribution they follow, and when they must be built again.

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
packages of every target, each in a container of its system. The third
writes the copy of `containers/pod/setup` that is published as
`install.sh`, with the commit of HEAD written in. The fourth turns every
package built so far into the signed repositories, with `install.sh` and
its signature by the same key. Then upload that folder: the packages
first, the indexes next, `install.sh` last ([Publishing](#publishing)).
Nothing else is needed on the machine: no Stack, no GHC, no tool of
Debian or Fedora.

1. **The pod packages**, `haskoin-store-pod-NETWORK`, one a network, are
   the way to install on these systems: each carries the image
   of its pod and installs the pod as `containers/pod/install --system`
   does. On Debian and Ubuntu the pod starts at the install; on Fedora it
   is installed off. An upgrade of the package is the upgrade of the pod.
2. **No package of a node.** There is no `.deb` or `.rpm` of Bitcoin Core
   or Bitcoin Cash Node. With the static store from Nix, the user brings
   his own `bitcoind`. Nodes come only in the pod packages, whose pods
   hold their own, and in the Nix flake ([The nodes](#the-nodes)).

The store is also built by Nix, as one static file that runs on any
Linux, and as the services of a machine ([nix.md](nix.md), "The static
build"; [nixos.md](nixos.md)). Neither is a package of the system, and
neither is built here.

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
- **Unit**: a service of systemd.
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

`packaging/targets` is the table that every script reads: one line a
target, with its family (debian, ubuntu, fedora), the container image
that builds it, its release, its suite and its version suffix (the
header of the file says what each word is). The targets are `trixie`
(Debian 13, stable), `forky` (Debian 14, testing), `sid` (unstable),
`resolute` (Ubuntu 26.04 LTS), `stonking` (Ubuntu 26.10) and `fedora45`.
Only x86-64. A new target is a new line there ([When to build
again](#when-to-build-again)).

## The nodes

We build no package of Bitcoin Core or Bitcoin Cash Node. Whoever
installs the static store brings his own `bitcoind`; the pod packages and
the Nix flake include theirs. A node comes from:

- **the pod packages** (and `containers/pod/install`): each pod holds its
  own node;
- **the Nix flake**: the services of [nix.md](nix.md) and
  [nixos.md](nixos.md) run one;
- **the user**, with the static store: Bitcoin Core from
  bitcoincore.org (Debian and Ubuntu have none), or his system's own
  package; Bitcoin Cash Node from its project. What the store needs of
  the node is in the README, "The node". Fedora's own package of Bitcoin
  Core cannot start again under its SELinux policy once it has a block
  index ([SELinux on Fedora](#selinux-on-fedora)): on Fedora, use the
  project's release.

The versions of the pods' nodes are pinned by haskoin-core's `nix/`
files, at the commit of haskoin-core that the flake pins;
`scripts/check-nix-pins` compares them with the versions that the tests
expect.

### The node beside a store

A store that runs beside the node reads its block files and its cookie.
Bitcoin Core 32 makes every file readable by its own user alone, so such
a store runs as the user `bitcoin`, as the unit of
[examples/fleet-units](../examples/fleet-units) does, with its home,
`/var/lib/haskoin/NET`, holding a link `.bitcoin/bitcoin.conf` to the
node's settings file. That file names the node's data folder, so the
store finds the node's RPC, cookie and block files as `bitcoin-cli
-conf=/etc/bitcoin/bitcoin.conf` would ([fleet.md](fleet.md), "The
stores").

### SELinux on Fedora

The rule: SELinux stays enforcing, with no permissive domain and no
policy module of ours. Fedora's own `bitcoin-core-server` runs under its
policy `bitcoin-core-selinux`, which fails twice for the store's use:

1. **Ports.** The policy lets the node bind the ports it labels
   `bitcoin_port_t` alone (8332, 8333, 8334, 18332, 18333). ZeroMQ on
   28332, regtest's 18443 and testnet4's 48332 and 48333 are denied
   (`name_bind`): the node starts but publishes nothing, or stops.
2. **Maps.** The policy lets the node read and write its files but not
   map them (no `map` for `bitcoin_var_lib_t`), and LevelDB maps its
   table files: once the block index has one, which happens on any
   network after a restart, the node no longer starts.

A port could be labelled (`semanage port`), but the map needs a rule that
only a policy module can add. So we do not ship Fedora's node nor ask
users to run it: on Fedora, a user who brings his own node uses the
project's release, which runs as any service of the system does
(`unconfined_service_t`), without that policy.

The pod packages need nothing of SELinux either. Their pods are started
by root's Podman (`conmon` as `container_runtime_t`), and the containers
run with Podman's usual label for containers (`container_t`);
`scripts/release-tests pod-package-vm fedora` finds no denial after the
install, a reboot, an upgrade and the uninstall.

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

The regtest packages are for tests and developers. The image is inside the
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

- **Starting at install follows each system.** Debian Policy 9.3.3.1
  says that a package's daemon starts by default; Fedora forbids that
  for a service that listens for other machines, so its pod is off. The
  pod's service is written by Quadlet at each daemon-reload, so
  debhelper's tools have nothing to act on (`dh_installsystemd` is left
  out). On Debian and Ubuntu the units' `[Install]` makes the pod start
  at boot and the postinst starts it once its image is in, unless
  `policy-rc.d` forbids it (an answer of 101) or the administrator took
  the pod out of the boot with a drop-in of an empty `WantedBy=`.
  Fedora's units are written with no `[Install]` (`install --units
  --no-boot`): Fedora's presets cannot enable a Quadlet service, which
  `systemctl enable` refuses. `containers/pod/setup`, run by the
  administrator, adds the `[Install]` in a drop-in of `/etc`
  (`haskoin-NETWORK.pod.d/boot.conf`) and starts the pod, unless told
  `--no-start`. The scriptlets are plain: `%post` runs the installer,
  `%preun` stops the pod and runs the uninstaller, `%postun` reloads
  systemd.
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
- **The user.** Made by the systems' own means, a `sysusers.d` file
  (read by RPM 6 on Fedora 45, and by `dh_installsysusers` on Debian and
  Ubuntu): a system user with no home and no shell, no sub-ids and no
  lingering. Its comment is the installer's, so that `uninstall` knows
  it. The purge of the last pod package removes it.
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

A package upgrade never deletes or replaces a database by itself. The rule:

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
published as `install.sh`. What a user sees of it, its options, its
questions and why it is safe to pipe into bash, is in
[installing.md](installing.md), "The script". For the maintainer:

- On a release of `packaging/targets` it adds the repository (the key is
  written in the script) and installs `haskoin-store-pod-NETWORK`; else
  it runs `nix/services` or `containers/pod/install`
  ([installing.md](installing.md), "The ways to install").
- Where nothing is installed, `--uninstall --remove-repository` removes
  the repository alone, with no source fetched. On Fedora that includes
  the key that dnf imported into rpm's keys (`rpmkeys --delete`).
- Its table of the room that the chains need is in the script; move it
  when a release finds the chains much larger.
- It is a script apart from the installer: the installer is what the
  packages' scripts run, and must never add repositories nor call a
  package manager.
- Fetched alone, outside a checkout, its direct way fetches, with git,
  the commit written in its line `release_commit`, and checks that it got
  that commit. Tags are not used: they are not signed, and a commit id
  names its content. `containers/pod/setup --stamp FILE` writes the copy
  to publish, with the commit of HEAD, from a checkout with nothing
  uncommitted.

`QuadletSpec` pipes it into bash cut at three places and checks that
nothing runs, that each way is taken on its systems (`--dry-run`, with
`HASKOIN_SETUP_OS_RELEASE` and `HASKOIN_SETUP_MACHINE`), and that its
list of releases is that of `packaging/targets`.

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
cannot rename files there, so the script and its signature go in one rsync
with `--delay-updates`: rsync writes both aside on the server and renames
them into place together, so a script and a signature of two releases
meet only between two renames. A user who checks in that instant is
refused, never misled.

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
| Debian, Ubuntu | `haskoin-store-pod-common_3.0.0~20261209.093000.fd6e6602-1_all.deb` (a pod package is built once for every suite, so it has no target's part) |
| Fedora | `haskoin-store-pod-common-3.0.0~20261209.093000.fd6e6602-1.fc45.noarch.rpm` |

A second build of one version for one target needs `--revision 2`: a
published file never changes under its name, since the server and its
clients keep `.deb` and `.rpm` files forever. (`packaging/targets` gives
each target a suffix, `~debian14`, `~ubuntu26.04`, `.fc45`, so that one
version built for two targets would have two names; the pod packages of
Debian and Ubuntu have none, being built once.)

## Building

```sh
packaging/build --pod-images DIR [--work DIR] [--release X.Y.Z] [--revision N] TARGET... | all
```

For each target, in a fresh container of its image (at most 8
processors and 8 GB, `--cpus`, `--memory`), one after another, it builds
the pod packages, from the image archives of `DIR` (`--pod-images`,
[The pod packages](#the-pod-packages)): once for all APT targets (in
`packages/pod-apt`), and for each Fedora target.

The work folder (default `~/.cache/haskoin-packages`) holds the
logs (`logs/TARGET.log`), and the packages
(`packages/TARGET`, with the reports of lintian and rpmlint in
`reports/`). A package already built is not built again without
`--force`. A release builds into a work folder of its own, which holds
its packages alone (`release.d/packages/build`). Stack is not used here: the store is not
built by these packages (the pod holds the store that Nix built).

### What lintian and rpmlint say

`lintian` and `rpmlint` run on every package, and their reports stay in
`packages/TARGET/reports/`. Read them when a build changes. They say
words of the trade that are not mistakes (mempool, bch, cli, conf, pre).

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

- **A new Fedora** (46): a line
  `fedora46 fedora docker.io/library/fedora:46 46 - .fc46` in
  `packaging/targets`, `packaging/build fedora46`; the `.repo` file
  needs no change, since it names `$releasever`.
- **A new Ubuntu**: a line for it; drop the line of a release past its
  end of life. `ubuntu.sources` names the first Ubuntu line of the
  table, the LTS.
- **A new Debian stable**: the code names move, the indexes under
  `stable`, `testing` follow the table's `Suite` column: change the
  column, add the new testing.

## What is tested

The tests of the packages, the repositories and the script are listed in
[testing.md](testing.md) (`repo-sign`, `pod-package-vm`, `QuadletSpec`).
At a release, the hooks build the packages first, then run them on those
very files (`scripts/release-tests --release X.Y.Z WORK`): the packages
installed by the tests are the ones published, built once.
