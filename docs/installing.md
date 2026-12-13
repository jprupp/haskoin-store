# Installing Haskoin Store

How to install, upgrade and remove Haskoin Store on a Linux machine. A
store needs three programs on one machine: a full node, Valkey (or Redis)
and the store. One command installs all three for Bitcoin, the best way
that your Linux allows:

```sh
curl -fsSL https://packages.haskoin.com/install.sh | bash
```

It asks a few questions, each with an answer ready for Enter (the way,
which networks, whether to start the services), says what it will do and
how much disk the chain needs, and asks before it changes anything. Run
again, it finds what it installed and offers to upgrade or remove it. The
rest of this page says how the script works, then gives each way to install
by hand.

## Words used here

Shared words are in [README.md](README.md#words-used-on-every-page).

| Word | What it means here |
| --- | --- |
| **the script** | `install.sh`, at `https://packages.haskoin.com/install.sh`; in the repository, `containers/pod/setup`. |
| **the pod** | The node, Valkey and the store of one network, each in a container, run together by Podman and started by systemd. One pod a network: `haskoin-btc` for Bitcoin. |
| **the pod package** | The pod as a Debian, Ubuntu or Fedora package, one a network (`haskoin-store-pod-btc`). It holds the pod's image. |
| **the pod built here** | The pod installed from the release's source by `containers/pod/install`. On x86-64 it pulls the release's images from ghcr.io; on other processors, or with `--build`, it builds them with Nix in a container. |
| **Nix's services** | The three programs as services of the machine, without containers, built by Nix from the repository's flake: on NixOS by its module, elsewhere by `nix/services`. |
| **a network** | `btc`, `bch`, `btctest4`, `bchtest4`, and the regtest chains `btcreg` and `bchreg` (a chain of your machine alone, for tests). |
| **for the whole machine** | Pods of root's Podman, run by the machine's systemd. A pod package is always this. |
| **for yourself** | Pods of your rootless Podman, run by your systemd. Only the pod built here can be this. |
| **the layout** | Which of the three programs a pod runs ([The three layouts of a pod](#the-three-layouts-of-a-pod)). |

## The ways to install

1. **[The pod package](#the-pod-package-debian-ubuntu-fedora).** Debian,
   Ubuntu and Fedora releases that `packaging/targets` lists, x86-64 only.
   One signed package a network; the package manager upgrades it.
2. **[The NixOS module](#on-nixos).** Nix's services, in the system's
   configuration (the script prints the lines).
3. **[`nix/services`](#with-nix).** Nix's services on another Linux with
   Nix and systemd.
4. **[The pod from a checkout](#the-pod-from-a-checkout).** Any Linux with
   Podman 5.4 or later.
5. **[On the host, by hand](#on-the-host-ubuntu-2604-or-fedora-45).**
   Ubuntu 26.04 or Fedora 45: the store built with Stack and run by
   systemd beside a node and Valkey that you install. You upgrade it by
   building again. The script never takes this way; the public servers of
   haskoin.com run so, with no containers and no Nix.

The script takes 1, then 2 or 3, then 4: the first that the machine allows.
`--nix` and `--pod` force 3 and 4. Ways 1 to 4 offer all three layouts.

The pod (1 and 4) suits almost everyone. It needs only Podman, and its
image holds the node that the release pins and the store built from that
release, so what runs is what the release was tested with. Each network is
a pod of its own, with its own ports and data, so Bitcoin and Bitcoin Cash
run side by side without the care of [Two nodes on one
host](#two-nodes-on-one-host). Nix's services (2, 3) suit a fleet, or a
node and a layout of your own, without containers.

## The one command

`curl` downloads the script and `bash` runs it as it arrives. It:

1. Looks at the machine (the system, from `/etc/os-release`, and the
   processor) and for haskoin-store already there ([An installation
   already there](#an-installation-already-there)).
2. Asks its questions ([Choosing on the terminal](#choosing-on-the-terminal));
   Enter takes the answer in brackets: the pod of Bitcoin, started now and
   at every boot.
3. Chooses the way. On NixOS it installs nothing and prints the lines of the
   configuration that install the services ([On NixOS](#on-nixos)).
4. Says what it will do and the room that the chain needs on the disk
   against the room there is ([Room on the disk](#room-on-the-disk)), then
   asks `Go on? [Y/n]`.
5. Installs, starts the node, Valkey and the store, and has them start at
   every boot.
6. Prints the address of the store's `/health`. The node then downloads the
   chain (hours or days), and the store builds its database from the node's
   files ([bootstrap.md](bootstrap.md)). Until then `/health` answers 503
   and says what the store is doing.

Commands that need root run through `sudo`; as root, the script runs them
itself. Options go after `bash -s --` (`-s` makes bash read the script from
the pipe; what follows `--` goes to the script):

```sh
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- bch
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- --yes
```

The first offers Bitcoin Cash as the answer to "Which networks?". The
second asks nothing and installs the pod of Bitcoin.

## The script

### Its options

```text
install.sh [OPTION...] [NETWORK...] [-- INSTALL-OPTION...]
install.sh [OPTION...] LAYOUT-OPTION... NETWORK [-- INSTALL-OPTION...]
install.sh --upgrade [-- INSTALL-OPTION...]
install.sh --uninstall [--data] [--remove-repository] [NETWORK...]
```

With no network it installs `btc`; with several, a pod for each.
`install.sh --help` prints this table.

| Option | What it does |
| --- | --- |
| `--yes`, `-y` | Asks nothing: takes the command line, and the defaults for the rest. |
| `--interactive`, `-i` | Asks, as it does anyway on a terminal; refuses to run without one. |
| `--start`, `--no-start` | Starts the services now and at every boot (the default), or starts nothing. |
| `--nix` | Way 3, even where a package exists. Needs Nix. |
| `--pod`, `--direct` | Way 4, even where a package or Nix exists. |
| `--system` | With the pod built here, run as an ordinary user: the pods of the whole machine, through `sudo`. As root, the pods are always the machine's. |
| `--repository URL` | The repositories at `URL`, with the key of `URL/keys/haskoin-store.asc`, in place of `packages.haskoin.com` and the key in the script (a test, or a mirror). |
| `--ignore-disk-space` | Installs although the disk is short ([Room on the disk](#room-on-the-disk)). |
| `--dry-run` | Says what it would do, and the room on the disk. Changes nothing, runs no `sudo`. |
| `--upgrade` | Upgrades every installation found, without asking ([Upgrading](#upgrading)). |
| `--uninstall` | Removes the installations of the networks named, or of every network found; keeps the data unless `--data`. |
| `--data` | With `--uninstall`, deletes the chain and the database too. |
| `--remove-repository` | With `--uninstall`, removes the repository and its key too. |
| `-- INSTALL-OPTION...` | Options of `containers/pod/install` for the pod built here, such as `--nix-option max-jobs 1` ([Installing it](#installing-it)). |
| `--full` | The layout of one network with all three programs. A new install has it; this brings back one of another layout. |
| `--redis URL`, `--redis-auth FILE` | The layout of the node and the store, with your Valkey or Redis at `URL` (`redis://HOST:PORT`, no password in it) and its password, the one line of `FILE` (`USER:PASSWORD` for a user of Redis's ACL). |
| `--node-rpc URL`, `--node-rpc-auth FILE`, `--node-blocks DIR` | With `--redis`, the store alone: it follows the node whose JSON-RPC is at `URL` (no user in it; `USER:PASSWORD` is the one line of the file) and reads the node's `blocks` folder, mounted here, in place. All three are needed. |
| `--stamp FILE` | For a maintainer ([packaging.md](packaging.md#publishing-the-script)). |

The pod's installers (the script, `containers/pod/install`, the pod
package's installer) name a layout, so their option is `--redis`;
`nix/services` passes the store's own option, `--redis-url`. Both take the
same URL.

Four variables are for tests: `HASKOIN_SETUP_OS_RELEASE` (a file read in
place of `/etc/os-release`), `HASKOIN_SETUP_MACHINE` (a processor, in place
of `uname -m`), `HASKOIN_SETUP_NIX` (the program `nix`; `none`: no Nix) and
`HASKOIN_SETUP_UNITS` (a folder in place of `/etc/systemd/system`). With
`--dry-run` they show what the script would do on another system.

### Choosing on the terminal

On a terminal the script asks, in order: what to do with an installation
already there; the way, if the machine allows two; whose pod, for the pod
built here run as an ordinary user (yours, or the machine's through
`sudo`); which networks (numbers, such as `1 2`); the layout of a single
network (for the last two it asks the addresses, and the passwords without
showing them, which it keeps in files that only you can read, removed when
it ends); and whether to start the services. The command line sets the
answers in brackets: `bash -s -- --nix bch` offers Nix's services and
Bitcoin Cash.

The questions are read from `/dev/tty`, not the standard input, which is
the script itself when piped. With no terminal (a CI job) or with `--yes`,
the script asks nothing: it takes the command line and the defaults.
`--interactive` then refuses to run.

### Room on the disk

A node keeps the whole chain, and the store builds its database beside it.
Before it installs, the script adds up what the networks need and compares
it with the free space of the file system where the data goes:

| Way | Where the data goes |
| --- | --- |
| Pod package; pod built here for the machine | root's Podman: `/var/lib/containers/storage`, or the `graphroot` of `/etc/containers/storage.conf` |
| Your own pod built here | your Podman's storage, as `podman info` names it |
| A pod built here, not pulled | also Nix's store, the volume `haskoin-nix`, of the person who builds: 12 GB |

The room that it asks for, in GB (10^9 bytes), with a third more than the
chain needs, for its growth (the table is in `containers/pod/setup`). The
store's figure is its peak, during its first build:

| Network | The node | The store | Total |
| --- | --- | --- | --- |
| `btc` | 1,216 | 759 | 1,975 |
| `bch` | 339 | 208 | 547 |
| `btctest4` | 20 | 10 | 30 |
| `bchtest4` | 2 | 1 | 3 |
| `btcreg`, `bchreg` | 1 | 1 | 2 |

Regtest needs as much as you mine. A network already installed is left out
of the count. When there is not room, the script says by how much and asks
whether to go on (no by default); without a terminal, or with `--yes`, it
refuses and exits with 1, unless you give `--ignore-disk-space`. The
[bootstrap](bootstrap.md#what-it-needs) needs memory too.

### An installation already there

The script looks for haskoin-store before it installs:

| What it finds | How it knows |
| --- | --- |
| A pod package | the package `haskoin-store-pod-NETWORK`, by `dpkg-query` or `rpm` |
| A pod of the machine built here | its unit `/etc/containers/systemd/haskoin-NETWORK.pod` |
| Your own pod built here | its unit `~/.config/containers/systemd/haskoin-NETWORK.pod` |
| Nix's services | their target `/etc/systemd/system/haskoin-NETWORK.target` |
| A store installed by hand | `/usr/local/bin/haskoin-store` ([On the host](#on-the-host-ubuntu-2604-or-fedora-45)) |

On a terminal it lists them and offers to **upgrade** them to this release
([Upgrading](#upgrading)), **remove** them ([Uninstalling](#uninstalling)),
**go on** (for a network already installed, the install is its upgrade) or
**quit**. A store installed by hand is listed and left alone. A network runs
one way: the script refuses to install it as a pod while it is installed as
Nix's services, or the other way round; uninstall it first, which keeps its
data. Without a terminal, or with `--yes`, it does not ask: it installs
what the command line says.

### Piped into bash: why it is safe

A piped script is read as it arrives. This one cannot run half a download:
every command is inside one function, `main`, and the last line calls it.
It cannot eat its own input either: the script is the standard input, so
its commands get the terminal as input, or nothing, and its questions use
`/dev/tty`. It never takes the folder that you stand in for its own: run
from a file of a checkout, the pod built here comes from that checkout;
piped, the script fetches the source of its release.

### Reading and checking it first

The download is over HTTPS, but nothing checks the script itself; every
later step is checked: APT and DNF against the key written in the script,
and the pod built here against the commit written in it. To read the script
before it runs, download it first:

```sh
curl -fsSLO https://packages.haskoin.com/install.sh
less install.sh                                  # it runs commands as root
bash install.sh
```

To check its signature too (it is signed with the key of the repositories;
`install.sh.asc` is beside it):

```sh
curl -fsSLO https://packages.haskoin.com/install.sh
curl -fsSLO https://packages.haskoin.com/install.sh.asc
curl -fsSLO https://packages.haskoin.com/keys/haskoin-store.asc
gpg --show-keys haskoin-store.asc            # check the fingerprint: see below
gpg --import haskoin-store.asc
gpg --verify install.sh.asc install.sh       # "Good signature from Haskoin Packages"
bash install.sh
```

The fingerprint that `gpg --show-keys` prints must be
`41C5 E633 E172 F5F2 BB14  0A42 1220 3B59 9D72 65D7` (gpg may print it
without the spaces). The check rests on that comparison: the key comes from
the same server as the script, and whoever could change the script there
could change the key too, so compare against this page on GitHub. If the
signature is not good, do not run the script.

## The pod package: Debian, Ubuntu, Fedora

Way 1. The package holds the pod's image, so the install builds nothing and
downloads nothing else, and the repository's signature covers every byte
that runs. The packages are `haskoin-store-pod-btc`, `-bch`, `-btctest4`,
`-bchtest4` (and `-btcreg`, `-bchreg` for tests). The releases are the
lines of `packaging/targets`: Debian 13 `trixie`, testing `forky`, unstable
`sid`; Ubuntu 26.04 `resolute`, 26.10 `stonking`; Fedora 45; x86-64 only.
The script takes this way on these systems. By hand, for Bitcoin:

**1. The repository and its key.** The key that signs the repositories
has the fingerprint `41C5 E633 E172 F5F2 BB14  0A42 1220 3B59 9D72 65D7`
(`gpg --show-keys` on the downloaded file prints it).

On Debian (the file names `trixie`; on testing or unstable, add `sudo sed
-i 's/^Suites: .*/Suites: forky/' /etc/apt/sources.list.d/haskoin-store.sources`,
or `sid`):

```sh
sudo curl -fsSL -o /etc/apt/keyrings/haskoin-store.asc https://packages.haskoin.com/keys/haskoin-store.asc
sudo curl -fsSL -o /etc/apt/sources.list.d/haskoin-store.sources https://packages.haskoin.com/keys/debian.sources
sudo apt-get update
```

On Ubuntu (the file names `resolute`; on 26.10, add `sudo sed -i
's/^Suites: .*/Suites: stonking/' /etc/apt/sources.list.d/haskoin-store.sources`):

```sh
sudo curl -fsSL -o /etc/apt/keyrings/haskoin-store.asc https://packages.haskoin.com/keys/haskoin-store.asc
sudo curl -fsSL -o /etc/apt/sources.list.d/haskoin-store.sources https://packages.haskoin.com/keys/ubuntu.sources
sudo apt-get update
```

On Fedora (dnf asks once to trust the key, and checks every package and the
repository's metadata with it):

```sh
sudo curl -fsSL -o /etc/yum.repos.d/haskoin-store.repo https://packages.haskoin.com/keys/haskoin-store.repo
```

**2. The package:**

```sh
sudo apt-get install -y haskoin-store-pod-btc        # Debian, Ubuntu
sudo dnf install -y haskoin-store-pod-btc            # Fedora
```

On Debian and Ubuntu the pod starts at the install and at every boot; a
drop-in `boot.conf` with an empty `WantedBy=`, written before the install,
keeps it off (the script's `--no-start` does that;
[packaging.md](packaging.md), "What the package's scripts do", says why).
On Fedora the pod is installed off; to start it now and at every boot (what
the script does, unless told `--no-start`):

```sh
sudo mkdir -p /etc/containers/systemd/haskoin-btc.pod.d
printf '[Install]\nWantedBy=multi-user.target\n' | sudo tee /etc/containers/systemd/haskoin-btc.pod.d/boot.conf
sudo systemctl daemon-reload
sudo systemctl start haskoin-btc
```

**3. The store's health**, once the pod has started:

```sh
curl -s 'http://localhost:3000/health' | jq
```

This is the pod of [pod.md](pod.md), installed for the whole machine: the
service `haskoin-btc.service` (`sudo systemctl status|stop|start|restart
haskoin-btc`), its programs running as the system user `haskoin-store`.
Settings are drop-ins of its units in `/etc/containers/systemd/`, which no
upgrade touches ([For the whole
machine](pod.md#for-the-whole-machine-what-differs)).

**Upgrading** is the system's own: `sudo apt-get upgrade` or `sudo dnf
upgrade`. The package's script loads the new image while the pod runs, then
restarts a running pod on it. A stopped pod stays stopped on Fedora; on
Debian and Ubuntu it is started, unless you took it out of the boot
([Logs](monitoring.md#logs)). If the image cannot be loaded, or its store
cannot open the pod's database, the script stops before it touches the pod:
the old pod runs on, and the package manager reports the failure. A package
upgrade never deletes a database ([packaging.md](packaging.md), "The
database at an upgrade").

**Removing** the package stops the pod and removes it, its units and its
image, and keeps its data. To delete the data too:

```sh
sudo apt-get purge haskoin-store-pod-btc                                    # Debian, Ubuntu
sudo /usr/lib/haskoin-store-pod/uninstall --system --data btc               # Fedora, first,
sudo dnf remove haskoin-store-pod-btc                                       # then
```

Fedora has no purge, and `dnf remove` takes the uninstaller away with
`haskoin-store-pod-common`; `sudo dnf install haskoin-store-pod-common`
brings it back for that command. With the last pod package purged (or its
data deleted on Fedora), nothing of the pods is left, not the user
`haskoin-store`.

A pod of a checkout and a pod package of the same network do not install
together: each refuses the other's, and says to uninstall it first, which
keeps the data.

## On NixOS

Way 2. On NixOS the store, its node and Valkey are services of the machine,
from a module of the flake that the system's configuration imports. Two
lines give the network `btc`: the units `haskoin-btc-node`,
`haskoin-btc-valkey` and `haskoin-btc-store`, grouped by
`haskoin-btc.target`, run as the user `haskoin-store`, with their data in
`/var/lib/haskoin-store/btc`. The module, its options, a configuration
without flakes and the pod as an option are in [nixos.md](nixos.md).
`sudo nixos-rebuild switch` builds and starts the services; an upgrade is
`nix flake update haskoin-store` and a rebuild; removing the lines and
rebuilding stops the services and keeps the data. The installer refuses
`--system` on NixOS. ARM (`aarch64-linux`) is allowed and untested
([nix.md](nix.md), "Processors").

## With Nix

Way 3. On a Linux that is not NixOS but has Nix (with its daemon) and
systemd, `nix/services` in a checkout of the release installs the same
services as the NixOS module, without a pod. The script runs it where there
is no pod package, or with `--nix`; its `--upgrade` and `--uninstall` run it
too. If the machine has no Nix:

```sh
sh <(curl --proto '=https' --tlsv1.2 -L https://nixos.org/nix/install) --daemon   # Ubuntu
sudo dnf install nix nix-daemon && sudo systemd-tmpfiles --create \
  && sudo systemctl enable --now nix-daemon                                       # Fedora
```

The installer of nixos.org refuses a Fedora with SELinux enforcing, its
default; Fedora's own packages work with it, and `systemd-tmpfiles
--create` makes the daemon's folders now rather than at the next boot. Then
the services:

```sh
git clone --branch v3.0.0 https://github.com/jprupp/haskoin-store && cd haskoin-store
sudo nix/services install btc                    # the node, Valkey and the store
sudo nix/services install --redis-url redis://10.0.0.5:6379 --redis-auth redis.pw bch   # your Valkey or Redis
sudo nix/services install --redis-url redis://10.0.0.5:6379 --node-rpc http://10.0.0.2:48332/ \
  --node-rpc-auth rpc.pw --node-blocks /mnt/node/blocks btctest4                       # the store alone
sudo nix/services install --full bch             # back to all three
sudo nix/services upgrade --flake github:jprupp/haskoin-store/v3.0.1
sudo nix/services uninstall btc                  # --data deletes its data, even later
```

The passwords come from files: `redis.pw` holds the password (or
`USER:PASSWORD`), `rpc.pw` holds `USER:PASSWORD` of the node's RPC. Run
again without a layout option, it keeps a network's layout.

It builds the store, the nodes and Valkey from the flake into the Nix
profile `/nix/var/nix/profiles/haskoin-store`, downloading them from the
project's binary cache, and writes the units, the user `haskoin-store` and
its folders. The URLs, which may hold passwords, go into
`/etc/haskoin-store/NETWORK/store.env`, readable by root alone. An upgrade
sets the profile to the new release and restarts the services; the old
release stays for a rollback. [nixos.md](nixos.md), "Other Linux with Nix",
says more. The pod built here stays available on such a machine
([With the machine's Nix](#with-the-machines-nix)); take one or the other
for a network.

## The pod from a checkout

Way 4. The installer of the repository pulls or builds the images and
installs the store, its node and Valkey in a Podman pod, which systemd
starts at boot. The script does this where no package is built, and with
`--direct` anywhere; its options after `--` go to this installer. The pod
itself (containers, ports, logs, data) is in [pod.md](pod.md).

### What you need

- **[Podman](https://podman.io/) 5.4 or later**, with systemd and cgroups
  version 2 (`podman info --format '{{.Host.CgroupsVersion}}'` says `v2`),
  and pasta, the network of rootless Podman (the package `passt`), which the
  build uses even for the whole machine. Ubuntu 26.04, Debian 13 and Fedora
  45 have one. No Nix, no compiler, no node.
- **Room** for the build and the chain ([Room on the disk](#room-on-the-disk)).
  A build without the binary cache (`--no-cache`) compiles the store, its
  libraries and the node on your machine, which needs time and several GB
  of memory.
- **For yourself, and to build a pod for the whole machine** (the image is
  built in the rootless Podman of the person who runs `sudo`, then loaded
  into root's; for the whole machine only the sub-ids):
  - **Subordinate user ids** for the users inside a container: `/etc/subuid`
    and `/etc/subgid` each need a line for you
    (`grep "^$USER:" /etc/subuid /etc/subgid`). Without one, an
    administrator adds them (`sudo usermod --add-subuids 100000-165535
    --add-subgids 100000-165535 alice`, then `podman system migrate`).
  - **Lingering**, so that the pods start at boot without anyone logging
    in: `loginctl enable-linger` (Fedora refuses that in a session over
    ssh; `sudo loginctl enable-linger "$USER"` works).

### Installing it

For Bitcoin, for yourself, or for the whole machine:

```sh
git clone https://github.com/jprupp/haskoin-store.git
cd haskoin-store
containers/pod/install btc
sudo containers/pod/install --system btc
```

Name several networks to install several pods at once
(`containers/pod/install btc bch`). `containers/pod/install --help` lists
the options. The installer:

1. With `--system`, makes the system user `haskoin-store` (no login, no
   home), as whom the containers' programs run.
2. On x86-64, pulls each network's image from ghcr.io by the digest in the
   table `containers/pod/images`, when the table is of this release and, in
   a git checkout, nothing else has changed since its commit: no Nix, no
   build. Otherwise (other processors, `--build`, `--no-cache`,
   `--host-nix`, `--nix-option`) it builds each image with Nix in a
   container of the official Nix image, whose store is the Podman volume
   `haskoin-nix` ([containers.md](containers.md#pulled-not-built) has the
   details). With `--system`, the build runs in your rootless Podman and the
   images are loaded into root's. If a build fails, the installer stops and
   changes nothing.
3. Writes the units into the folder that [pod.md](pod.md#what-the-pod-holds)
   gives, and reloads systemd. With `--system`, it also writes the drop-in
   that gives the containers the ids of `haskoin-store`.
4. Starts each pod, and restarts a running pod whose image or units changed.

The node then downloads the chain; the store waits for it, builds its
database (the [bootstrap](bootstrap.md)), then follows the node. Until then
`/health` answers 503 and says what the store is doing.

The installer takes along the pods of the same mode that are already
installed, so that all of them run the same release. It refuses to install
a release older than the one installed: an older store may not read the
newer one's database.

**On a small machine,** let Nix build less at once: `--nix-option max-jobs 1`
builds one package at a time (two by default), `--nix-option cores 4` gives
a build four processors. Any setting of Nix's `nix.conf` can be given so.

#### The binary cache

The installer takes the compiled programs from the project's binary cache,
`https://packages.haskoin.com/nix`, whose address and public key are pinned
in [containers/pod/nix-cache](../containers/pod/nix-cache). Nix checks every
file against that key; if the cache does not answer or lacks the release,
Nix compiles what is missing. `--no-cache` compiles everything yourself.
How the cache is made, and a cache of your own, are in
[containers.md](containers.md#the-binary-cache).

#### With the machine's Nix

`--host-nix` builds the images with the machine's own Nix, in its own store:
no volume `haskoin-nix`, and what the store holds is not built again. The
binary cache works only if your Nix trusts you (root, or `trusted-users`) or
an administrator added the cache to `/etc/nix/nix.conf`; otherwise the
installer says so ([nixos.md](nixos.md#the-installer-with-the-machines-nix)).

```sh
containers/pod/install --host-nix btc
```

## The three layouts of a pod

A pod runs three programs. You choose which it runs; the others are yours,
elsewhere:

```text
 full (the default)        redis                     store
+----------------------+  +----------------------+  +----------------------+
| node  Valkey  store  |  | node          store  |  |               store  |
+----------------------+  +----------------|-----+  +-----|----------|-----+
                                           v              v          v
                               your Valkey or Redis    your node   your Valkey
                                                       (RPC, ZeroMQ,  or Redis
                                                        blocks over NFS)
```

- **full:** the node, Valkey and the store. Nothing to give.
- **redis:** the node and the store, with a Valkey or Redis that you run,
  shared by a fleet perhaps ([fleet.md](fleet.md)).
- **store:** the store alone. It follows a node that runs elsewhere: it
  calls the node's JSON-RPC, listens to its ZeroMQ (the store asks the node
  where) and reads the node's `blocks` folder in place, mounted read only
  over NFS ([fleet.md](fleet.md), "2. Several stores sharing one node",
  sets up the node and the mount). It needs a Valkey or Redis of yours too.

The options are the same for `install.sh`, `containers/pod/install` and the
installer of a pod package, for one network at a time:

```sh
# the node and the store; the password in a file, never on the command line
printf '%s\n' 'the password' > ~/redis.pw; chmod 600 ~/redis.pw
containers/pod/install --redis redis://redis.lan:6379 --redis-auth ~/redis.pw btc

# the store alone: the node's RPC user and password, USER:PASSWORD, in a file too
containers/pod/install --redis redis://redis.lan:6379 --redis-auth ~/redis.pw \
  --node-rpc http://node.lan:8332/ --node-rpc-auth ~/node-rpc.pw --node-blocks /mnt/node-blocks btc

# a pod package: its installer, as root, with the package's image
sudo /usr/lib/haskoin-store-pod/install --system --packaged \
  --image /usr/lib/haskoin-store-pod/images/haskoin-pod-btc.tar.xz --redis redis://redis.lan:6379 btc
```

The addresses are as the pod reaches them. A program on this machine that
listens on its loopback alone is out of reach of a pod of your own until a
drop-in forwards its port ([Your own Valkey or
Redis](pod.md#your-own-valkey-or-redis)); a pod of the machine reaches the
machine at `10.89.88.1`. The node must let the store's RPC user call the
methods of [the README's whitelist](../README.md#the-node) and publish
ZeroMQ on an address that the pod reaches. The user that reads the blocks
folder is `haskoin-store` for the machine's pods, you for yours.

The installer writes the layout as drop-ins named `layout.conf` beside the
pod's units (`/etc/containers/systemd/` for the machine's pods and the
packages', `~/.config/containers/systemd/` for yours), and the addresses
with their passwords to `haskoin-NETWORK-store.container.d/secrets.env`,
readable by root (or you) alone. A part left out keeps its unit but never
starts. Every install and upgrade keeps the layout that it finds; a layout
option changes it and restarts the pod; `--full` takes the drop-ins away;
the uninstaller removes them ([containers.md](containers.md#the-layouts)).

The store's `/health` is on its usual port in every layout, and checks the
node and the Redis wherever they are. The store alone publishes the store's
port and nothing else: no peers' port, no RPC, and on a machine with ufw
the installer adds no rule for the peers.

## On the host: Ubuntu 26.04 or Fedora 45

Without containers, the store runs as a program of the machine beside a
node and Valkey. You build the store, install the node and Valkey, and write
their configuration and systemd units. The steps below do it for Bitcoin
(`btc`); [Two nodes on one host](#two-nodes-on-one-host) adds Bitcoin Cash
(`bch`). Type them in order, as an ordinary user with sudo; where a step
differs, it has a block for each system. `scripts/release-tests host-vm
ubuntu` and `host-vm fedora` run them as written
([testing.md](testing.md#host-vm-the-installation-on-the-host)).

What goes where:

| What | Where |
| --- | --- |
| The store | `/usr/local/bin/haskoin-store` |
| The nodes, each in a folder of its own, on no `PATH` | `/opt/bitcoin-core`, `/opt/bitcoin-cash-node` |
| Valkey | the distribution's package and service |
| The user that runs the node and the store | `haskoin`, a system user with no login |
| The data of a network: the node's in `.bitcoin`, the store's in `.haskoin-store` | `/var/lib/haskoin/btc/` |
| The units | `/etc/systemd/system/` |

**1. The tools of the build, and the source.** Install git, get the source,
and install the build's libraries (RocksDB, libsecp256k1, zlib and what the
compiler needs) with the repository's script:

<!-- host-vm: ubuntu -->
```sh
sudo apt-get update
sudo apt-get install -y git
```

<!-- host-vm: fedora -->
```sh
sudo dnf install -y git
```

<!-- host-vm: both -->
```sh
git clone https://github.com/jprupp/haskoin-store.git
cd haskoin-store
scripts/install-system-libraries.sh
```

**2. Stack**, the build tool of Haskell programs
([Install Stack](https://docs.haskellstack.org/en/stable/install_and_upgrade/)):

<!-- host-vm: both -->
```sh
curl -sSL https://get.haskellstack.org/ | sh
```

**3. The store.** Stack downloads the compiler that `stack.yaml` names and
every Haskell library, builds them, then the store. The first build needs
several GB of memory. (A static store, one file that runs on any Linux, is
built with Nix: [nix.md](nix.md#the-static-build).)

<!-- host-vm: both -->
```sh
stack build --copy-bins
sudo install -m 755 ~/.local/bin/haskoin-store /usr/local/bin/
```

**4. Valkey**, the store's Redis, from the distribution, with nothing kept
on disk ([Where the data is](pod.md#where-the-data-is) says why).

<!-- host-vm: ubuntu -->
```sh
sudo apt-get install -y valkey-server
printf 'save ""\nappendonly no\n' | sudo tee -a /etc/valkey/valkey.conf
sudo systemctl restart valkey-server
```

<!-- host-vm: fedora -->
```sh
sudo dnf install -y valkey
printf 'save ""\nappendonly no\n' | sudo tee -a /etc/valkey/valkey.conf
sudo systemctl enable --now valkey
```

It listens on port 6379 of `127.0.0.1`, where the store looks for it.

**5. The node.** Neither distribution packages Bitcoin Cash Node, Ubuntu does
not package Bitcoin Core, and Fedora's `bitcoin-core-server` runs under an
SELinux policy that confines it to Fedora's own folders
([packaging.md](packaging.md#selinux-on-fedora)). So on both systems each
node is the project's official release, at the version that the store's
release pins, checked against the SHA-256 below (the project's signed
lists have the same hashes). To check the signatures too, follow the
projects' instructions: [Bitcoin Core](https://bitcoincore.org/en/download/),
"Verify your download"; [Bitcoin Cash
Node](https://gitlab.com/bitcoin-cash-node/announcements). On ARM, the
archives are named `aarch64` in place of `x86_64`.

Bitcoin Core, for Bitcoin:

<!-- host-vm: both -->
```sh
cd ~
f=bitcoin-32.1-x86_64-linux-gnu.tar.gz
curl -fLO "https://bitcoincore.org/bin/bitcoin-core-32.1/$f"
echo "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963  $f" | sha256sum -c
sudo mkdir /opt/bitcoin-core
sudo tar -xzf "$f" -C /opt/bitcoin-core --strip-components=1
```

**6. The user and the configuration.** One system user runs the node and the
store, so that the store can read the node's files, which Bitcoin Core makes
readable by its own user alone ([the README](../README.md#the-node)). Each
network has a folder, which is the store's home: the store finds its node
where `bitcoin-cli` would, in `~/.bitcoin`, with its `bitcoin.conf` and
cookie, so it needs no password and no option
([Running](../README.md#running)).

<!-- host-vm: both -->
```sh
sudo useradd --system --create-home --home-dir /var/lib/haskoin --shell /usr/sbin/nologin haskoin
sudo -u haskoin mkdir -p /var/lib/haskoin/btc/.bitcoin
sudo -u haskoin tee /var/lib/haskoin/btc/.bitcoin/bitcoin.conf > /dev/null <<'EOF'
coinstatsindex=1
disablewallet=1
[main]
zmqpubhashblock=tcp://127.0.0.1:28332
zmqpubsequence=tcp://127.0.0.1:28332
EOF
sudo -u haskoin tee /var/lib/haskoin/btc/store.env > /dev/null <<'EOF'
NET=btc
PORT=3000
EOF
```

The node's options are those that the store needs ([The
node](../README.md#the-node)): its ZeroMQ messages, and the index of coin
statistics, which the first build of the store's database checks its coins
with. The RPC is on by default, on `127.0.0.1`, behind the cookie. The
store's settings are environment variables ([Configuration](configuration.md)).
On a test network, put the network's option first (`testnet4=1`,
`regtest=1`) and its section in place of `[main]`: `[testnet4]` for Bitcoin
Core, `[test4]` for Bitcoin Cash Node, `[regtest]`.

**7. The units.** A template for each node and one for the store, whose
instance is the network (`haskoin-store@btc`):

<!-- host-vm: both -->
```sh
sudo tee /etc/systemd/system/bitcoin-core@.service > /dev/null <<'EOF'
[Unit]
Description=Bitcoin Core, network %i, for haskoin-store
Wants=network-online.target
After=network-online.target

[Service]
User=haskoin
ExecStart=/opt/bitcoin-core/bin/bitcoind -datadir=/var/lib/haskoin/%i/.bitcoin
TimeoutStopSec=600
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
sudo tee /etc/systemd/system/haskoin-store@.service > /dev/null <<'EOF'
[Unit]
Description=haskoin-store, network %i
Wants=network-online.target
After=network-online.target valkey.service valkey-server.service
After=bitcoin-core@%i.service bitcoin-cash-node@%i.service

[Service]
User=haskoin
Environment=HOME=/var/lib/haskoin/%i
EnvironmentFile=/var/lib/haskoin/%i/store.env
ExecStart=/usr/local/bin/haskoin-store
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
```

The store starts no node and no Redis: when either is missing it stops, and
systemd starts it again five seconds later. The node is given ten minutes
to write its data when it stops.

**8. Start them, and check.**

<!-- host-vm: both -->
```sh
sudo systemctl daemon-reload
sudo systemctl enable --now bitcoin-core@btc haskoin-store@btc
```

A few seconds after the start, the store answers:

```sh
curl -s http://localhost:3000/health
```

The node then downloads the chain, and the store builds its database from
the node's files ([bootstrap.md](bootstrap.md#what-it-needs)). Until then
`/health` answers 503 and says what the store is doing; then 200, with
`"ok":true`. To follow them:

```sh
journalctl -f -u haskoin-store@btc                 # the store; -u bitcoin-core@btc for the node
sudo -u haskoin /opt/bitcoin-core/bin/bitcoin-cli -datadir=/var/lib/haskoin/btc/.bitcoin getblockchaininfo
```

**Upgrading.** Read the release's notes in [CHANGELOG.md](../CHANGELOG.md).
In the checkout, `git fetch --tags` and `git checkout` the release's tag,
then step 3, and `sudo systemctl restart haskoin-store@btc`. If the release
pins a new node, do step 5 again after `sudo rm -r /opt/bitcoin-core`, and
restart the node's unit. If the notes say that the store's database must be
built again, add `REPLACE_OLD_DATABASE=true` to `store.env` for that start
([A database of another
version](block-files.md#a-database-of-another-version)).

### A fleet

Several stores of one network given the same Redis or Valkey (`--redis-url`,
`REDIS_URL` in `store.env`) work as one **fleet**: they agree there on the
block that they answer from and on the mempool, so a load balancer may send
any request to any of them. A store alone is a fleet of one.
[fleet.md](fleet.md) installs a fleet on Ubuntu 26.04 with nginx in front;
[one-fleet.md](one-fleet.md) has the design.

### Sharing one node

The stores of a fleet may follow one node, so that the chain is downloaded
and checked once. On one machine they find the node by themselves. A store
of another machine is given the node's RPC (`--node-rpc`) and its `blocks`
folder mounted read only over NFS (`--node-blocks`): [fleet.md](fleet.md),
"2. Several stores sharing one node", sets it up.

### Two nodes on one host

Bitcoin Core and Bitcoin Cash Node both ship programs named `bitcoind` and
`bitcoin-cli`, both keep their data in `~/.bitcoin` by default, and on the
main networks both take the same ports: 8333 for peers and 8332 for the RPC
(18444 and 18443 on regtest). To run both on one machine:

- **Install each in a folder of its own**, `/opt/bitcoin-core` and
  `/opt/bitcoin-cash-node`, and put neither folder on the `PATH`: name
  each program by its full path, in the units and on the command line.
  Each `bitcoin-cli` reads `bitcoin.conf` by the rules of its own node:
  use the one of the node, with the node's `-datadir`.
- **Give each node its own data folder** (`-datadir`, in its unit), and
  Bitcoin Cash Node its own ports for peers, RPC and ZeroMQ, in the
  section of its network: Bitcoin Core keeps the defaults. Give Bitcoin
  Cash Node its own port for Tor too, a `bind` ending in `=onion`: by
  default both nodes listen on 127.0.0.1:8334 for Tor (18445 on regtest),
  whatever their `port`, and Bitcoin Core refuses to start when Bitcoin
  Cash Node took it first, as can happen at boot.
- **Tell each store which node is its own.** Above, each store's home is
  the folder of its network, whose `.bitcoin` is its node's data folder:
  the store reads that node's `bitcoin.conf`, so its port, and its
  cookie. Its `NET` is checked against what the node says it is: a
  store of `bch` that reaches a Bitcoin Core stops, saying so. A store
  given `--node-rpc` (and `--node-blocks`) follows that node instead.

For Bitcoin Cash, beside the Bitcoin of the steps above (Ubuntu needs
`libatomic1` for Bitcoin Cash Node, which Fedora has):

<!-- host-vm: ubuntu -->
```sh
sudo apt-get install -y libatomic1
```

<!-- host-vm: both -->
```sh
cd ~
f=bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz
curl -fLO "https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/v29.2.0/$f"
echo "23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc  $f" | sha256sum -c
sudo mkdir /opt/bitcoin-cash-node
sudo tar -xzf "$f" -C /opt/bitcoin-cash-node --strip-components=1
sudo -u haskoin mkdir -p /var/lib/haskoin/bch/.bitcoin
sudo -u haskoin tee /var/lib/haskoin/bch/.bitcoin/bitcoin.conf > /dev/null <<'EOF'
coinstatsindex=1
disablewallet=1
[main]
port=8433
bind=0.0.0.0:8433
bind=127.0.0.1:8434=onion
rpcport=8432
zmqpubhashblock=tcp://127.0.0.1:28432
zmqpubhashtx=tcp://127.0.0.1:28432
zmqpubhashds=tcp://127.0.0.1:28432
EOF
sudo -u haskoin tee /var/lib/haskoin/bch/store.env > /dev/null <<'EOF'
NET=bch
PORT=3001
EOF
sudo tee /etc/systemd/system/bitcoin-cash-node@.service > /dev/null <<'EOF'
[Unit]
Description=Bitcoin Cash Node, network %i, for haskoin-store
Wants=network-online.target
After=network-online.target

[Service]
User=haskoin
ExecStart=/opt/bitcoin-cash-node/bin/bitcoind -datadir=/var/lib/haskoin/%i/.bitcoin
TimeoutStopSec=600
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now bitcoin-cash-node@bch haskoin-store@bch
```

A few seconds later, `curl -s http://localhost:3001/health` answers.

The pod has none of these problems: each node is alone in its container,
with its own data and ports.

## Upgrading

The one command, run again, finds what is installed and offers to upgrade
it. Without a terminal, `--upgrade` does it without asking:

```sh
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- --upgrade
```

The script of each release fetches the source of that release, so a pod
built here, or Nix's services, moves to the release whose script runs.
Options after `--` go to the installer, such as `--replace-old-database`
(below). Every pod and every network of Nix's services keeps its layout
([The three layouts of a pod](#the-three-layouts-of-a-pod)), a package's
too. A [pod package](#the-pod-package-debian-ubuntu-fedora) is upgraded by
the package manager.

A pod from a checkout you upgrade by running the installer again from a
newer release. On x86-64 it pulls that release's images; elsewhere Nix
builds them, and only what changed is built again. The node is always the
version that the store's release pins.

1. Read the release's notes in [CHANGELOG.md](../CHANGELOG.md): they say if
   the store's database has a new form that it cannot convert (below).
2. Get the release's tag, in a new clone or in your checkout:

   ```sh
   git clone --branch v3.0.0 https://github.com/jprupp/haskoin-store.git
   cd haskoin-store
   ```

   or, in an old checkout: `git fetch --tags`, then `git checkout v3.0.0`.
3. Run the installer, for yourself or for the machine, as at the first
   install:

   ```sh
   containers/pod/install btc
   sudo containers/pod/install --system btc
   ```

4. Check that the stores are healthy ([Logs](monitoring.md#logs)). The
   installer prints the release that it installed; `podman exec
   haskoin-btc-store haskoin-store --version` says it too (`sudo podman`
   for the whole machine).
5. Delete the checkout if you want: nothing installed refers to it.

**What the pods see.** They run on while the images are built. Only then
are the images and the units put in place, and each pod whose image or
units changed is restarted: the node gets up to ten minutes to write its
data and stop, then the pod starts again. If a build fails, the installer
stops before that point and the pods keep running on the old images and
units. Run again from the same release, the installer builds nothing and
restarts nothing.

**The data.** The volumes are never touched, and your drop-ins stay. The
libraries of the image are those of the nixpkgs that the release's
`flake.lock` pins.

**A database of an older form.** A new release may store its data in a form
that the store cannot convert. Each image says which forms its store opens,
and the installer refuses such a release once it has built it, before it
changes anything: the pods run on, on the old release. To let the store
delete that database and build it again from the node's files, install with
`--replace-old-database`, which writes `REPLACE_OLD_DATABASE=true` into the
store's unit. The store is then down while it builds its database again, as
for a first start. The node's data is not touched. The setting stays in the
unit until you run the installer again without it; meanwhile it acts only
on a database of an older version.

**Never back.** The installer refuses a release older than the one
installed. To go back, uninstall with `--data` and install the older
release afresh: the node then downloads the chain again.

## Uninstalling

The script removes what it finds, and keeps the data unless told `--data`:

```sh
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- --uninstall
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- --uninstall --data --remove-repository bch
```

The first removes every installation found and keeps the chains and the
databases. The second removes those of Bitcoin Cash, with their data, and
the repository from the package manager. By hand, a pod package is removed
by the package manager ([The pod
package](#the-pod-package-debian-ubuntu-fedora)), Nix's services by `sudo
nix/services uninstall [--data] NETWORK` ([With Nix](#with-nix)). A pod
from a checkout:

```sh
containers/pod/uninstall btc                     # for yourself
sudo containers/pod/uninstall --system btc       # for the machine
```

It stops the pod, removes its units, what Podman may have left of it, and
its image. It keeps the data, since a synced chain is days of work, and
prints the command that deletes it. With `--data` it deletes the two
volumes and your drop-ins of that network too. It works from any checkout,
and on a pod that is half installed or already gone. With the last pod it
also removes what the installer made for its builds (the image of Nix and
the volume `haskoin-nix`) and, for the machine, once no volume of the pods
is left, the user `haskoin-store` and its group.

## Troubleshooting

- **"Store 2 is there."** Store 3 never replaces Store 2, and nothing
  converts its database. The installer (`install.sh` and
  `containers/pod/install`) looks for a `haskoin-store` program whose
  `--version` says 2.x (on the `PATH`, in `/usr/local/bin`, `/usr/bin`,
  `/opt/haskoin-store/bin`, `~/.local/bin` and `~/.cabal/bin`, and the
  program of a running `haskoin-store`) and stops, with `--yes` and
  `--dry-run` too. Stop its service, delete its program, and its data if
  it is not wanted, then run the installer again. A pod of Store 3 runs its
  store inside a container, and a Store 3 program says 3.x, so neither is
  taken for Store 2. `--uninstall` is not stopped.
- **`podman ps` shows nothing, or `podman top` names a user by its id.**
  Run Podman as the owner of the pods: root for the machine's pods
  (`sudo podman ps`), you for your own. In your own pods the user shows as
  an id (`1000`), as the user namespace sees it; in root's Podman, by its
  name (`haskoin-store`). The image has no shell and no `cat`: read a file
  of a volume on the machine (`podman volume inspect` names its folder) and
  a file of the image with `podman cp`.
- **`systemctl enable` or `disable` of a pod's service is refused**
  ("transient or generated"). Quadlet writes the service, and the pod starts
  at boot because its unit says so. To stop that, add a drop-in with an
  empty `WantedBy=` ([pod.md](pod.md#logs-and-health)).
- **A build that was interrupted** leaves working containers, which keep
  their images in use. `podman ps --all --external` shows them; `podman rm
  --force` them by id, then install again.
- **`/health` answers 503.** The node is downloading the chain or the store
  is building its database; the answer says which. This takes hours or days
  on Bitcoin.
- **The script stops for want of room.** [Room on the
  disk](#room-on-the-disk) says what it needs and how to go on.
