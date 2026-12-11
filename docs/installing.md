# Installing Haskoin Store

## In short

A store needs three programs on one machine: a full node, Valkey (or
Redis), and the store itself. One command installs all three, for
Bitcoin, the best way that your Linux allows:

```sh
curl -fsSL https://packages.haskoin.com/install.sh | bash
```

It asks a few questions, each with an answer ready for Enter: the way,
which networks, whether to start the services. On Debian, Ubuntu and
Fedora it installs packages of the system, which the package manager
upgrades from then on. On any other Linux with Nix, Nix builds the three
as services of the machine. Elsewhere it installs the pod from the
source of its release. It says what it will do and how much disk the
chain needs, and asks before it changes anything. Run again, it finds
what it installed and offers to upgrade or remove it.

This page says how that script works, what it asks and what its options
are. Then it gives every way to install by hand, for those who want to
see each step or lay the machine out themselves.

## Words used here

| Word | What it means here |
| --- | --- |
| **the script** | `install.sh`, published at `https://packages.haskoin.com/install.sh`. In the repository it is `containers/pod/setup`. |
| **the pod** | The node, Valkey and the store of one network, each in a container, run together by Podman and started by systemd. Each network is a pod of its own, `haskoin-btc` for Bitcoin. |
| **the pod package** | The pod as a package of Debian, Ubuntu or Fedora, one for each network: `haskoin-store-pod-btc` and the others. It holds the pod's image, so the install downloads nothing else. |
| **the pod built here** | The same pod, installed from the source of the release by `containers/pod/install`. For a Linux that has no pod package. On x86-64 the installer pulls the release's published images from ghcr.io; on ARM and other processors, or with `--build`, it builds them on your machine with Nix in a container. |
| **the native packages** | `haskoin-store`, `haskoin-bitcoin-core` and `haskoin-bitcoin-cash-node`: the programs as services of the machine, without containers. |
| **Nix's services** | The node, Valkey and the store as services of the machine, without containers, built by Nix from the repository's flake: on NixOS by its module, elsewhere by `nix/services`. |
| **a network** | `btc` (Bitcoin), `bch` (Bitcoin Cash), `btctest4` and `bchtest4` (their test networks), `btcreg` and `bchreg` (regtest, a chain of your machine alone, for tests). |
| **for the whole machine** | Pods of root's Podman, run by the machine's systemd. The pod package is always this. |
| **for yourself** | Pods of your own rootless Podman, run by your systemd. Only the pod built here can be this. |
| **the layout** | Which of its three programs a pod runs: all three (the default), the node and the store with a Valkey or Redis of yours, or the store alone with a node and a Valkey or Redis elsewhere ([The three layouts of a pod](#the-three-layouts-of-a-pod)). |

## The one command

```sh
curl -fsSL https://packages.haskoin.com/install.sh | bash
```

`curl` downloads the script and `bash` runs it as it arrives. What it
does, in order:

1. **It looks at the machine:** the system and its release, from
   `/etc/os-release`, and the processor.
2. **It looks for haskoin-store already there:** pod packages, pods
   built here, the native packages, a store installed by hand. If it
   finds one, it asks what to do: upgrade it, remove it, or go on
   ([An installation already there](#an-installation-already-there)).
3. **It asks its questions** ([Choosing on the terminal](#choosing-on-the-terminal)).
   Enter takes the answer in brackets: the pod of Bitcoin, started now
   and at every boot.
4. **It chooses the way**, the first of [the table below](#the-ways-to-install)
   that the machine allows: the pod package on the releases that
   `packages.haskoin.com` builds for, on x86-64 (Debian 13, testing and
   unstable, Ubuntu 26.04 and 26.10, Fedora 45); else Nix's services, if
   the machine has Nix; else the pod built here. On NixOS it installs
   nothing, and prints the lines of the system's configuration that
   install the services ([On NixOS](#on-nixos)).
5. **It says what it will do**, and the room that the chain needs on
   the disk against the room there is ([Room on the
   disk](#room-on-the-disk)). Then it asks `Go on? [Y/n]`.
6. **It installs**, starts the node, Valkey and the store, and has them
   start at every boot.
7. **It prints the address of the store's `/health`.** The node then
   downloads the chain, which takes hours or days. Then the store builds
   its database from the node's files: hours on Bitcoin, about one on
   Bitcoin Cash. Until then `/health` answers 503 and says what the
   store is doing.

Its commands that need root run through `sudo`, which asks for your
password. As root, it runs them itself.

Options go after `bash -s --`. The `-s` tells bash to read the script
from the pipe, and what follows `--` goes to the script:

```sh
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- bch
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- --yes
```

The first offers Bitcoin Cash as the answer to "Which networks?". The
second asks nothing, and installs the pod of Bitcoin.

## The ways to install

In the order that the script tries them; `--nix`, `--pod` and `--native`
force one. A **layout** is which of the three programs run on the
machine ([The three layouts of a pod](#the-three-layouts-of-a-pod)):
**full** (all three), **own Redis** (the node and the store, with your
Valkey or Redis), **store alone** (the node and Redis elsewhere).

| Way | Where | What you get | Layouts |
| --- | --- | --- | --- |
| 1. [The pod package](#the-pod-package-debian-ubuntu-fedora) | Debian 13, testing, unstable, Ubuntu 26.04, 26.10, Fedora 45, on x86-64 | The pod, one signed package a network; the package manager upgrades it | all three, by the script's options |
| 2. [On NixOS](#on-nixos) | NixOS | Nix's services, from the flake's module, in the system's configuration (the script prints the lines) | all three, by the module's options |
| 2. [With Nix](#with-nix) | any other Linux with Nix and systemd | The same services, installed by `nix/services`, which the script runs | all three, by the script's options |
| 3. [The pod built here](#the-pod-from-a-checkout) | any Linux with Podman 5.4 | The pod, from the source of the release; the script upgrades it | all three, by the script's options |
| [The native packages](#from-a-package-debian-ubuntu-fedora) | the releases of 1, with `--native` | The store, its node and Valkey as services of the machine; one network | full; the others by hand |

[On the host, with Stack](#on-the-host-ubuntu-2604-or-fedora-45) builds
the store from source by hand; the script never takes it.

The pod is the way for almost everyone:

- **Nothing to install but Podman.** No compiler, no library, no node
  and no Redis on the machine, and nothing to configure: the node is set
  up with what the store needs, and the store finds the node and Valkey
  by itself.
- **The same versions for everyone.** The image holds the version of
  the node that the store's release pins, and the store built from that
  release. What runs is what the release was tested with.
- **Nothing collides.** Each network is a pod of its own, with its own
  ports and data, so Bitcoin and Bitcoin Cash run side by side with
  none of the care of [Two nodes on one host](#two-nodes-on-one-host).
- **Easy to remove.** One command removes it, and keeps the data unless
  told otherwise.

The native packages suit a fleet of stores, or a node and a layout of
your own. They run one node a machine: Bitcoin or Bitcoin Cash, on one
network.

## The script

### Its options

```text
install.sh [OPTION...] [NETWORK...] [-- INSTALL-OPTION...]
install.sh [OPTION...] LAYOUT-OPTION... NETWORK [-- INSTALL-OPTION...]
install.sh --upgrade [-- INSTALL-OPTION...]
install.sh --uninstall [--data] [--remove-repository] [NETWORK...]
```

With no network, it installs `btc`. With several, it installs a pod for
each (the native packages take one).

| Option | What it does |
| --- | --- |
| `--yes`, `-y` | Asks nothing: takes what the command line says, and the defaults for the rest. |
| `--interactive`, `-i` | Asks, as it does anyway on a terminal ([below](#choosing-on-the-terminal)), and refuses to run without one. |
| `--no-start` | Installs, and starts nothing, now or at boot. |
| `--start` | Starts the services now and at every boot. This is the default. |
| `--native` | The native packages, not the pod. Only where the pod package exists too. |
| `--nix` | Nix's services ([With Nix](#with-nix)), even where a package exists. Needs Nix. |
| `--pod`, `--direct` | The pod built here, even where a package or Nix exists. |
| `--system` | With the pod built here, run as an ordinary user: the pods of the whole machine, through `sudo`, not your own. As root, the pods are always the machine's. |
| `--repository URL` | The repositories at `URL`, with the key of `URL/keys/haskoin-store.asc`, in place of `packages.haskoin.com` and the key written in the script: for a test, or a mirror of your own. |
| `--ignore-disk-space` | Installs although the disk is short of the room that the chain needs ([Room on the disk](#room-on-the-disk)). Without it, a short disk stops the script when it cannot ask (no terminal, or `--yes`); on a terminal it asks, no by default. |
| `--dry-run` | Says what it would do, and the room on the disk. Changes nothing and runs no `sudo`. |
| `--upgrade` | Upgrades every installation found, without asking which: the packages by the package manager, the pods built here and Nix's services by building this release ([Upgrading](#upgrading)). |
| `--uninstall` | Removes the installations of the networks named, or of every network found. The data stays unless `--data`. |
| `--data` | With `--uninstall`, deletes the chain and the database too. For the native packages, the stores' databases in `/var/lib/haskoin`; the node's data folder stays, for you to delete. For Nix's services, `/var/lib/haskoin-store/NETWORK`. |
| `--remove-repository` | With `--uninstall`, removes the repository and its key from the package manager too. |
| `-- INSTALL-OPTION...` | For the pod built here, options of `containers/pod/install`, such as `--nix-option max-jobs 1` on a small machine ([Installing it](#installing-it)). |
| `--full` | The layout of a pod or of Nix's services ([The three layouts of a pod](#the-three-layouts-of-a-pod)), for one network: the node, Valkey and the store. A new install has it anyway; this brings back an install of another layout. |
| `--redis URL` | The layout of the node and the store, with your Valkey or Redis at `URL` (`redis://HOST:PORT`, no password in it). |
| `--redis-auth FILE` | Its password, the one line of `FILE` (`USER:PASSWORD` for a user of Redis's ACL). Any character: it goes into the URL percent-escaped. |
| `--node-rpc URL` | With `--redis`, the store alone, following the node whose JSON-RPC is at `URL` (`http://HOST:PORT/`, no user in it). Needs the next two. |
| `--node-rpc-auth FILE` | `USER:PASSWORD` of that RPC, the one line of `FILE`. |
| `--node-blocks DIR` | The node's `blocks` folder, mounted on this machine, read by the store in place. |
| `--stamp FILE` | For a maintainer: writes the copy to publish, with the commit of the checkout written in ([docs/packaging.md](packaging.md#publishing-the-script)). |
| `--help`, `-h` | Prints all of this. |

Four variables are for tests: `HASKOIN_SETUP_OS_RELEASE` names a file
read in place of `/etc/os-release`, `HASKOIN_SETUP_MACHINE` a processor
in place of `uname -m`, `HASKOIN_SETUP_NIX` the program `nix` (`none`: no
Nix), and `HASKOIN_SETUP_UNITS` a folder in place of
`/etc/systemd/system`, where Nix's services are. With `--dry-run`, they
show what the script would do on another system.

### Choosing on the terminal

On a terminal, the script asks, in order. Each question has an answer in
brackets, which Enter takes; the command line sets those answers, so
`bash -s -- --native bch` offers the native packages and Bitcoin Cash.

1. **What to do with an installation already there**, if it finds one:
   upgrade it, remove it, install another network, or quit. To remove
   it, it asks too whether to delete the data, and whether to remove the
   repository from the package manager.
2. **How:** where the pod package exists, the pod, the native packages,
   or Nix's services if the machine has Nix. Elsewhere it says why, and
   offers Nix's services or the pod built here, or with no Nix takes
   the pod built here.
3. **Whose pod**, for the pod built here, run as an ordinary user: yours,
   in your rootless Podman, or the whole machine's, through `sudo`.
4. **Which networks:** one or more numbers, such as `1 2` for Bitcoin and
   Bitcoin Cash. The native packages take one.
5. **Which layout**, for the pod or Nix's services of one network: full, the node and the
   store with your Valkey or Redis, or the store alone. For the last two
   it asks the addresses, and the passwords without showing them; it
   keeps the passwords in files that only you can read, removed when it
   ends ([The three layouts of a pod](#the-three-layouts-of-a-pod)).
6. **Whether to start the services** now and at every boot.

Then it says what it will do and the room on the disk, and asks once
more.

The questions are read from the terminal, `/dev/tty`, not from the
standard input: piped from `curl`, the standard input is the script
itself. With no terminal (in a job of CI, say) or with `--yes`, the
script asks nothing: it takes the command line and the defaults, the
pod of Bitcoin, started; and `--interactive` refuses to run.

### Room on the disk

A node keeps the whole chain, and the store builds its database beside
it. Before it installs, the script adds up what the networks need and
compares it with the free space of the file system where the data will
go:

| Way | Where the data goes |
| --- | --- |
| The pod package, or the pod built here for the whole machine | root's Podman: `/var/lib/containers/storage`, or the `graphroot` of `/etc/containers/storage.conf` |
| Your own pod built here | your Podman's storage, as `podman info` names it, usually `~/.local/share/containers/storage` |
| The pod built here, in both cases | also, for a build only (not a pull), Nix's store, the volume `haskoin-nix`, in the storage of the person who builds: 12 GB |
| The native packages | the node's data folder, `/var/lib/bitcoin` or `/var/lib/bitcoin-cash-node`, and the stores' databases, `/var/lib/haskoin` |

The figures, measured on 10 December 2026 on the owner's server, in GB
(10^9 bytes). The node's data is its blocks and undo data, its coins and
its index of coin statistics, without `txindex`, as the pod's node and
the packages' nodes run. The store's database is largest at the peak of
its first build, the bootstrap, when its temporary files are on the
disk too:

| Network | The node | The store, at the peak | The store, after | The script asks |
| --- | --- | --- | --- | --- |
| `btc` (block 979,538) | 912 | 569 | 349 | 1,975 |
| `bch` (block 981,144) | 254 | 156 | 93 | 547 |
| `btctest4` | 15 (with `txindex`) | about 7 | 4.3 | 30 |
| `bchtest4` | 0.9 (with `txindex`) | about 0.6 | 0.4 | 3 |
| `btcreg`, `bchreg` | as much as you mine | | | 2 |

The script asks for each figure and a third more, rounded up to a whole
GB: the chains grow, a disk bought for a store should last some years
of that growth, and RocksDB's compactions move the size by some percent
too. The testnets'
peaks were not measured: they are their final databases times 1.7, the
ratio of the two main networks. Their nodes were measured with
`txindex`, so their figures are upper bounds.

When there is not room, the script says by how much, and asks whether
to go on all the same (no by default). Without a terminal, or with
`--yes`, it cannot ask: it refuses, changes nothing and exits with 1,
unless you give `--ignore-disk-space`, which goes on all the same, on a
terminal too, without the question. The space may be elsewhere: a disk mounted at the folder
named gives it. A network already installed is left out of the count,
since its data is there already. The data of an earlier install that
was removed without `--data` is still on the disk too, and needs less.

The [bootstrap](bootstrap.md) needs memory too: half of what the system
has available when it starts, and 4 GB or more ([README,
Running](../README.md#running), "What a bootstrap needs").

### An installation already there

Before it installs, the script looks for haskoin-store on the machine:

| What it finds | How it knows |
| --- | --- |
| A pod package | the package `haskoin-store-pod-NETWORK`, by `dpkg-query` or `rpm` |
| A pod of the machine built here | its unit `/etc/containers/systemd/haskoin-NETWORK.pod`, or the layout before 3.0.0 |
| Your own pod built here | its unit `~/.config/containers/systemd/haskoin-NETWORK.pod` |
| The native packages | the package `haskoin-store`, and the stores of `/etc/haskoin-store/NETWORK/store.env` |
| Nix's services | their target `/etc/systemd/system/haskoin-NETWORK.target` |
| A store installed by hand | `/usr/local/bin/haskoin-store`, as in [On the host](#on-the-host-ubuntu-2604-or-fedora-45) |

If it finds one on a terminal, it lists them and offers:

1. **Upgrade it to this release.** Pod packages and native packages
   through the package manager (`apt-get install --only-upgrade`, `dnf
   upgrade`). Pods built here by building the release's image and
   running the installer again, which takes along every pod of its mode
   ([Upgrading](#upgrading)). Nix's services by `nix/services upgrade`
   with the flake of the release, every network in its own layout.
2. **Remove it**, with its data only if told. It is `--uninstall`
   ([Uninstalling](#uninstalling)).
3. **Go on** with the install. For a network already installed, the
   install is its upgrade.
4. **Quit**, with nothing changed.

A store installed by hand is listed, and left alone. A network runs one
way: the script refuses to install it another way while it is installed
as a pod or by the native packages and Nix's services are asked for, or
the other way round. Uninstall it first, which keeps its data.

Without a terminal, or with `--yes`, it does not ask: it installs what
the command line says, which upgrades a network already installed.

### Piped into bash: why it is safe

A script piped into `bash` is read as it arrives. Two things can go wrong
with such a script, and this one is written so that neither can:

1. **A download cut short.** If the connection breaks halfway, bash
   would run the half that arrived. Here every command is inside one
   function, `main`, and the last line calls it. Bash runs nothing
   until it has read that line, so a cut download runs nothing: at most
   it sets the constants at the top.
2. **A command that reads its input.** Piped, the standard input of the
   script is the script itself. A command that it runs, and that read
   its input, would eat the rest of the script. Here the script gives
   its commands the terminal as their input, or nothing, and asks its
   questions on the terminal, `/dev/tty`.

It also never takes the folder that you stand in for its own. Run from
a file of a checkout, the pod built here comes from that checkout; piped,
the script is no file, and fetches the source of its release.

The same holds when it is downloaded first and run as `bash install.sh`.
`bash <(curl -fsSL https://packages.haskoin.com/install.sh)` works too.

### Reading and checking it first

The one command trusts `packages.haskoin.com`: the download is over
HTTPS, so it comes from that server, but nothing checks the script
itself. Once it runs, every later step is checked. APT and DNF check
every package against the repository's key, which is written in the
script. The pod built here comes from the source of the release, fetched
by the commit written in the script, which git checks: a commit's id
names its content. So only the script itself is taken on trust.

To read it before it runs, download it first:

```sh
curl -fsSLO https://packages.haskoin.com/install.sh
less install.sh                                  # it runs commands as root
bash install.sh
```

To check its signature too: `install.sh` is signed with the key that
signs the repositories, and its signature, `install.sh.asc`, is
published beside it.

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
without the spaces), the one that this page gives on GitHub. The check
rests on that comparison. The key comes from the same server as the
script, and whoever could change the script there could change the key
too, and sign with a key of their own. This page on GitHub is another
source, and a key with that fingerprint is the project's. If the
signature is not good, do not run the script.

## The pod package: Debian, Ubuntu, Fedora

On Debian, Ubuntu and Fedora, the pod comes as a package of the system,
one for each network: `haskoin-store-pod-btc`, `-bch`, `-btctest4` and
`-bchtest4` (and `-btcreg`, `-bchreg`, regtest, for tests). The package
holds the image of the pod, so the install builds nothing and downloads
nothing else, and the repository's signature covers every byte that
runs. **Until the release of 3.0.0, the repository holds pre-releases**,
built from the development branch. The script takes this way on these
systems ([The one command](#the-one-command)). By hand, three steps, for
Bitcoin:

**1. The repository and its key**, the commands of [the native
packages](#from-a-package-debian-ubuntu-fedora), step 1 (on Debian
13, write `trixie` in place of `forky`).

**2. The package:**

```sh
sudo apt-get install -y haskoin-store-pod-btc        # Debian, Ubuntu
sudo dnf install -y haskoin-store-pod-btc            # Fedora
```

On Fedora, to start the pod now and at every boot (what the script
does, unless told `--no-start`):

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

On Debian and Ubuntu the pod starts at the install and at every boot, as
a package's service does there. On Fedora the package installs it off,
as Fedora's packages do with their services; the drop-in above adds what
the package leaves out, the start at boot. (Fedora's presets do not
apply: Podman writes the pod's service itself, and `systemctl enable`
refuses such services.) On Debian and Ubuntu, a drop-in `boot.conf` with
an empty `WantedBy=`, written before the install, keeps the pod off: the
package starts only a pod that is wanted at boot. The script's
`--no-start` does that, with a first line by which it knows its own
drop-in again.

It is the pod of [Running in a Podman pod](../README.md#running-in-a-podman-pod),
installed for the whole machine: a pod of root's Podman, run by the
machine's systemd as the service `haskoin-btc.service`, which `sudo
systemctl status|stop|start|restart haskoin-btc` controls, its programs
running as the system user `haskoin-store`. Its networks, ports, logs
and settings are those of that section; settings are drop-ins of its
units in `/etc/containers/systemd/`, which no upgrade touches ([For the
whole machine](../README.md#for-the-whole-machine-what-differs)).

**Upgrading** is the system's own: `sudo apt-get upgrade` or `sudo dnf
upgrade`. The package's script loads the new image while the pod runs;
then a running pod is restarted on it. A stopped pod stays stopped on
Fedora; on Debian and Ubuntu it is started, as services are there at an
upgrade, unless you took it out of the boot ([Logs and
health](../README.md#logs-and-health), the drop-in with an empty `WantedBy=`).
If the new image cannot be loaded, or its store cannot open the
database that the pod has, the script stops before it touches the pod:
the old pod runs on, and the package manager reports the failure. A
package upgrade never deletes a database: a release whose store could
not open the previous release's database would come under new package
names ([packaging.md](packaging.md), "The database at an upgrade").

**Removing** the package stops the pod and removes it, its units and its
image, and keeps its data. Installing it again finds the data. To delete
the data too:

```sh
sudo apt-get purge haskoin-store-pod-btc                                    # Debian, Ubuntu
sudo /usr/lib/haskoin-store-pod/uninstall --system --data btc               # Fedora, first,
sudo dnf remove haskoin-store-pod-btc                                       # then
```

Fedora has no purge, and `dnf remove` takes the uninstaller away with
`haskoin-store-pod-common`: once removed, `sudo dnf install
haskoin-store-pod-common` brings it back for that command. With the
last pod package purged (or its data deleted on Fedora), nothing of the
pods is left, not the user `haskoin-store`.

**Beside the native packages.** The pod of a network and the native
packages' node and store of the same network want the same ports
(8333 and 8332 for Bitcoin, 3000 for its store): the packages install
together, but the second to start fails, its port taken. Run one of
them for each network, or move the store's port of one ([The networks
and their ports](../README.md#the-networks-and-their-ports)). A pod of a checkout
and a pod package of the same network do not install together: each
refuses the other's, and says to uninstall it first, which keeps the
data for the other to find.

## From a package: Debian, Ubuntu, Fedora

On Debian, Ubuntu and Fedora, the store also comes from the repositories
of `packages.haskoin.com` as programs of the machine, without
containers, as packages of the system, signed, and updated with the rest
of it: for a fleet ([docs/fleet.md](fleet.md)), or a node and a
layout of your own. **Until the release of 3.0.0, what they hold are
pre-releases**, built from the development branch, whose version says
so (`3.0.0~DATE.TIME.COMMIT`); the release replaces them by an ordinary
upgrade. [docs/packaging.md](packaging.md) says how the packages
are built and checked. The script installs them with `--native`, for one
network: the steps below, with the node set for that network and the
store given the port of the pod's table (3002 for `btctest4`).

| System | Release | Name in the repository |
| --- | --- | --- |
| Debian | 13 (stable), 14 (testing), unstable | `trixie`, `forky`, `sid` |
| Ubuntu | 26.04 LTS, 26.10 | `resolute`, `stonking` |
| Fedora | 45 | `45` |

Debian
"testing" and "unstable" are releases that change every day: when one
moves a library that the store links (RocksDB, libsecp256k1), the
package can stop installing there until it is built again. Only
x86-64.

The packages:

| Package | What it holds |
| --- | --- |
| `haskoin-store` | The store, its unit `haskoin-store@NET` (an instance for each network: `btc`, `bch`), the store's settings in `/etc/haskoin-store/NET/store.env`, and its database in `/var/lib/haskoin/NET` |
| `haskoin-bitcoin-core` | Bitcoin Core, the project's official release unchanged, with its unit `bitcoin.service`, run by the user `bitcoin`, its settings in `/etc/bitcoin/bitcoin.conf` and its data in `/var/lib/bitcoin`. Debian and Ubuntu package no Bitcoin Core; Fedora's own, `bitcoin-core-server`, cannot start again under its SELinux policy once it has a block index ([docs/packaging.md](packaging.md#selinux-on-fedora)), and this package replaces it |
| `haskoin-bitcoin-cash-node` | Bitcoin Cash Node, the project's official release unchanged, with its unit `bitcoin-cash-node.service`, its settings in `/etc/bitcoin-cash-node/bitcoin.conf` and its data in `/var/lib/bitcoin-cash-node` |

The node's settings are those that the store needs, the same as in the
host install ([The node](../README.md#the-node)). `haskoin-store` recommends a
node of Bitcoin and Valkey, which the system installs with it unless
told not to; it requires neither, so a node or a Redis of your own will
do ([Running](../README.md#running)). Both nodes install a program named
`/usr/bin/bitcoind`, so the packages of the two conflict: **from
packages, one machine runs one node**, of Bitcoin or of Bitcoin Cash.
For both chains on one machine, take [the pod
package](#the-pod-package-debian-ubuntu-fedora).

The store runs as the node's user, `bitcoin`: the node makes its files
readable by its own user alone, and the store reads its block files and
its cookie. It finds them from the node's settings file, which its home
links to (`/var/lib/haskoin/NET/.bitcoin/bitcoin.conf`) and which names
the node's data folder (`datadir`). Nothing is enabled or started by an
install.

**1. The repository and its key** (the same for the pod packages). The key that signs the repositories
has the fingerprint `41C5 E633 E172 F5F2 BB14  0A42 1220 3B59 9D72 65D7`
(`gpg --show-keys` on the downloaded file prints it).

On Debian (the file names `trixie`, Debian 13; on testing or unstable,
add `sudo sed -i 's/^Suites: .*/Suites: forky/'
/etc/apt/sources.list.d/haskoin-store.sources`, or `sid`):

<!-- package-vm: debian -->
```sh
sudo curl -fsSL -o /etc/apt/keyrings/haskoin-store.asc https://packages.haskoin.com/keys/haskoin-store.asc
sudo curl -fsSL -o /etc/apt/sources.list.d/haskoin-store.sources https://packages.haskoin.com/keys/debian.sources
sudo apt-get update
```

On Ubuntu (the file names `resolute`, 26.04; on 26.10, add `sudo sed -i
's/^Suites: .*/Suites: stonking/' /etc/apt/sources.list.d/haskoin-store.sources`):

<!-- package-vm: ubuntu -->
```sh
sudo curl -fsSL -o /etc/apt/keyrings/haskoin-store.asc https://packages.haskoin.com/keys/haskoin-store.asc
sudo curl -fsSL -o /etc/apt/sources.list.d/haskoin-store.sources https://packages.haskoin.com/keys/ubuntu.sources
sudo apt-get update
```

On Fedora (dnf asks once to trust the key, and checks every package and
the repository's metadata with it):

<!-- package-vm: fedora -->
```sh
sudo curl -fsSL -o /etc/yum.repos.d/haskoin-store.repo https://packages.haskoin.com/keys/haskoin-store.repo
```

**2. The store, its node and Valkey:**

<!-- package-vm: debian ubuntu -->
```sh
sudo apt-get install -y haskoin-store
```

<!-- package-vm: fedora -->
```sh
sudo dnf install -y haskoin-store
```

**3. Valkey with nothing kept on disk**: step 4 of [the host
install](#on-the-host-ubuntu-2604-or-fedora-45), the same commands
(those of Ubuntu on Debian).

**4. Enable the node and the store**, for Bitcoin:

<!-- package-vm: all -->
```sh
sudo systemctl enable --now bitcoin.service haskoin-store@btc
```

The store may start before the node's RPC answers: it then stops, and
systemd starts it again five seconds later. Then, as in step 8 of the
host install, `curl -s http://localhost:3000/health` says what it is
doing; the node downloads the chain, and the store builds its database
from the node's files once it has. To follow them: `journalctl -f -u
haskoin-store@btc`, and `sudo -u bitcoin bitcoin-cli
-conf=/etc/bitcoin/bitcoin.conf getblockchaininfo`.

**Bitcoin Cash instead.** Install its node, which removes the node of
Bitcoin (`dnf` asks for `--allowerasing` to do so), and enable its
units:

```sh
sudo systemctl disable --now haskoin-store@btc bitcoin.service   # if Bitcoin ran
sudo apt-get install -y haskoin-bitcoin-cash-node                # Debian, Ubuntu
sudo dnf install -y --allowerasing haskoin-bitcoin-cash-node     # Fedora
sudo systemctl enable --now bitcoin-cash-node.service haskoin-store@bch
```

Its store answers on port 3001.

**Another network** (`testnet4`, `regtest`, and the others of
[Configuration](../README.md#configuration)): put the network's option first in the
node's settings file, and its section in place of `[main]`, as for the
host install; then give the store an instance of that name, whose home
links to the node's settings file, and enable it in place of the `btc`
one. For Bitcoin on testnet4 (Bitcoin Cash Node's section is
`[test4]`):

```sh
sudo sed -i -e '1i testnet4=1' -e 's/^\[main\]/[testnet4]/' /etc/bitcoin/bitcoin.conf
sudo install -d -o bitcoin -g bitcoin -m 0750 /var/lib/haskoin/btctest4 /var/lib/haskoin/btctest4/.bitcoin
sudo ln -s /etc/bitcoin/bitcoin.conf /var/lib/haskoin/btctest4/.bitcoin/bitcoin.conf
sudo install -d /etc/haskoin-store/btctest4
printf 'NET=btctest4\nPORT=3002\n' | sudo tee /etc/haskoin-store/btctest4/store.env
sudo systemctl enable --now bitcoin.service haskoin-store@btctest4
```

**Upgrading** is the system's own: `sudo apt-get upgrade` or `sudo dnf
upgrade`. An upgrade of `haskoin-store` restarts the stores that run;
an upgrade of a node package does not restart the node. Your edits of
the settings files are kept. Read the notes of the release in
[CHANGELOG.md](../CHANGELOG.md) first: if they say that the store's
database must be built again, add `REPLACE_OLD_DATABASE=true` to
`store.env` for that start ([A database of another
version](../README.md#a-database-of-another-version)).

**Removing** a package stops what it ran and keeps the data:
`/var/lib/haskoin` (the stores' databases), the node's data folder and
the user `bitcoin` stay. `apt-get purge` deletes the settings files too,
and says what it kept.

## On NixOS

On NixOS the store, its node and Valkey are services of the machine,
from a module of the flake that the system's configuration imports. Two
lines give the network `btc`: the units `haskoin-btc-node`,
`haskoin-btc-valkey` and `haskoin-btc-store`, grouped by
`haskoin-btc.target`, run as the user `haskoin-store`, with their data
in `/var/lib/haskoin-store/btc`:

```nix
# in the modules of a flake's nixosConfigurations, with the input
# haskoin-store.url = "github:jprupp/haskoin-store/v3.0.0";
haskoin-store.nixosModules.default
{ services.haskoin-store.networks.btc = { }; }
```

`sudo nixos-rebuild switch` builds them in the machine's Nix store and
starts them. An upgrade is `nix flake update haskoin-store` and a
rebuild, which restarts what changed. Removing the lines and rebuilding
stops the services and keeps the data. The same three layouts as the
pod's are options: a Redis or Valkey elsewhere (`redis`), or the store
alone with its node on another machine (`node.rpc`, `node.blocks`;
[docs/fleet.md](fleet.md)). `services.haskoin-store.binaryCache.enable =
true;` adds the project's binary cache to the machine's Nix.
[docs/nixos.md](nixos.md) has the options, a configuration without
flakes, and how it is made.

**The pod, as an option.** The pod of the other systems is the module
`nixosModules.pod`, with `services.haskoin-store-pod.networks.btc = { };`:
the same image and containers, in root's Podman
([docs/nixos.md](nixos.md), "The pod, as an option"). Take one or the
other for a network, never both: their ports and unit names are the
same, and `nixos-rebuild` stops with an assertion of each module if a
network is in both. The installer refuses `--system` on NixOS.

The flake's outputs and the modules exist for ARM (`aarch64-linux`) too.
ARM is allowed and **untested**: nothing of the store was built or run
there, the binary cache holds x86-64 only, so an ARM machine compiles
the store, its libraries and the nodes itself, and hashing is slower for
want of an ARM path in haskoin-core's SHA-256
([docs/nix.md](nix.md), "Processors"). The APT and DNF packages
are x86-64 only.

## With Nix

On a Linux that is not NixOS but has Nix (with its daemon, as the
installers of Nix set it up) and systemd, `nix/services` in a checkout of
the release installs the same services as the NixOS module, without a
pod. The script runs it where there is no pod package, or with `--nix`,
from the source of its release, with the flake of the same commit; its
`--upgrade` and `--uninstall` run it too. It needs Nix on the machine;
install Nix on each system as follows, if it has none:

```sh
sh <(curl --proto '=https' --tlsv1.2 -L https://nixos.org/nix/install) --daemon   # Ubuntu
sudo dnf install nix nix-daemon && sudo systemd-tmpfiles --create \
  && sudo systemctl enable --now nix-daemon                                       # Fedora
```

The installer of nixos.org refuses a Fedora with SELinux enforcing, its
default; Fedora's own packages work with it. They leave the daemon's
folders to the next boot, which `systemd-tmpfiles --create` makes now.
Then the services, by hand:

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

The passwords come from files, as the pod's installer takes them:
`redis.pw` holds the password (or `USER:PASSWORD`), `rpc.pw` holds
`USER:PASSWORD` of the node's RPC. Run again without a layout option, it
keeps the layout of a network installed.

It builds the store, the nodes and Valkey from the flake into the Nix
profile `/nix/var/nix/profiles/haskoin-store`, downloading them from the
project's binary cache, and writes the units, the user `haskoin-store`
and its folders. The URLs, which may hold passwords, go into
`/etc/haskoin-store/NETWORK/store.env`, readable by root alone. An
upgrade sets the profile to the new release and restarts the services;
the old one stays for a rollback. [docs/nixos.md](nixos.md), "Other
Linux with Nix", says more.

The pod built here stays available on such a machine:
`containers/pod/install --host-nix` builds it with the machine's Nix
([The pod from a checkout](#the-pod-from-a-checkout)). Take one or the
other for a network.

## The pod from a checkout

On any Linux with Podman, the installer of the repository builds the
images and installs the store, its node and Valkey in a Podman pod, which
systemd starts at boot. This is what the script does where no package is
built, from the source of its release, and with `--direct` anywhere; the
script's options after `--` go to this installer.

The pod is described in the README ([Running in a Podman
pod](../README.md#running-in-a-podman-pod)): its containers, the two ways
of installing it (for yourself, or for the whole machine), its networks
and ports, its logs, a Redis of your own, and where the data is. A pod
from a checkout is upgraded by hand, from a newer checkout, or by the
script ([Upgrading](#upgrading)).

### What you need

- **[Podman](https://podman.io/) 5.4 or later**, with systemd and cgroups
  version 2 (`podman info --format '{{.Host.CgroupsVersion}}'` says
  `v2`), and pasta, the network of rootless Podman (the package `passt`),
  which the build uses even for the whole machine.
  Ubuntu 26.04 has Podman 5.7.0, Debian 13 has 5.4.2, Fedora 43 has 5.8.
  Nothing else: no Nix, no compiler, no node.
- **Time and room for the first build.** From the binary cache, the first
  install downloads the programs and assembles the images: minutes. Without
  it (`--no-cache`, or a cache that does not answer), it compiles the
  store, its Haskell libraries and the node on your machine: 20 to 50
  minutes on 8 processors, by the speed of the machine and of its
  connection, of which much is downloading GHC and the libraries (about
  1.1 GB). That needs about 6 GB of memory, and keeps about 11 GB in Nix's
  store (the Podman volume `haskoin-nix`), so that later builds compile
  only what changed. The image of a network is about 220 MB on Bitcoin
  and 270 MB on Bitcoin Cash, and the images of several networks share
  most of it.
- **Room for the chain.** The node downloads and checks the whole chain,
  which takes hours or days. The store builds its database once the node
  is done. On Bitcoin, the node keeps about 912 GB and the store 569 GB
  at the peak of its build ([Room on the disk](#room-on-the-disk) has
  every network). Podman keeps all of it in the folder that the README's table gives
  ([Running in a Podman pod](../README.md#running-in-a-podman-pod)).
- **For yourself, and for the build of a pod for the whole machine:**
  the image is built in the rootless Podman of the person who runs
  `sudo`, then loaded into root's, so that person needs both of these
  too (only the sub-ids, for the whole machine):
  - **Subordinate user ids.** Rootless Podman gives the users inside a
    container user ids of their own, from a range that the machine
    reserves for you in `/etc/subuid` and `/etc/subgid`. Check that both
    have a line for you, such as `alice:100000:65536`:

    ```sh
    grep "^$USER:" /etc/subuid /etc/subgid
    ```

    Without one, an administrator adds them (`sudo usermod --add-subuids
    100000-165535 --add-subgids 100000-165535 alice`, then `podman system
    migrate`).
  - **Lingering**, so that the pods start at boot without anyone logging
    in. Without it, systemd runs your services only while you are logged
    in. Turn it on once: `loginctl enable-linger`. Fedora refuses that
    in a session over ssh; `sudo loginctl enable-linger "$USER"` works.

### Installing it

For Bitcoin, on its main network, for yourself:

```sh
git clone https://github.com/jprupp/haskoin-store.git
cd haskoin-store
containers/pod/install btc
```

Or for the whole machine:

```sh
sudo containers/pod/install --system btc
```

Name several networks to install several pods at once, such as
`containers/pod/install btc bch`. What the installer does:

1. With `--system`, it makes the system user `haskoin-store`, with no
   login and no home (`useradd --system`), as whom the programs of the
   containers run. It refuses to go on if it finds the layout of a
   pre-release before 3.0.0, and says how to remove it
   (docs/containers.md, "The layout before 3.0.0").
2. On x86-64 it pulls the image of each network from ghcr.io, by the
   digest that the table `containers/pod/images` gives for this release
   (`scripts/publish-images pod` published them): no Nix and no build.
   It does so only when the table is of this release and, in a git
   checkout, nothing but the table has changed since its commit. In
   any other case, on ARM and other processors, and with `--build`,
   `--no-cache`, `--host-nix` or `--nix-option`, it builds as follows.
   `containers/pod/setup` says which it will do. The build: it builds
   the image of each network with Nix, in a container of the
   official image of Nix (`docker.io/nixos/nix`, pinned by its digest),
   from a copy of the files of the checkout that git tracks. Nix
   downloads what the binary cache holds and compiles the rest. Nix's
   store is the Podman volume `haskoin-nix`, which keeps every package
   between installs. In a terminal Nix shows a bar of its progress;
   otherwise it prints a line for each package that it downloads or
   builds. Then it loads each image into Podman (with `--system`, the
   build runs in your own rootless Podman, as the person who ran `sudo`,
   and the images are loaded into root's). If a build fails, the
   installer stops there and changes nothing.
3. It writes the units into the folder of the README's table, and reloads
   systemd. With `--system`, it also writes the drop-in that gives the
   containers the ids of `haskoin-store`.
4. It starts each pod, and
   restarts a pod that runs if its image or its units changed. Valkey
   tells systemd itself when it is ready. The node is ready when its RPC
   answers, which Podman asks every two seconds. Then the store starts.

The node then downloads the chain. The store waits for it, then builds
its database from the node's block files (the bootstrap), then follows
the node. Until then `/health` answers 503 and says what the store is
doing. `containers/pod/install --help` says all of this too.

How long the build takes (a pull takes the time of the download, and
`--build` forces the build):

| Install | Time |
| --- | --- |
| The first, from the binary cache | about 2 minutes: 110 seconds for two networks in a fresh virtual machine of Ubuntu 26.04 (8 processors, 8 GB), downloads included; nothing compiled |
| The first, from an empty Nix store, compiled (`--no-cache`) | 20 to 50 minutes on 8 processors: 22 to 25 in a virtual machine of Ubuntu 26.04 with 8 processors and 12 GB; 50 for the first trial, half of it downloads |
| Again, from the same checkout | about 20 seconds for two networks: nothing is built, no pod restarted |
| Another network of the same chain | about half a minute: 5 seconds to build its small files, and about 10 to load each image of the pods of the mode into Podman |
| A new release that changes the store | about 2 minutes on 8 processors: the store compiled again, and nothing else unless the release changed it |

The pods of the same mode that are already installed are always taken
along, so that all of them run the same release. The installer refuses
to install a release older than the one installed: an older store may
not read the newer one's database.

**On a small machine,** let Nix build less at once:
`--nix-option max-jobs 1` builds one package at a time (two by default,
each with every processor), and `--nix-option cores 4` gives a build four
processors. Any setting of Nix's `nix.conf` can be given so.

#### The binary cache

A **binary cache** is a folder of files on a web server, from which Nix
downloads a program that is already compiled rather than compile it. At
each release the maintainer compiles the programs of the pods once, signs
them, and puts them in the cache of this project,
`https://packages.haskoin.com/nix`. The installer gives Nix that address
and the cache's public key, both pinned in
[containers/pod/nix-cache](../containers/pod/nix-cache). Nix still
assembles the images on your machine, in seconds, from what it
downloaded.

Nix checks every file that it takes from the cache against that key, and
refuses a file that the key did not sign. So the server need not be
trusted: whoever controls it can at worst make Nix compile. If the cache
does not answer, or lacks the release, Nix compiles what is missing and
the install goes on; a cache whose address leads nowhere costs one wait
of 15 seconds.

To compile everything yourself, leave the cache out:

```sh
containers/pod/install --no-cache btc
```

**A binary cache of your own.** `scripts/publish-nix-cache --key FILE
--out DIR` writes the cache of the checkout's release into a folder, signed
with your key (made by `nix key generate-secret`; give `--published none`
until it is served; docs/containers.md, "The binary cache"); any web
server can serve that folder. Give its address and
public key to the installer, with `--no-cache` to leave out the project's
cache, or without it to use both:

```sh
containers/pod/install --no-cache --nix-option extra-substituters https://cache.example.com \
  --nix-option extra-trusted-public-keys cache.example.com:BASE64KEY btc
```

A `--nix-option` comes after the installer's own settings of Nix, and
wins: `--nix-option substituters https://cache.nixos.org` would leave out
the project's cache too.

#### With the machine's Nix

If the machine has Nix, `--host-nix` builds the images with it, in its
own store, rather than in a container of Nix: no volume `haskoin-nix`,
and what the machine's store already holds is not built again. The
images are the same. The binary cache works only if your Nix trusts you
(root, or `trusted-users`), as for `--system`, or an administrator added
the cache to `/etc/nix/nix.conf`; otherwise the installer says so, and
Nix compiles what `cache.nixos.org` lacks
([docs/nixos.md](nixos.md#the-installer-with-the-machines-nix)).

```sh
containers/pod/install --host-nix btc
```

## The three layouts of a pod

A pod runs three programs. You choose which of them it runs; the others
are yours, elsewhere:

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
  shared by a fleet perhaps ([docs/fleet.md](fleet.md)).
- **store:** the store alone. It follows a node that runs elsewhere,
  perhaps on another machine: it calls the node's JSON-RPC, listens to its
  ZeroMQ (the store asks the node where), and reads the node's `blocks`
  folder in place, mounted read only on this machine, over NFS from
  another ([docs/fleet.md](fleet.md), "2. Several stores sharing one
  node", sets up the node and the mount). It needs a Valkey or Redis of
  yours too.

The options are the same for `install.sh`, `containers/pod/install` and
the installer of a pod package, for one network at a time:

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

The addresses are as the pod reaches them. A program on this machine
that listens on its loopback alone is out of reach of a pod of your own
until a drop-in forwards its port ([Your own Valkey or
Redis](../README.md#your-own-valkey-or-redis)); a pod of the machine
reaches the machine at `10.89.88.1`. The node must let the store's RPC
user call the methods of the README's whitelist, and publish ZeroMQ on
an address that the pod reaches. The store's user reads the blocks
folder: `haskoin-store` for the machine's pods, you for yours.

**Where it is kept.** The installer writes the layout as drop-ins of its
own (`layout.conf`) beside the pod's units: in
`/etc/containers/systemd/` for the machine's pods and the packages',
`~/.config/containers/systemd/` for yours. A part left out keeps its
unit but never starts; the store gets the addresses, with the passwords,
from `haskoin-NETWORK-store.container.d/secrets.env`, a file that only
root (or you) can read. Every install and upgrade keeps the layout that
it finds there; a layout option changes it, and restarts the pod.
`--full` takes the drop-ins away. The uninstaller removes them with the
pod.

**Health and ports.** The store's `/health` is on its usual port in every
layout, and checks the node and the Redis wherever they are. The store
alone publishes the store's port and nothing else: no peers' port, no
RPC; on a machine with ufw, the installer adds no rule for the peers.

## On the host: Ubuntu 26.04 or Fedora 45

Without containers, the store runs as a program of the machine beside
a node and Valkey. You build the store, install the node and Valkey, and
write their configuration and systemd units yourself. The steps below do
it for one network, Bitcoin (`btc`); [Two nodes on one
host](#two-nodes-on-one-host) adds Bitcoin Cash (`bch`) beside it. Type
them in order, as an ordinary user with sudo. Where a step differs, it
has a block for each system. They are run as written, from a fresh
system, by `scripts/release-tests host-vm ubuntu` and `host-vm fedora`
([docs/testing.md](testing.md#host-vm-the-installation-on-the-host)), on regtest with both
nodes.

What goes where:

| What | Where |
| --- | --- |
| The store | `/usr/local/bin/haskoin-store` |
| The nodes, each in a folder of its own, on no `PATH` | `/opt/bitcoin-core`, `/opt/bitcoin-cash-node` |
| Valkey | the distribution's package and service |
| The user that runs the node and the store | `haskoin`, a system user with no login |
| The data of a network: the node's in `.bitcoin`, the store's in `.haskoin-store` | `/var/lib/haskoin/btc/` |
| The units | `/etc/systemd/system/` |

**1. The tools of the build, and the source.** Install git, get the
source, and install the libraries of the build with the repository's
script (RocksDB, libsecp256k1 and zlib, and what the compiler needs):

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

**2. Stack**, the build tool of Haskell programs, as its own
documentation says ([Install Stack](https://docs.haskellstack.org/en/stable/install_and_upgrade/)):

<!-- host-vm: both -->
```sh
curl -sSL https://get.haskellstack.org/ | sh
```

**3. The store.** Stack downloads the compiler that `stack.yaml` names
and every Haskell library, builds them, then the store. The first build
takes about 20 minutes on 8 processors and needs several GB of memory; a
build after a change of the store takes a few minutes. (A store linked statically, one file that runs on any Linux, is
built with Nix, for developers: [docs/nix.md](nix.md#the-static-build).)

<!-- host-vm: both -->
```sh
stack build --copy-bins
sudo install -m 755 ~/.local/bin/haskoin-store /usr/local/bin/
```

**4. Valkey**, the store's Redis, from the distribution, with nothing
kept on disk. A Valkey that came back from a snapshot of an older state
could make the store answer from behind what it already showed, while
an empty one is rebuilt by the store ([Where the data
is](../README.md#where-the-data-is) says why).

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

**5. The node.** Neither distribution packages Bitcoin Cash Node, and
Ubuntu does not package Bitcoin Core. Fedora does (`bitcoin-core-server`,
32.1 in Fedora 45), but its SELinux policy confines that `bitcoind` to
Fedora's own folders, `/etc/bitcoin` and `/var/lib/bitcoin`: started on
the data folder of a network as below, it may not even read its
`bitcoin.conf` (seen on Fedora 45). So on both systems
each node is the project's official release, at the version that the
store's release pins, checked against the SHA-256 that the repository
pins in `packaging/nodes/releases` (the same as the project's signed list of
hashes). To
check the signatures as well, follow the project's own instructions:
[Bitcoin Core](https://bitcoincore.org/en/download/), "Verify your
download"; [Bitcoin Cash Node](https://gitlab.com/bitcoin-cash-node/announcements),
whose `SHA256SUMS` files the maintainers sign. On an ARM processor,
the archives are named `aarch64` in place of `x86_64`, and their hashes
are the last column of `packaging/nodes/releases`.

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

**6. The user and the configuration.** One system user runs the node
and the store, so that the store can read the node's files: Bitcoin Core
makes them readable by its own user alone ([The permissions of the
node's files](../README.md#the-node)). Each network has a folder, which is the
store's home: the store finds its node where `bitcoin-cli` would, in
`~/.bitcoin`, with its `bitcoin.conf` and its cookie, so it needs no
password and no option ([Running](../README.md#running)).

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

The node's options are those that the store needs ([The node](../README.md#the-node)):
its ZeroMQ messages, and the index of coin statistics, which the
store's first build of its database checks its coins with. The RPC is
on by default, on `127.0.0.1`, behind the cookie. The store's settings
are variables of its environment ([Configuration](../README.md#configuration)). On
a test network, put the option of the network first (`testnet4=1`,
`regtest=1`), and its section in place of `[main]`: `[testnet4]` for
Bitcoin Core, `[test4]` for Bitcoin Cash Node, `[regtest]`.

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

The store starts no node and no Redis: when either is missing it stops,
and systemd starts it again five seconds later. The node is given ten
minutes to write its data when it stops.

**8. Start them, and check.**

<!-- host-vm: both -->
```sh
sudo systemctl daemon-reload
sudo systemctl enable --now bitcoin-core@btc haskoin-store@btc
```

The store may start before the node's RPC answers: it then stops, and
systemd starts it again five seconds later. A few seconds after the
start, it answers:

```sh
curl -s http://localhost:3000/health
```

The node then downloads the chain, and the store waits for it, then
builds its database from the node's files ([Running](../README.md#running), "What a
bootstrap needs"). Until then `/health` answers 503 and says what the
store is doing; then 200, with `"ok":true`. To follow them:

```sh
journalctl -f -u haskoin-store@btc                 # the store; -u bitcoin-core@btc for the node
sudo -u haskoin /opt/bitcoin-core/bin/bitcoin-cli -datadir=/var/lib/haskoin/btc/.bitcoin getblockchaininfo
```

**Upgrading.** Read the notes of the release in
[CHANGELOG.md](../CHANGELOG.md). In the checkout, `git fetch --tags` and
`git checkout` the release's tag, then step 3, and `sudo systemctl
restart haskoin-store@btc`. If the release pins a new node, do step 5
again after `sudo rm -r /opt/bitcoin-core`, and restart the node's unit.
If the notes say that the store's database must be built again, add
`REPLACE_OLD_DATABASE=true` to `store.env` for that start ([A database
of another version](../README.md#a-database-of-another-version)).

### A fleet

Several stores of one network that are given the same Redis or Valkey
(`--redis-url`, `REDIS_URL` in `store.env`) work as one **fleet**: they
agree there on the block that they answer from and on the mempool, so a
load balancer may send any request to any of them and get the same
answer. Each store keeps its own database and follows a node: its own,
or one that the stores share (below). A store alone is a fleet of one,
and most installs are that. [docs/fleet.md](fleet.md) installs a
fleet on Ubuntu 26.04, with nginx in front;
[examples/fleet-pod](../examples/fleet-pod/README.md) is a toy of three
stores behind nginx in one pod; [docs/one-fleet.md](one-fleet.md)
has the design, and [Redis: the fleet](../README.md#redis-the-fleet) what Redis
needs.

### Sharing one node

The stores of a fleet may follow one node, so that the chain is
downloaded and checked once. On one machine the stores find the node by
themselves (`fleetTest` of `Haskoin.Store.IntegrationSpec`). A store of
another machine is given the node's RPC with a user and password
(`--node-rpc`), finds its ZeroMQ at the address that the node names,
which must then be an address of the node's machine and not `0.0.0.0`,
and reads the node's `blocks` folder mounted read only over NFS
(`--node-blocks`): [docs/fleet.md](fleet.md), "2. Several stores
sharing one node", sets it up and says what it costs.

### Two nodes on one host

Bitcoin Core and Bitcoin Cash Node both ship programs named `bitcoind`
and `bitcoin-cli`, both keep their data in `~/.bitcoin` by default, and
on the main networks both take the same ports: 8333 for peers and 8332
for the RPC (18444 and 18443 on regtest). To run both on one machine:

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

The pod has none of these problems on one machine: each node is alone
in its container, with its own data and ports, and the store of a pod
reaches only its own node. One more reason to take it.

## Upgrading

The one command, run again, finds what is installed and offers to
upgrade it. Without a terminal, `--upgrade` does it without asking:

```sh
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- --upgrade
```

The script of each release fetches the source of that release, so a pod
built here, or Nix's services, moves to the release whose script runs.
Options after `--` go to the installer, such as `--replace-old-database`
(below). Every pod, and every network of Nix's services, keeps its layout ([The three layouts of a pod](#the-three-layouts-of-a-pod)),
a package's too.

By hand, a [pod package](#the-pod-package-debian-ubuntu-fedora) is
upgraded by the package manager, with the rest of the system, and so are
the [native packages](#from-a-package-debian-ubuntu-fedora); what follows
is for a pod from a checkout. Nothing upgrades it by itself. To upgrade, you run
the installer again from a newer release. On x86-64 it pulls that
release's images; elsewhere Nix builds them: the store, and the node and
Valkey that it pins, with their files. Only what changed is built again;
the rest comes from Nix's store, the volume `haskoin-nix`.
The store and the node move together: the node is always the version
that the store's release pins, built from its source.

The steps, for a new release:

1. Read the release's notes in [CHANGELOG.md](../CHANGELOG.md). They say if
   the store's database has a new form that it cannot convert (step 3).
2. Get the release's tag, in a new clone or in the checkout that you
   have:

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

   If the notes say that the database must be built again, add
   `--replace-old-database` (below).
4. Check that the stores are healthy again ([Logs and health](../README.md#logs-and-health)).
   The installer prints the release that it installed; `haskoin-store
   --version` in the container says it too.
5. Delete the checkout if you want: nothing installed refers to it.

**What the pods see.** They run on while the images are built: minutes
for a new release whose libraries are the same, as long as a first
install for one that changes them all. Only then are the images and the units put in
place, all at once, and each pod whose image or units changed is
restarted. That is the only time that a pod is down: the node gets up
to ten minutes to write its data and stop (usually a few seconds), then
the pod starts again, and the store is back as soon as the node's RPC
answers. If any build fails, the installer stops before that point: the
old images and units stay, and the pods keep running on them. Run again
from the same release, the installer builds nothing and restarts
nothing.

**Security updates.** The image holds the libraries of the nixpkgs that
the release's `flake.lock` pins, and nothing updates them in between: a
fix of a library reaches the pod with a release of the store that moves
the pin.

**The data.** The volumes are never touched: the node and the store go
on from their data. A newer node on the data folder of an older one is
the normal case of an upgrade of the node. Your drop-ins stay too.

**A database of an older form.** A new release may store its data in a
form that the store cannot convert. Each image says which forms its
store opens, and the installer refuses such a release once it has built
it, before it changes anything: the pods run on, on the old release. To
let the store delete that database and build it again from the node's
files, install with `--replace-old-database`. The installer writes
`REPLACE_OLD_DATABASE=true` into the store's unit. The cost: the store
is down while it builds its database again, as long as a first start
(hours on Bitcoin, about one on Bitcoin Cash). The node's data is not
touched, and is not downloaded again. The setting stays in the unit
until you run the installer again without it. While it is there it does
nothing more: it acts only on a database of an older version.

**Never back.** The installer refuses a release older than the one
installed. To go back, uninstall with `--data` and install the older
release afresh: the node then downloads the chain again.

**What runs:**

```sh
podman image inspect --format '{{index .Labels "org.haskoin.pod.version"}}, {{index .Labels "org.haskoin.pod.node"}}' \
  localhost/haskoin-pod-btc:latest
podman exec haskoin-btc-store haskoin-store --version
podman exec haskoin-btc-node bitcoind -version | head -1
```

(For the whole machine: `sudo podman ...`.)

## Uninstalling

The script removes what it finds, and keeps the data unless told
`--data`:

```sh
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- --uninstall
curl -fsSL https://packages.haskoin.com/install.sh | bash -s -- --uninstall --data --remove-repository bch
```

The first removes every installation found, and keeps the chains and the
databases. The second removes those of Bitcoin Cash, with their data,
and the repository from the package manager. By hand, a pod package is
removed by the package manager ([The pod
package](#the-pod-package-debian-ubuntu-fedora)), Nix's services by
`sudo nix/services uninstall [--data] NETWORK` ([With Nix](#with-nix)).
A pod from a checkout:

```sh
containers/pod/uninstall btc                     # for yourself
sudo containers/pod/uninstall --system btc       # for the machine
```

It stops the pod, removes its units, what Podman may have left of it,
and its image. It keeps the data, since a synced chain is days of work,
and prints the command that deletes it. With `--data` it deletes the
two volumes and your drop-ins of that network too. For the machine, it
also removes an install of the layout of a pre-release before 3.0.0
(docs/containers.md, "The layout before 3.0.0"). It works from any
checkout, such as a new clone after the old one was deleted, and on a
pod that is half installed or already gone.

With the last pod it also removes what the installer made for its
builds, if it was not there before: the image of Nix, and the volume
`haskoin-nix` with every package built in it (a volume `haskoin-nix`
that you had before, from `nix/run`, stays). For the machine, with the
last pod and once no volume of the pods is left, it removes the user
`haskoin-store` and its group: nothing of the pods is then left.

| Command | Removes | Keeps |
| --- | --- | --- |
| `uninstall btc` | the pod, its units and its image; with the last pod, the image of Nix and `haskoin-nix` | the volumes of the node and of the store, and your drop-ins |
| `uninstall --data btc` | the same, the two volumes and your drop-ins of the network; for the machine, with the last pod, the user `haskoin-store` | nothing of the network |
