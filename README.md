# Haskoin Store

[![CI](https://github.com/jprupp/haskoin-store/actions/workflows/ci.yml/badge.svg)](https://github.com/jprupp/haskoin-store/actions/workflows/ci.yml)
[![Hackage haskoin-store](https://img.shields.io/hackage/v/haskoin-store.svg?label=haskoin-store)](https://hackage.haskell.org/package/haskoin-store)
[![Hackage haskoin-core](https://img.shields.io/hackage/v/haskoin-core.svg?label=haskoin-core)](https://hackage.haskell.org/package/haskoin-core)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/jprupp/haskoin-store/blob/master/LICENSE)

A Bitcoin (BTC) and Bitcoin Cash (BCH) block chain indexer with a REST
API, written in Haskell. It follows a full node, Bitcoin Core for Bitcoin
or Bitcoin Cash Node for Bitcoin Cash, through the node's JSON-RPC and
its ZeroMQ messages. The node talks to the network and judges every block
and transaction; the store indexes what the node took, in RocksDB, and
serves it.

Run it beside your node, with no argument, and it follows that node,
whatever chain it is: it finds the node where `bitcoin-cli` finds it, and
takes its network from what the node says it runs. It needs a node and a
Redis that run, and starts neither: with none to follow, it stops and
says what to set ([Quick start](#quick-start)).

- API reference: served by every server at `/`, with the file behind it at
  `/swagger.yaml` and `/openapi.json` ([API](#api))
- [Library documentation](https://hackage.haskell.org/package/haskoin-store)
  and [client documentation](https://hackage.haskell.org/package/haskoin-core)
  (`Haskoin.Store.Data` and `Haskoin.Store.WebClient` of haskoin-core)
- [Changelog](https://github.com/jprupp/haskoin-store/blob/master/CHANGELOG.md)
- [Report a bug](https://github.com/jprupp/haskoin-store/issues)

## Contents

- [Why Haskoin Store](#why-haskoin-store)
- [Design principles](#design-principles)
- [Features](#features)
- [Quick start](#quick-start)
- [Installing](#installing)
- [Running](#running)
- [Running in a Podman pod](#running-in-a-podman-pod)
- [Tutorial: following a wallet](#tutorial-following-a-wallet)
- [Configuration](#configuration)
- [API](#api)
- [How it works](#how-it-works)
- [Monitoring](#monitoring)
- [Using it from Haskell](#using-it-from-haskell)
- [Packages](#packages)
- [Development](#development)
- [Related projects](#related-projects)
- [License](#license)

## Why Haskoin Store

A Bitcoin node can tell you what is in block 800000, but not what the balance
of an address is, which transactions belong to a wallet, or which outputs it
can spend. Wallets, block explorers, payment processors and accounting tools
all need exactly those answers, for many users at once, in milliseconds.

The usual way to get them is to run an indexer next to a full node.
Haskoin Store is that indexer. It takes each block of the node's best
chain, keeps the shared mempool equal to the node's, keeps indices by
address, transaction and extended public key in RocksDB, and serves them
over a REST API. The node does what a node is for: it talks to the
peer-to-peer network and checks every rule of the chain. The store does
neither, so it has no rules of its own to get wrong. It has been used to
serve public Bitcoin and Bitcoin Cash APIs such as api.haskoin.com.

## Design principles

- **Index for the questions people ask.** Every index is laid out so that an
  API query is one seek and a short scan in RocksDB, newest first, which keeps
  response times flat as the chain grows.
- **Never half-write.** Each block is one atomic database write, and each
  change of the shared pool one step of Redis. A crash leaves the store at
  the previous block, with no repair step on restart.
- **Unconfirmed transactions matter.** The mempool is one pool in Redis that
  every store of a fleet shares, the mirror of the node's mempool, indexed
  by address and ordered before confirmed history. A wallet sees a payment
  the moment the node takes it.
- **Extended public keys are first class.** Wallets are mostly xpubs, so the
  store derives their addresses up to an exact gap, remembers the derivations,
  and keeps wallets ready in a cache in the Redis that the stores of a
  fleet share.
- **Bounded resources.** API limits stop one request from monopolising the
  server, slow event clients are dropped, and RocksDB memory has a budget.
- **Operable.** A health endpoint that tells a load balancer when an instance is
  behind, StatsD metrics for everything, configuration through flags or
  environment variables, and nothing to configure at all for a store
  beside its node.
- **The node is the judge.** The store checks no rule of the chain. It
  takes the node's best chain as the node gives it, keeps in the pool what
  the node's mempool holds, and gives every posted transaction to the node,
  whose answer is the answer. With one judge, the store and the node never
  disagree on what is valid. The cost: the store is as right as its node.
  See [docs/node.md](docs/node.md).
- **Events, not clocks.** The node says over ZeroMQ when it takes a block
  or a transaction, and the store asks its RPC only when such a message
  says that something changed, or when a request of `/health` asks how the
  node stands.

## Features

| Area            | What you get                                                                                |
| --------------- | ------------------------------------------------------------------------------------------- |
| Networks        | Bitcoin and Bitcoin Cash: mainnet, testnets and regtest                                     |
| Node            | Follows Bitcoin Core or Bitcoin Cash Node on the same machine over its JSON-RPC and ZeroMQ, and reads its block files in place: the node given, or the user's node, found as `bitcoin-cli` finds it ([The node](#the-node)) |
| Addresses       | Balances, transactions and unspent outputs (UTXO) of any address, alone or many at once      |
| Xpubs           | Balances, transactions and UTXO of extended public keys, for legacy, nested SegWit, native SegWit and Taproot addresses, from the fleet's cache in Redis |
| Tokens          | CashTokens on Bitcoin Cash: the tokens of every output, token balances of addresses, and the holders, transactions and UTXO of each category |
| Blocks and txs  | Lookup by hash, height or time; raw serialized forms; transactions of a block               |
| Mempool         | One pool in Redis shared by the fleet, the mirror of the node's mempool, by arrival time; double-spend proofs on BCH as the node shows them |
| Formats         | JSON                                                                                         |
| Live events     | New blocks and transactions as a JSON stream or over a WebSocket                            |
| Compatibility   | Endpoints in the style of Blockchain.info under `/blockchain/`                               |
| Operations      | A Podman pod of the node, Valkey and the store, run by systemd ([Running in a Podman pod](#running-in-a-podman-pod)), or the same three on the host of Ubuntu or Fedora ([Installing](#installing)); health check, StatsD metrics, RocksDB memory limits |

### What is not included

- No wallet: it never holds keys or signs anything.
- No checks of its own. The store makes no peer-to-peer connection, and
  checks no block and no transaction itself: the node does.
- No node and no Redis of its own: the store starts no program and no
  container. The repository has the recipes of the images of both nodes,
  of Valkey and of the store ([containers/](containers/)), and a Podman
  pod of all of them that systemd runs
  ([Running in a Podman pod](#running-in-a-podman-pod)); and the steps
  to run all three on the host ([Installing](#installing)).
- No address or transaction search by anything but its hash; no indices on
  scripts without an address.

## Quick start

The quickest way is a Podman pod that holds everything: the node, Valkey
and the store, each in its container, run by systemd. One script
installs it on any Linux, for Bitcoin:

```sh
curl -fsSLO https://packages.haskoin.com/install.sh
less install.sh                                  # read it first: it runs commands as root
bash install.sh btc
curl -s 'http://localhost:3000/health' | jq
```

On Debian, Ubuntu and Fedora, the script adds the repository of
`packages.haskoin.com` and installs the package `haskoin-store-pod-btc`,
which holds the pod; the package manager upgrades it from then on. On
Fedora the pod is installed off, as Fedora's services are: `bash
install.sh --start btc` starts it now and at every boot. On any other Linux, or on ARM (allowed, untested), the script
builds the pod on the machine with Nix, in a container, and installs it
(20 to 50 minutes the first time).
Then the node downloads the chain, and the store builds its database
once the node is done. [Installing](#installing) shows each way without
the script, and [Running in a Podman pod](#running-in-a-podman-pod) the
other networks and their ports, a Redis of your own, and where the data
is.

**To check the script before it runs.** `install.sh` is signed, with the
key that signs the repositories of packages, and its signature,
`install.sh.asc`, is published beside it. The same steps, with the
check:

```sh
curl -fsSLO https://packages.haskoin.com/install.sh
curl -fsSLO https://packages.haskoin.com/install.sh.asc
curl -fsSLO https://packages.haskoin.com/keys/haskoin-store.asc
gpg --show-keys haskoin-store.asc            # check the fingerprint: see below
gpg --import haskoin-store.asc
gpg --verify install.sh.asc install.sh       # "Good signature from Haskoin Packages"
bash install.sh btc
```

The fingerprint that `gpg --show-keys` prints must be
`41C5 E633 E172 F5F2 BB14  0A42 1220 3B59 9D72 65D7` (gpg may print it
without the spaces), the one that this README gives on GitHub. The check
rests on that comparison: the key comes from the same server as the
script, and whoever could change the script there could change the key
too, and sign with a key of their own. The README on GitHub is another
source, and a key with that fingerprint is the project's. If the
signature is not good, do not run the script.

The first form checks less: the download is over HTTPS, so it comes from
`packages.haskoin.com`, and you read the script, but nothing checks its
signature: it trusts that server. Once it runs, the script adds the
repository with the same key, written inside it, and APT or DNF then
checks every package with that key; on other systems it fetches the
source of its release by the commit written in it, which git checks. So
the signature of `install.sh` covers the one step that nothing else
checks: the script itself.

Without a pod, the store, the node and Valkey run on the host, from the
native packages or built by Stack ([Installing](#installing)).

### Beside a node of yours

Build and install the program (steps 1 to 3 of [On the host](#on-the-host-ubuntu-2604-or-fedora-45)),
then:

```sh
haskoin-store
curl -s 'http://localhost:3000/block/best' | jq
```

With no argument, the store finds what it needs on this machine, in this
order ([Running](#running)):

- **The node.** A node of yours that runs where `bitcoin-cli` would find
  it, with no argument (`~/.bitcoin/bitcoin.conf` and its cookie), is
  followed, on its own network: a Bitcoin Cash Node there gives a store
  of Bitcoin Cash, whatever ran there before. The log says which node it
  found and which network it chose. It must publish its ZeroMQ messages,
  and the store says which lines to add to its configuration when it
  does not ([The node](#the-node)).
- **Redis.** The one that answers on port 6379 of this machine. Redis is
  a database in memory; Valkey, its open-source fork, which most
  distributions ship as `valkey-server`, works the same.

The store starts neither. When no node runs there, or nothing answers on
port 6379, it stops at once with an error that says what it looked for
and what to set: `--node-rpc` for a node elsewhere, `--redis-url` for a
Redis elsewhere.

To follow a node of another machine's layout, give its RPC
(`--node-rpc`), its blocks folder (`--node-blocks`) and its network
(`--net`) ([Configuration](#configuration)).

## Installing

The script of the [Quick start](#quick-start), `install.sh` (in the
repository, `containers/pod/setup`), picks the way for
your machine: the pod package on Debian, Ubuntu and Fedora, the pod built
from source elsewhere. It says what it will do before it does it, and
asks, unless told `--yes` or run without a terminal. `bash install.sh
--uninstall btc` is the way back (with `--data`, the data goes too; with
`--remove-repository`, the repository too). The ways it takes, and two
more, by hand:

| Way | What you get | What you need |
| --- | --- | --- |
| 1. [The pod package](#the-pod-package-debian-ubuntu-fedora): **the way on Debian, Ubuntu and Fedora** | The node, Valkey and the store, each in a container, as one package of the system, signed, which installs and runs the pod, and which the package manager upgrades with the rest of the system | Debian 13, testing or unstable, Ubuntu 26.04 or 26.10, or Fedora 45, and sudo |
| 2. [From a package](#from-a-package-debian-ubuntu-fedora): the native packages | The store, its node and Valkey from the same repositories, each a systemd service of the machine that you enable and lay out: for a fleet, or a layout of your own | Debian 13 (stable), testing or unstable, Ubuntu 26.04 or 26.10, or Fedora 45, and sudo |
| 3. [On NixOS](#on-nixos): **the way on NixOS** | The same pod, as a module of the repository's flake, set up in the system's configuration | NixOS, with flakes |
| 4. [The pod from a checkout](#the-pod-from-a-checkout): **the way on any other Linux** | The same pod as 1, built on your machine with Nix in a container | Podman 5.4 or later |
| 5. [On the host, with Stack](#on-the-host-ubuntu-2604-or-fedora-45) | The store built from source with Stack, the node from its official release, Valkey from the distribution, each a systemd service that you write | Ubuntu 26.04 or Fedora 45, sudo, and 20 minutes for the first build |

### The pod package: Debian, Ubuntu, Fedora

On Debian, Ubuntu and Fedora, the pod comes as a package of the system,
one for each network: `haskoin-store-pod-btc`, `-bch`, `-btctest4` and
`-bchtest4` (and `-btcreg`, `-bchreg`, regtest, for tests). The package
holds the image of the pod, so the install builds nothing and downloads
nothing else, and the repository's signature covers every byte that
runs. **Until the release of 3.0.0, the repository holds pre-releases**,
built from the development branch. Three steps, for Bitcoin:

**1. The repository and its key**, the commands of [the native
packages](#from-a-package-debian-ubuntu-fedora), step 1 (on Debian
13, write `trixie` in place of `forky`).

**2. The package:**

```sh
sudo apt-get install -y haskoin-store-pod-btc        # Debian, Ubuntu
sudo dnf install -y haskoin-store-pod-btc            # Fedora
```

On Fedora, to start the pod now and at every boot (what `install.sh
--start` does):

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
refuses such services.)

It is the pod of [Running in a Podman pod](#running-in-a-podman-pod),
installed for the whole machine: a pod of root's Podman, run by the
machine's systemd as the service `haskoin-btc.service`, which `sudo
systemctl status|stop|start|restart haskoin-btc` controls, its programs
running as the system user `haskoin-store`. Its networks, ports, logs
and settings are those of that section; settings are drop-ins of its
units in `/etc/containers/systemd/`, which no upgrade touches ([For the
whole machine](#for-the-whole-machine-what-differs)).

**Upgrading** is the system's own: `sudo apt-get upgrade` or `sudo dnf
upgrade`. The package's script loads the new image while the pod runs;
then a running pod is restarted on it. A stopped pod stays stopped on
Fedora; on Debian and Ubuntu it is started, as services are there at an
upgrade, unless you took it out of the boot ([Logs and
health](#logs-and-health), the drop-in with an empty `WantedBy=`).
If the new image cannot be loaded, or its store cannot open the
database that the pod has, the script stops before it touches the pod:
the old pod runs on, and the package manager reports the failure. A
package upgrade never deletes a database: a release whose store could
not open the previous release's database would come under new package
names (docs/packaging.md, "The database at an upgrade").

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
and their ports](#the-networks-and-their-ports)). A pod of a checkout
and a pod package of the same network do not install together: each
refuses the other's, and says to uninstall it first, which keeps the
data for the other to find.

### From a package: Debian, Ubuntu, Fedora

On Debian, Ubuntu and Fedora, the store also comes from the repositories
of `packages.haskoin.com` as programs of the machine, without
containers, as packages of the system, signed, and updated with the rest
of it: for a fleet ([docs/fleet.md](docs/fleet.md)), or a node and a
layout of your own. **Until the release of 3.0.0, what they hold are
pre-releases**, built from the development branch, whose version says
so (`3.0.0~DATE.TIME.COMMIT`); the release replaces them by an ordinary
upgrade. [docs/packaging.md](docs/packaging.md) says how the packages
are built and checked.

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
| `haskoin-bitcoin-core` | Bitcoin Core, the project's official release unchanged, with its unit `bitcoin.service`, run by the user `bitcoin`, its settings in `/etc/bitcoin/bitcoin.conf` and its data in `/var/lib/bitcoin`. Debian and Ubuntu package no Bitcoin Core; Fedora's own, `bitcoin-core-server`, cannot start again under its SELinux policy once it has a block index ([docs/packaging.md](docs/packaging.md#selinux-on-fedora)), and this package replaces it |
| `haskoin-bitcoin-cash-node` | Bitcoin Cash Node, the project's official release unchanged, with its unit `bitcoin-cash-node.service`, its settings in `/etc/bitcoin-cash-node/bitcoin.conf` and its data in `/var/lib/bitcoin-cash-node` |

The node's settings are those that the store needs, the same as in the
host install ([The node](#the-node)). `haskoin-store` recommends a
node of Bitcoin and Valkey, which the system installs with it unless
told not to; it requires neither, so a node or a Redis of your own will
do ([Running](#running)). Both nodes install a program named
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
[Configuration](#configuration)): put the network's option first in the
node's settings file, and its section in place of `[main]`, as for the
host install; then give the store an instance of that name, whose home
links to the node's settings file, and enable it in place of the `btc`
one. For Bitcoin on testnet4:

```sh
sudo install -d -o bitcoin -g bitcoin -m 0750 /var/lib/haskoin/btctest4 /var/lib/haskoin/btctest4/.bitcoin
sudo ln -s /etc/bitcoin/bitcoin.conf /var/lib/haskoin/btctest4/.bitcoin/bitcoin.conf
sudo install -d /etc/haskoin-store/btctest4
printf 'NET=btctest4\nPORT=3000\n' | sudo tee /etc/haskoin-store/btctest4/store.env
sudo systemctl enable --now bitcoin.service haskoin-store@btctest4
```

**Upgrading** is the system's own: `sudo apt-get upgrade` or `sudo dnf
upgrade`. An upgrade of `haskoin-store` restarts the stores that run;
an upgrade of a node package does not restart the node. Your edits of
the settings files are kept. Read the notes of the release in
[CHANGELOG.md](CHANGELOG.md) first: if they say that the store's
database must be built again, add `REPLACE_OLD_DATABASE=true` to
`store.env` for that start ([A database of another
version](#a-database-of-another-version)).

**Removing** a package stops what it ran and keeps the data:
`/var/lib/haskoin` (the stores' databases), the node's data folder and
the user `bitcoin` stay. `apt-get purge` deletes the settings files too,
and says what it kept.

### On NixOS

On NixOS the pod for the whole machine is a module of the flake, which
the system's configuration imports. Three lines give the pod that
`install --system` gives elsewhere: the same image, the same containers
and ports, a pod of root's Podman whose programs run as `haskoin-store`,
and the service `haskoin-btc.service`:

```nix
# in the modules of a flake's nixosConfigurations, with the input
# haskoin-store.url = "github:jprupp/haskoin-store/v3.0.0";
haskoin-store.nixosModules.default
{ services.haskoin-store-pod.networks.btc = { }; }
```

`sudo nixos-rebuild switch` builds the image in the machine's own Nix
store and starts the pod. An upgrade is `nix flake update haskoin-store`
and a rebuild: the new image is loaded while the old pod runs, then the
pod restarts on it. Removing the lines and rebuilding stops the pod and
keeps its data in root's Podman's volumes. The installer refuses
`--system` on NixOS. The module changes the settings of the machine's
Nix only when asked: `services.haskoin-store-pod.binaryCache.enable =
true;` adds the binary cache. [docs/nixos.md](docs/nixos.md) has the
options (a socket, your own Redis, drop-ins, the firewall, the cache), a
configuration without flakes, and how it is made.

The flake's outputs and the module exist for ARM (`aarch64-linux`) too.
ARM is allowed and **untested**: nothing of the store was built or run
there, the binary cache holds x86-64 only, so an ARM machine compiles
the store, its libraries and the nodes itself, and hashing is slower for
want of an ARM path in haskoin-core's SHA-256
([docs/nix.md](docs/nix.md), "Processors"). The APT and DNF packages
are x86-64 only.

### The pod from a checkout

On any Linux with Podman, one command builds the images and installs
the store, its node and Valkey in a rootless Podman pod, which systemd
starts at boot (what `setup` does where no package is built):

```sh
git clone https://github.com/jprupp/haskoin-store.git
cd haskoin-store
containers/pod/install btc
```

The pod, whether from a package or from a checkout, is the way for
almost everyone:

- **Nothing to install but Podman.** No compiler, no library, no node
  and no Redis on the machine, and nothing to configure: the installer
  sets up the node with what the store needs, and the store finds the
  node and Valkey by itself.
- **The same versions for everyone.** The images hold the version of
  the node that the store's release pins, and the store built from that
  release. What runs is what the release was tested with.
- **Nothing collides.** Each network is a pod of its own, with its own
  ports and data, so Bitcoin and Bitcoin Cash run side by side with
  none of the care of [Two nodes on one host](#two-nodes-on-one-host).
- **Easy to remove.** One command uninstalls it, and keeps the data
  unless told otherwise.

[Running in a Podman pod](#running-in-a-podman-pod) says what you need
first, the other networks, how to install it for the whole machine, how
to use a Redis of your own, and how to upgrade. A pod from a checkout is
upgraded by hand, from a newer checkout ([Upgrading](#upgrading)); on
Debian, Ubuntu and Fedora, the pod package is upgraded by the package
manager. On NixOS, the same pod is a module of the repository's flake,
set up in the system's configuration ([On NixOS](#on-nixos)).

### On the host: Ubuntu 26.04 or Fedora 45

Without containers, the store runs as a program of the machine beside
a node and Valkey. You build the store, install the node and Valkey, and
write their configuration and systemd units yourself. The steps below do
it for one network, Bitcoin (`btc`); [Two nodes on one
host](#two-nodes-on-one-host) adds Bitcoin Cash (`bch`) beside it. Type
them in order, as an ordinary user with sudo. Where a step differs, it
has a block for each system. They are run as written, from a fresh
system, by `scripts/release-tests host-vm ubuntu` and `host-vm fedora`
([docs/testing.md](docs/testing.md#host-vm-the-installation-on-the-host)), on regtest with both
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
built with Nix, for developers: [docs/nix.md](docs/nix.md#the-static-build).)

<!-- host-vm: both -->
```sh
stack build --copy-bins
sudo install -m 755 ~/.local/bin/haskoin-store /usr/local/bin/
```

**4. Valkey**, the store's Redis, from the distribution, with nothing
kept on disk. A Valkey that came back from a snapshot of an older state
could make the store answer from behind what it already showed, while
an empty one is rebuilt by the store ([Where the data
is](#where-the-data-is) says why).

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
pins in `containers/` (the same as the project's signed list of
hashes). To
check the signatures as well, follow the project's own instructions:
[Bitcoin Core](https://bitcoincore.org/en/download/), "Verify your
download"; [Bitcoin Cash Node](https://gitlab.com/bitcoin-cash-node/announcements),
whose `SHA256SUMS` files the maintainers sign. On an ARM processor,
the archives are named `aarch64` in place of `x86_64`, and their hashes
are the `SHA256_ARM64` of the Containerfiles.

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
node's files](#the-node)). Each network has a folder, which is the
store's home: the store finds its node where `bitcoin-cli` would, in
`~/.bitcoin`, with its `bitcoin.conf` and its cookie, so it needs no
password and no option ([Running](#running)).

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

The node's options are those that the store needs ([The node](#the-node)):
its ZeroMQ messages, and the index of coin statistics, which the
store's first build of its database checks its coins with. The RPC is
on by default, on `127.0.0.1`, behind the cookie. The store's settings
are variables of its environment ([Configuration](#configuration)). On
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
builds its database from the node's files ([Running](#running), "What a
bootstrap needs"). Until then `/health` answers 503 and says what the
store is doing; then 200, with `"ok":true`. To follow them:

```sh
journalctl -f -u haskoin-store@btc                 # the store; -u bitcoin-core@btc for the node
sudo -u haskoin /opt/bitcoin-core/bin/bitcoin-cli -datadir=/var/lib/haskoin/btc/.bitcoin getblockchaininfo
```

**Upgrading.** Read the notes of the release in
[CHANGELOG.md](CHANGELOG.md). In the checkout, `git fetch --tags` and
`git checkout` the release's tag, then step 3, and `sudo systemctl
restart haskoin-store@btc`. If the release pins a new node, do step 5
again after `sudo rm -r /opt/bitcoin-core`, and restart the node's unit.
If the notes say that the store's database must be built again, add
`REPLACE_OLD_DATABASE=true` to `store.env` for that start ([A database
of another version](#a-database-of-another-version)).

#### A fleet

Several stores of one network that are given the same Redis or Valkey
(`--redis-url`, `REDIS_URL` in `store.env`) work as one **fleet**: they
agree there on the block that they answer from and on the mempool, so a
load balancer may send any request to any of them and get the same
answer. Each store keeps its own database and follows a node: its own,
or one that the stores share (below). A store alone is a fleet of one,
and most installs are that. [docs/fleet.md](docs/fleet.md) installs a
fleet on Ubuntu 26.04, with nginx in front;
[examples/fleet-pod](examples/fleet-pod/README.md) is a toy of three
stores behind nginx in one pod; [docs/one-fleet.md](docs/one-fleet.md)
has the design, and [Redis: the fleet](#redis-the-fleet) what Redis
needs.

#### Sharing one node

The stores of a fleet may follow one node, so that the chain is
downloaded and checked once. On one machine the stores find the node by
themselves (`fleetTest` of `Haskoin.Store.IntegrationSpec`). A store of
another machine is given the node's RPC with a user and password
(`--node-rpc`), finds its ZeroMQ at the address that the node names,
which must then be an address of the node's machine and not `0.0.0.0`,
and reads the node's `blocks` folder mounted read only over NFS
(`--node-blocks`): [docs/fleet.md](docs/fleet.md), "2. Several stores
sharing one node", sets it up and says what it costs.

#### Two nodes on one host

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

## Running

```sh
haskoin-store                                   # the node of this user
haskoin-store --net bch                         # Bitcoin Cash: that node, or an error
NODE_RPC=http://haskoin:CHANGE-ME@127.0.0.1:8332/ haskoin-store --node-blocks /srv/bitcoin/blocks
```

**The node** that the store follows is decided at its start
(`Haskoin.Store.Resolve`, tested whole by `Haskoin.Store.ResolveSpec`):

1. **`--node-rpc` given:** that node, which must run on this machine, or
   have its `blocks` folder mounted here and given with `--node-blocks`
   ([docs/fleet.md](docs/fleet.md)). Give it as `NODE_RPC` to keep its
   password out of the list of processes.
2. **Else the node of this user,** as `bitcoin-cli` with no argument finds
   it: the default data directory, its `bitcoin.conf`, its `includeconf`
   files, its cookie, read by the rules of the node
   (`Haskoin.Bitcoind.Local` of haskoin-core). The two nodes read the
   files by different rules (`chipnet=1` is main to Bitcoin Core), so the
   store reads them by both, asks at each address, and follows the node
   that answers there. A node that is starting is asked again every second, as
   `bitcoin-cli -rpcwait` does, with the reason logged once.
3. **When nothing runs there,** the store does not start: its error names
   where it looked, `--node-rpc`, and the section
   [Running in a Podman pod](#running-in-a-podman-pod). The store never
   starts a node.

Whatever else answers is an error that says what it is and names the way
out, `--node-rpc`: credentials refused, files that this user cannot read,
a node that is pruned, a `bitcoin.conf` that the node would not start
with, a node of another network than `--net`, or two different nodes that
answer at the two readings of the files.

**The network.** Without `--net`, the store's network is the one that the
node it follows says it runs: the node by its user agent, the chain by
its `getblockchaininfo`. Nothing from an earlier run is consulted. A
`--net` given is never overridden: a node of another network is the error
above. With `--net` and no `--node-rpc`, the store looks for the node of
that network in the user's default data directory.

**ZeroMQ.** The store asks the node where it publishes
(`getzmqnotifications`), and is given no address: a node that publishes
none of a topic that the store needs is refused, with the lines to add to
its configuration, in its syntax ([The node](#the-node)).

**A node loaded from a snapshot.** A Bitcoin Core that runs from an
assumeutxo snapshot (`loadtxoutset`) that it has not checked yet does not
have the blocks below the snapshot, which the store reads: the store
refuses to follow it, and says to start once `getchainstates` shows one
chain state, validated.

**The data** goes in a directory named after the network inside `--dir`:
the database in `db`, the temporary files of a bootstrap in
`bootstrap`, and a database of an older version, while
`--replace-old-database` deletes it, in `db-replaced`. So the stores of two networks share nothing, and two stores
on one network's folder are refused: the second stops before it looks
for Redis. The node must run on this machine, or its block files be
mounted here ([docs/fleet.md](docs/fleet.md)): the store reads them
where they are, keeps none of its own, and does not start if it cannot
read them ([Shared block files](#shared-block-files)).

**Redis:** the one of `--redis-url`, used as given; else the one that
answers on port 6379 of this machine, and anything else on that port is
an error; when nothing answers there, the store does not start, and its
error names `--redis-url` ([Redis: the fleet](#redis-the-fleet)).

**An empty database** (no best block) is built by the bootstrap from the
node's block files up to the node's best block, then the store follows
the node from there ([The bootstrap build](#the-bootstrap-build)). The node must be out of
its initial block download and must keep an index of coin statistics
(`-coinstatsindex=1`), which the bootstrap checks its coins with; the
store waits for both, which for a new node is the whole first sync, and
on any network but regtest stops at once, naming that line, if the node
keeps no such index. On regtest without that index, and on a chain of
the genesis block alone, it follows the node from the genesis block
instead. Meanwhile `/health`
answers 503 and says what the store is doing, and every other route
answers 503 (`behind-fleet`). The store keeps every index of the whole
chain in its database.

**What a bootstrap needs**, measured on the main networks on 7 December
2026, on a server of four cores and 62 GB of memory that other stores and
nodes shared, with the store held by systemd to 16 GB of memory and two
and a half cores ([docs/bootstrap.md](docs/bootstrap.md)):

- **disk:** on Bitcoin, 569 GB at the peak, in the network's folder
  inside `--dir`, beside the node's own files, and 352 GB once the
  bootstrap has deleted its temporary files;
- **memory:** half of what the system has available when the bootstrap
  starts, or half of what a systemd `MemoryMax` of the service leaves,
  and about a tenth more; give it 4 GB or more. The process held 5.9 GB
  at most on Bitcoin and 7.1 GB on Bitcoin Cash. Under a `MemoryMax`,
  the memory that systemd counts for the service reaches the limit all
  the same: the rest is the system's cache of the files read, which the
  limit keeps from crowding other services;
- **time:** 2 hours 54 minutes on Bitcoin (to block 979,151, 161.6
  million coins) and 51 minutes on Bitcoin Cash (to block 980,655, 58.8
  million coins). A machine that the store has to itself is faster.

For a big public deployment, also set `MALLOC_ARENA_MAX=2` to keep glibc
from fragmenting RocksDB's memory.

### The node

**Which node.** Bitcoin Core for a store of Bitcoin, Bitcoin Cash Node for
a store of Bitcoin Cash, on the network of `--net`. At each connection
the store checks the node's first block, its user agent (`/Satoshi:` or
`/Bitcoin Cash Node:`) and that it is not pruned, and stops following a
node that fails, saying why in the check `node` of `/health` (`checkNode` of
`Haskoin.Store.Node.Link`). The node needs no `-txindex`: the store asks
it only for transactions of its mempool, and for blocks.

**An image of the node.** The store starts no node, and runs with one
installed in any way. [containers/](containers/) has a Containerfile of
each node: its official release, checked against a SHA-256 that the
repository pins, on Ubuntu 26.04, run as an ordinary user
([docs/containers.md](docs/containers.md)). The tests run their nodes
from these files, and so does the pod of
[Running in a Podman pod](#running-in-a-podman-pod).

**ZeroMQ.** The store asks the node where it publishes each topic
(`getzmqnotifications`, `Haskoin.Store.Node.Topics`), and makes one
connection to each address that carries a topic that it hears: the topics
may be on one address or on several. The link is up, and `zmq` of the
check `node` of `/health` is `true`, once every connection is subscribed.

| Topic | Node option | Bitcoin Core | Bitcoin Cash Node |
| --- | --- | --- | --- |
| `sequence` | `-zmqpubsequence` | **required**: the mirror of the mempool hears what the node takes and lets go only on it, and the store hears blocks connected and disconnected | the node does not have it |
| `hashblock` | `-zmqpubhashblock` | **required** | **required**: how the store hears of a new block |
| `hashtx` | `-zmqpubhashtx` | not used: `sequence` says the same and more, and the store does not subscribe to it | **required**: how the mirror of the mempool hears of a new transaction |
| `hashds` | `-zmqpubhashds` | the node does not have it | optional: without it, the store follows the node and logs once the line that would add it; the double-spend proofs are then read only after each reading of the mempool, at each block |

A node that publishes a required topic nowhere is refused at the store's
start, with the lines to add to its configuration file, in the node's
syntax, on the address where it already publishes another topic, or on
`tcp://127.0.0.1:28332`. For Bitcoin Core:

```ini
zmqpubhashblock=tcp://127.0.0.1:28332
zmqpubsequence=tcp://127.0.0.1:28332
```

An address that listens on all interfaces (`0.0.0.0`, `*`) is reached on
the loopback. Bitcoin Core writes a Unix socket `unix:/run/node/zmq.sock`
and Bitcoin Cash Node `ipc:///run/node/zmq.sock`; the store takes both
forms ([docs/node.md](docs/node.md), "Setting it up"). The socket has no
password: keep it on the machine of the node and the store.

**JSON-RPC.** The store calls the node's RPC with the client of
haskoin-core (`Haskoin.Bitcoind.Rpc`), each call a typed method. It never
asks the node for a block: it reads blocks in the node's files.

#### The node's RPC methods

These are all the methods that the store calls, in the form of the
node's `rpcwhitelist` (the user's name is yours to choose). `haskoin-store` calls them from `Haskoin.Store.Node.Link`
(the node's chain and its checks), `Manager.Files` (where its files are,
at start), `Mirror.Node` (its mempool), `sendNode` of `Haskoin.Store.Web.ToNode` (`POST /transactions`), and
`Prepare` and `Bootstrap.Node` (the bootstrap of an empty database: `getindexinfo`, `gettxoutsetinfo`):

```ini
# Bitcoin Core
rpcwhitelist=haskoin-store:getbestblockhash,getblockchaininfo,getblockhash,getblockheader,getchainstates,getindexinfo,getmempoolentry,getnetworkinfo,getrawmempool,getrawtransaction,getrpcinfo,gettxoutsetinfo,getzmqnotifications,sendrawtransaction
```

```ini
# Bitcoin Cash Node
rpcwhitelist=haskoin-store:getbestblockhash,getblockchaininfo,getblockhash,getblockheader,getdsprooflist,getindexinfo,getmempoolentry,getnetworkinfo,getrawmempool,getrawtransaction,getrpcinfo,gettxoutsetinfo,getzmqnotifications,sendrawtransaction
```

The lines cannot be split, as the node reads each on one line. Two lines
for one user leave it only the methods that both name. Both nodes read the whitelists
in `InitRPCAuthentication` of `src/httprpc.cpp`, and once one is set, any
other user, the cookie's too, may call nothing unless the node also has
`-rpcwhitelistdefault=0`. A test keeps these lists equal to the methods
that the code can call (`Haskoin.Store.Node.RpcSpec`), and the tests run
every store against a node that lets it call these methods and no other.

**A method that the node refuses.** A node refuses a whole request with
HTTP 403 and no body when one of its methods is not in the user's
whitelist (`ExecuteHTTPRPC` in `src/httprpc.cpp` of Bitcoin Core,
`HTTPRPCRequestProcessor::ProcessHTTPRequest` in that of Bitcoin Cash
Node). The store sends several calls in one request, and names them all:

```text
The node refused the store's call of getbestblockhash, getrawmempool (HTTP 403): its -rpcwhitelist
does not let the store's user of the RPC call one of those methods. Allow every method of the
README's list for the chain ("The node's RPC methods").
```

That is one line in the log, broken here to be read. The store logs it,
`rpc` of the check `node` of `/health` turns false, and the link retries every second, as
for a node that does not answer. A refusal before the store follows is
named the same way: at its start (`getnetworkinfo`, `getblockchaininfo`,
`getchainstates`, `getzmqnotifications`), where it stops, and while it
prepares an empty database (`getblockchaininfo`, `getindexinfo`), where
it asks again every second. A wrong password is told apart (HTTP
401: check the credentials of `--node-rpc`), and so is a node that is
still starting. The node's `debug.log` names the method too: "RPC User haskoin-store not allowed to call method …".

**Coin statistics.** The bootstrap of an empty database checks its
coins against the node's at a height of the past, which needs
`-coinstatsindex=1` on the node ([The bootstrap build](#the-bootstrap-build)).

**The permissions of the node's files.** The store reads the node's
`blocks` folder in place: `blk*.dat`, `rev*.dat`, `xor.dat` on Bitcoin
Core, and the block index in `blocks/index`. It never writes there, and
keeps no copy of its own: the chain is on the machine once.

- **Bitcoin Core** sets the umask 0077 when it starts, whatever it is
  given (`SetupEnvironment` in `src/common/system.cpp`), and has no
  option to change it. Its files are made readable by its own user only:
  run the store as the node's user, or give the store's user POSIX ACL
  entries, with no restart of the node: search on the folders above
  `blocks/`; read and search on `blocks/`, with *default* entries that
  the files the node creates later inherit in spite of the umask; and
  read on the files that exist. None gives write access. The commands,
  seen to work on Ubuntu 26.04 with both nodes, are in
  [docs/shared-files.md](docs/shared-files.md), "A node that runs as
  another user". A tool that copies the folders must keep the ACLs
  (`rsync -A`), and `test -r` wrongly says "not readable" for such a
  file: check by reading one (`head -c1 FILE`) or with the store, which
  tells whether it can read the files by reading them, never from their
  mode bits.
- **Bitcoin Cash Node** does the same unless it is started with
  `-sysperms` (`AppInitBasicSetup` in `src/init.cpp`). With it, the files
  that it makes take the umask of its process, so a group that the
  store's user is in can read them: for example the node's group, with
  `UMask=0027` in the node's systemd unit. What it wrote before keeps its
  mode: change that once, with `chmod -R g+rX` on the data directory.

A store that cannot read the files does not start, and says what to do
([Shared block files](#shared-block-files),
[docs/shared-files.md](docs/shared-files.md)).

## Running in a Podman pod

The simplest way to run a store, and the one this repository recommends,
is a pod that holds all it needs. A **pod** is a group of containers
that Podman runs together: they share one network, so each reaches the
others on `127.0.0.1`. The script `containers/pod/install` installs such
a pod for each network that you name, with three containers. For
Bitcoin, the pod `haskoin-btc`:

| Container | What runs in it |
| --- | --- |
| `haskoin-btc-node` | Bitcoin Core (Bitcoin Cash Node in a pod of Bitcoin Cash) |
| `haskoin-btc-valkey` | Valkey, the store's Redis |
| `haskoin-btc-store` | haskoin-store |

All three run one image, `localhost/haskoin-pod-btc`, which the installer
builds on your machine with [Nix](https://nixos.org/) from this
repository's flake: the store, Valkey and the node, each compiled from
its source, and the configuration file of each program, which Nix writes
from one table of settings. The image holds nothing else: no Linux
distribution, no shell, no package manager. Nix itself runs in a
container too, so the machine needs Podman and nothing more. Nix
downloads the compiled programs of a release from the project's binary
cache, so an install takes minutes; without the cache it compiles them,
most of an hour ([The binary cache](#the-binary-cache)).

The installer then writes **Quadlet units**: small files that Podman's
Quadlet turns into systemd services. From then on systemd does all the
work: it starts the pod at boot, and starts again any container that
stops. The store is meant to be run that way: when it loses its node or
its Redis, it stops, and systemd starts it again. Nothing is fetched or
built at boot: a pod starts on the image and the units that the
installer put there. Nothing that is installed refers to the checkout
either, so you may delete it once the install is done. An upgrade is
something that you do, by running the installer again from a newer
checkout ([Upgrading](#upgrading)).

![The pod: its containers, its volumes, its ports, and who talks to whom](docs/figures/pod.svg)

Each program is given only the path of its configuration file and its
data folder: the node `-conf=/etc/haskoin/bitcoin.conf -datadir=/data`,
Valkey `/etc/haskoin/valkey.conf`. The store is given no setting but its
network, which the image names. It looks where it looks on any machine
([Running](#running)), and the pod puts things there: the node's data
folder is mounted, read only, at the store's `~/.bitcoin`, where
`bitcoin-cli` would look, and Valkey answers on port 6379 of the pod.
The store proves itself to the node with the node's cookie, the password
that the node writes in its data folder at each start, so no password is
written in any file. Every program runs as an ordinary user of its
container, on a read-only filesystem, with no privileges.

There are two ways to install the pods, each the one that Podman
documents for its case, from the same templates of units:

| | For yourself | For the whole machine (`--system`) |
| --- | --- | --- |
| Whose pods | yours: your **rootless Podman** (Podman run by you, not root) and your systemd (`systemctl --user`) | the machine's: root's Podman, and the machine's systemd, as Podman documents for system services |
| Commands | `systemctl --user ... haskoin-btc-pod` | `sudo systemctl ... haskoin-btc`, as for any service |
| The node, Valkey and the store run as | you | the system user `haskoin-store`, which the installer makes (no login, no home) |
| What runs as root | nothing | the installer and the uninstaller; Podman's own processes (Podman, `conmon`, which watches each container, the network helpers); not the programs of the containers |
| Network | pasta, a program of yours that carries the traffic | Podman's bridge, a virtual network of the kernel |
| Units in | `~/.config/containers/systemd/` | `/etc/containers/systemd/` (`/usr/share/containers/systemd/` for a [pod package](#the-pod-package-debian-ubuntu-fedora)) |
| Data and images in | `~/.local/share/containers/storage/` | `/var/lib/containers/storage/` |
| Starts at boot | when lingering is on (below) | yes, as the installer leaves it |

**What differs in security.** For yourself, nothing of the pod runs as
root: a program that broke out of its container would be you, an
ordinary account. For the whole machine, Podman itself runs as root, as
for any container of root, but the node, Valkey and the store do not:
they run as `haskoin-store`, with no privileges, so a program that broke
out would be that account, unless it also broke Podman or the kernel.
The second is the usual shape of a system service in containers; the
first gives away a little less ([For the whole
machine](#for-the-whole-machine-what-differs)).

### Native or pod?

You may run the store without a pod, compiled on your machine and beside
your own node and Redis ([On the host](#on-the-host-ubuntu-2604-or-fedora-45), [Running](#running)).
A pod is easier to install and to remove, keeps each program in its own
container, and needs nothing on the machine but Podman. What it may cost
is its network. In the pod for one user, the clients of the store reach
it through **pasta**, a program that copies the traffic between the
machine and a rootless pod. In the pod for the whole machine, they reach
it through Podman's **bridge**, a virtual network inside the kernel.

We measured both against a native store, in one virtual machine of
Fedora 45 with 6 processors and 8 GB, on a machine with 12 cores. The
tool [wrk](https://github.com/wg/wrk) sent requests from 8 clients at
once, to the same chain in each store, and pasta had a processor of its
own (requests a second; in brackets, against native):

| Request | Native | Pod for one user | Pod for the machine | Pasta's CPU, against the store's |
| --- | --- | --- | --- | --- |
| `/health` | 16,949/s | 17,163/s (+1%) | 18,456/s (+9%) | 8% |
| Balance of an address | 23,716/s | 24,150/s (+2%) | 24,895/s (+5%) | 12% |
| 100 transactions of an address | 6,837/s | 7,277/s (+6%) | 7,365/s (+8%) | 4% |
| Summary of an xpub of 300 addresses | 1,215/s | 1,188/s (-2%) | 1,182/s (-3%) | 2% |
| A block of 5,001 transactions, as JSON | 17/s | 17/s (-1%) | 17/s (-1%) | 1% |
| The same block, raw, in hex (2.2 MB) | 1,113/s | 1,156/s (+4%) | 1,067/s (-4%) | 19% |
| The same block, raw, compressed by zstd | 502/s | 497/s (-1%) | 489/s (-3%) | 4% |
| The same block, raw, 64 clients at once | 942/s | 972/s (+3%) | 905/s (-4%) | 19% |

Neither pod was ever more than 4% slower than the native store, and the
same store run from the pod's image without either network was within
4% of it too: the differences, both ways, come from the stores
themselves, not from the network. The bridge's own work, in the kernel,
was too small to see. Pasta did not slow the store, but it spends CPU
time of its own, up to a fifth of the store's for large answers, and it
is on the path of every request: when it had to share a processor with
busy Valkey, the pod for one user answered up to 39% fewer requests. So
for most users no way costs anything they would notice. If your machine
is kept busy, run the store natively or as the machine's pod, or have the
clients ask for compressed answers (`Accept-Encoding: zstd`), which
pasta carries for less. The figures come from a virtual machine; an
earlier measure on hardware, with an older pod, found the pod for one
user 23% slower on megabytes sent uncompressed to 64 clients, which
this one did not see. The method and every figure are in
[docs/containers.md](docs/containers.md#native-or-pod-the-measure).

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
  which takes hours or days, and needs as much disk as the node needs on
  any machine; this repository has not measured it. The store builds its
  database once the node is done: on Bitcoin, 352 GB, and 569 GB at the
  peak of the build ([Running](#running), "What a bootstrap needs").
  Podman keeps all of it in the folder of the table above.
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
2. It builds the image of each network with Nix, in a container of the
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
3. It writes the units into the folder of the table above, and reloads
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

How long the build takes:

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
[containers/pod/nix-cache](containers/pod/nix-cache). Nix still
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
([docs/nixos.md](docs/nixos.md#the-installer-with-the-machines-nix)).

```sh
containers/pod/install --host-nix btc
```

### The networks and their ports

Each network is a pod of its own, with its own image, volumes and ports
on the machine, so that all six can run at once:

| Network | Pod | The node's peers | The node's JSON-RPC (this machine only) | The store's HTTP API |
| --- | --- | --- | --- | --- |
| Bitcoin | `haskoin-btc` | 8333 | 127.0.0.1:8332 | 3000 |
| Bitcoin Cash | `haskoin-bch` | 8433 | 127.0.0.1:8432 | 3001 |
| Bitcoin testnet4 | `haskoin-btctest4` | 48333 | 127.0.0.1:48332 | 3002 |
| Bitcoin Cash testnet4 | `haskoin-bchtest4` | 28333 | 127.0.0.1:28332 | 3003 |
| Bitcoin regtest | `haskoin-btcreg` | 127.0.0.1:18444 | 127.0.0.1:18443 | 127.0.0.1:3004 |
| Bitcoin Cash regtest | `haskoin-bchreg` | 127.0.0.1:18544 | 127.0.0.1:18543 | 127.0.0.1:3005 |

A port without an address is published on every interface. Regtest is a
chain of your machine alone, so its pods publish all three ports on
`127.0.0.1` only. The names are the store's own names of the networks
(`--net`). The table of the installer, which Nix reads too for the
node's file, is [containers/pod/networks](containers/pod/networks).
Nothing else is published: Valkey and the node's ZeroMQ are reached from
inside the pod only. A node whose peer port differs from its network's
default listens on that port itself (`port=` in its file), since it
tells its peers where to reach it.

On regtest you mine the blocks when you like; a store waits for the
first one:

```sh
podman exec haskoin-btcreg-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data \
  generatetoaddress 101 mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
```

**A firewall.** The node's RPC is never reached from another machine,
firewall or not. The peer port and the store's port are reached from
everywhere unless something stops them, and what can differs between the
two ways:

- **For yourself**, the ports are held by pasta, a program of yours on
  the machine, so a firewall treats them as any port of the machine:
  with `ufw`, `sudo ufw allow 8333/tcp` lets peers in.
- **For the whole machine**, no program of the machine listens on them:
  Podman's network helper, netavark, adds rules to the kernel's firewall
  that forward each published port to the pod, and puts the pod's network
  in firewalld's zone `trusted` where firewalld runs. A firewall that
  filters only the machine's own ports may not see a forwarded one; this
  project has not tested, from another machine, which firewall stops what.
  To keep the store to this machine whatever the firewall, publish it on
  `127.0.0.1` in a drop-in of the pod (as in [A Unix socket](#a-unix-socket)).
  docs/containers.md, "The firewall of a system install", has what each
  system was seen to do.

### Logs and health

For yourself:

```sh
systemctl --user status haskoin-btc-pod haskoin-btc-node haskoin-btc-valkey haskoin-btc-store
journalctl --user -f -u haskoin-btc-store        # the store's log; -u haskoin-btc-node for the node
podman ps --pod                                  # the containers, and the node's health
curl -s http://localhost:3000/health | jq        # the store's checks (Health)
curl -s http://localhost:3000/block/best | jq
podman exec haskoin-btc-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data getblockchaininfo
```

For the whole machine, the pod and each of its containers are services
of the machine's systemd, and Podman is root's:

```sh
sudo systemctl status haskoin-btc haskoin-btc-node haskoin-btc-valkey haskoin-btc-store
sudo systemctl restart haskoin-btc               # the whole pod; stop and start alone too
sudo journalctl -f -u haskoin-btc-store          # the store's log; -u haskoin-btc-node for the node
sudo podman ps --pod
sudo podman exec haskoin-btc-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data getblockchaininfo
```

The image has no shell and no tools beside the three programs and their
clients (`bitcoin-cli`, `valkey-cli`): `podman exec` runs those, and
`podman volume inspect` names the folder of a volume on the machine, to
read its files there.

A pod starts at boot because its unit says so (`WantedBy=` in
`[Install]`). `systemctl enable` and `disable` refuse the services that
Quadlet, Podman's generator of units, writes ("transient or
generated"). To keep a pod from starting at boot, write a drop-in with
an empty `WantedBy=` (below), and `daemon-reload`:

```ini
# ~/.config/containers/systemd/haskoin-btc.pod.d/boot.conf
# (for the whole machine: /etc/containers/systemd/haskoin-btc.pod.d/boot.conf)
[Install]
WantedBy=
```

Remove the file and `daemon-reload` to have it start at boot again.

### For the whole machine: what differs

The units are written from the same templates in both ways; a few
lines differ. This is the way that Podman's manual,
`podman-systemd.unit(5)`, gives for services of the machine: units of
root in `/etc/containers/systemd/`, run by the machine's systemd, and
nothing between them and systemd.

- **Whose pods.** Root's Podman runs them; the programs inside run as
  the system user `haskoin-store`, whose ids the installer gives every
  container (Quadlet's `User=` and `Group=`, in the drop-in
  `/etc/containers/systemd/haskoin-btc-.container.d/user.conf`). There is
  no user namespace: the ids inside are those of the machine, so `ps`
  shows `haskoin-store`, and the files of the volumes are its own
  (Podman gives a volume to that user as it mounts it, the `U` of the
  units). No sub-ids and no lingering are needed.
- **The service.** `haskoin-btc.service` is the pod's own service, which
  Podman writes from `haskoin-btc.pod` (its `ServiceName=`); each
  container is a service of its own, `haskoin-btc-node` and the others,
  which stops with the pod. Stopping the pod waits for the node, which
  may take up to ten minutes to write its data. A container that stops
  is started again by its service five seconds later.
- **What runs as root:** the installer and the uninstaller, which you
  run with `sudo`, and Podman's own processes: Podman as it starts the
  pod, `conmon`, which watches each container, `catatonit`, the pod's
  first process, and the network helpers. The node, Valkey and the
  store run as `haskoin-store`. The image is built in your own rootless
  Podman, not root's, so that Nix's builder, which needs loosened
  settings of its container, never runs as root.
- **The network.** The pod is on Podman's bridge, `podman`, not pasta.
  The node's RPC, published on `127.0.0.1`, arrives from the bridge's
  gateway, which the node lets in (`-rpcallowip=10.88.0.1`); the cookie
  is still needed.
- **The logs.** In the machine's journal, by service: `sudo journalctl
  -u haskoin-btc-store`.

### Your own Valkey or Redis

Valkey is the one part of the pod that can be left out: no other unit
requires it, and the same image serves with it or without it, so the
change needs no build. To use a Redis or a Valkey that you run yourself
(the examples are for yourself; for the machine, `sudo systemctl` in
place of `systemctl --user`, the folder `/etc/containers/systemd/`, and
`haskoin-btc` in place of `haskoin-btc-pod`):

1. Leave out the pod's Valkey (`systemctl --user unmask` brings it back):

   ```sh
   systemctl --user mask haskoin-btc-valkey.service
   ```

2. Give the store its address, in a drop-in, the one file of settings
   that is yours and not Nix's:

   ```ini
   # ~/.config/containers/systemd/haskoin-btc-store.container.d/redis.conf
   [Container]
   Environment=REDIS_URL=redis://redis.example.com:6379
   ```

   A password in that address is better kept out of the unit, in a file
   that only you can read, named by `EnvironmentFile=` in its place.
3. `systemctl --user daemon-reload`, and
   `systemctl --user restart haskoin-btc-pod.service`.

A Valkey or Redis on this same machine, which listens on its loopback
only as distributions install it, is not reachable from the pod by
itself: the pod's `127.0.0.1` is its own. Forward the pod's port 6379 to
it, in a drop-in of the pod, in place of step 2; the store then finds it
where it looks by default, with no setting:

```ini
# ~/.config/containers/systemd/haskoin-btc.pod.d/redis.conf
[Pod]
Network=
Network=pasta:--host-lo-to-ns-lo,-T,6379
```

pasta is the network of rootless Podman, and `-T 6379` makes it forward
port 6379 of the pod's loopback to the same port of the machine's. The
empty `Network=` clears the pod's own line, so the second line repeats
its option (`--host-lo-to-ns-lo`, which lets the published JSON-RPC port
reach the node). For a Redis on another port of the machine,
`-T,6379:6380` forwards the pod's 6379 to the machine's 6380. For the
whole machine there is no pasta: the pod reaches the machine at the
bridge's gateway, `10.88.0.1`, where the Redis must listen too, and step
2 names it (`REDIS_URL=redis://10.88.0.1:6379`; not tested).

Drop-ins are yours: a new install never touches them, and the
uninstaller removes them only with `--data`.

### A Unix socket

The store can serve its API on a Unix socket in a folder of the machine
rather than on a port: two drop-ins, one for the store's `--socket`
option ([Unix sockets](#unix-sockets)) and a folder that systemd makes
for the service, one to publish only the node's ports:

```ini
# ~/.config/containers/systemd/haskoin-btc-store.container.d/socket.conf
[Container]
Environment=SOCKET=/run/haskoin-store/api.sock
Volume=%t/haskoin-btc:/run/haskoin-store:z

[Service]
RuntimeDirectory=haskoin-btc
```

```ini
# ~/.config/containers/systemd/haskoin-btc.pod.d/socket.conf
[Pod]
PublishPort=
PublishPort=8333:8333
PublishPort=127.0.0.1:8332:8332
```

The empty `PublishPort=` clears the pod's list of ports, so the second
file publishes the node's two ports again and no longer the store's. On
another network, list that network's two ports (the table above, with
the node's own RPC port inside the pod, as in its `.pod` unit). The `z`
of the volume gives the folder the SELinux label of a container's
files, without which a machine where SELinux is on, such as Fedora,
keeps the store from making the socket. After `daemon-reload` and a
restart of the pod, the socket is
`/run/user/$(id -u)/haskoin-btc/api.sock`, owned by you:

```sh
curl --unix-socket "/run/user/$(id -u)/haskoin-btc/api.sock" http://localhost/health
```

For the whole machine the drop-ins go in `/etc/containers/systemd/`,
the volume's line ends in `:z,U` (so that the folder, which systemd makes
for root, is given to `haskoin-store`), and the socket is
`/run/haskoin-btc/api.sock`, owned by `haskoin-store`: `sudo curl
--unix-socket /run/haskoin-btc/api.sock http://localhost/health`. The
NixOS module's `socket` option does the same. A proxy that runs as
another user is better served by the store's port on `127.0.0.1`.

### What the pod's node has on, and off

The node in the pod has on what the store needs, and what a plain full
node of the network has, and nothing more. Each option is in its
configuration file, `/etc/haskoin/bitcoin.conf` in the image, which Nix
writes from [nix/settings.nix](nix/settings.nix). Each is named even
where the node's default is the same, so that a new default of a new
node changes nothing. To read the file of a running pod:

```sh
podman cp haskoin-btc-node:/etc/haskoin/bitcoin.conf - | tar -xO
```

- **On, for the store:** the RPC, behind its cookie, on the pod's
  loopback; the ZeroMQ messages that the store reads (Bitcoin Core:
  `hashblock`, `sequence`; Bitcoin Cash Node: `hashblock`, `hashtx`,
  `hashds`), on the pod's loopback; the index of coin statistics
  (`coinstatsindex`), for the bootstrap; the whole chain, with its block
  and undo files (no pruning); on Bitcoin Cash Node, its proofs of
  double spends (`doublespendproof`).
- **On, as any full node:** peers on the published port, in and out,
  with the node's usual seeds, transport and numbers of connections; the
  mempool; relaying transactions and blocks, and serving blocks.
- **Off:** the wallet (compiled in, since the tests of the store use it,
  but turned off by the file); the REST interface, which the store does
  not use; Tor, I2P and CJDNS (the onion service, and with it the probe
  of Tor's control port that Bitcoin Core makes every few seconds); the
  mapping of the port on your router (NAT-PMP, PCP, UPnP), which would
  open a port of your network without asking: the firewall and the
  router are yours to open; the indexes that the store does not read
  (transactions, block filters, and on Bitcoin Core spenders); Bloom
  filters and block filters served to peers, which only light wallets
  ask for.

The node reads that file alone: a `bitcoin.conf` in its data folder
would stop Bitcoin Core, which refuses a file there that it is told to
ignore. An option of your own goes on the node's command line, in a
drop-in, after the two that the unit gives (below).

### The node's RPC, from this machine

The simplest is the node's own client, in its container (with `sudo
podman` for the whole machine):

```sh
podman exec haskoin-btc-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data getblockchaininfo
```

A script of yours can call the published port with the cookie: it is
`.cookie` in the folder of the volume `haskoin-btc-node`
(`regtest/.cookie` and the like on a test network), readable by you
alone in your pods:

```sh
data=$(podman volume inspect haskoin-btc-node --format '{{.Mountpoint}}')
curl --user "$(cat "$data/.cookie")" \
  --data-binary '{"jsonrpc":"1.0","id":1,"method":"getblockcount","params":[]}' http://127.0.0.1:8332/
```

To call it with a user and a password of your own, give the node an
`rpcauth` option, made by `rpcauth.py` of Bitcoin Core's source
(`share/rpcauth/`), in a drop-in that repeats the node's command line
and adds it:

```ini
# ~/.config/containers/systemd/haskoin-btc-node.container.d/rpcauth.conf
[Container]
Exec=bitcoind -conf=/etc/haskoin/bitcoin.conf -datadir=/data -rpcauth=alice:…
```

then `systemctl --user daemon-reload` and `systemctl --user restart
haskoin-btc-node.service`. The store goes on using the cookie, which
the node still writes. Bitcoin Cash Node takes the same option.

### Where the data is

| Volume | What it holds | If you delete it |
| --- | --- | --- |
| `haskoin-btc-node` | The node's data folder: its block and undo files, the index of its blocks, its coins, its index of coin statistics, its cookie | The node downloads and checks the whole chain again, and the store's database, which names places in those files, must be built again too |
| `haskoin-btc-store` | The store's database (RocksDB), and the temporary files of a bootstrap while one runs | The store builds its database again from the node's files: hours on Bitcoin, about one on Bitcoin Cash |
| `haskoin-nix` | Nix's store: every package that the builds downloaded or compiled, of every release installed, for the next build | The next install compiles everything again |

Each network has its two volumes, named after its pod; `haskoin-nix`
serves them all (it is the volume of `nix/run` too, for those who work
on the store). They are folders under the folder of the first table
(`podman volume inspect` names it), owned by you in your pods, and by
`haskoin-store` in the machine's: the programs run as the user whose pod
it is. For the whole machine, `haskoin-nix` is the volume of the person
who ran the install, in that person's own Podman.

`haskoin-nix` grows by a store and its libraries with each release that
you install (about 1 GB when the libraries change), and is never
cleaned by itself. Nix's garbage collector, run in its container,
removes what the installed images do not need (the installer keeps a
link to each in `/nix/var/haskoin-pod/`), at the cost of a longer next
build:

```sh
podman run --rm -v haskoin-nix:/nix docker.io/nixos/nix nix-collect-garbage
```

Valkey has no volume, on purpose. It holds the tip of the store's fleet,
the mirror of the node's mempool and the cache of extended public keys,
and a store rebuilds all of it when Valkey starts empty: the tip from
its database, the mempool from the node, the cache as requests ask. A
Valkey that came back from a snapshot of an older state would be worse
than an empty one: it could make the store answer from behind what it
already showed ([docs/one-fleet.md](docs/one-fleet.md)).

### Upgrading

A [pod package](#the-pod-package-debian-ubuntu-fedora) is upgraded by
the package manager, with the rest of the system; what follows is for a
pod from a checkout. Nothing upgrades it by itself. To upgrade, you run
the installer again from a newer release. Nix builds that release's images: the store, and
the node and Valkey that it pins, with their files. Only what changed is
built again; the rest comes from Nix's store, the volume `haskoin-nix`.
The store and the node move together: the node is always the version
that the store's release pins, built from its source.

The steps, for a new release:

1. Read the release's notes in [CHANGELOG.md](CHANGELOG.md). They say if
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
4. Check that the stores are healthy again ([Logs and health](#logs-and-health)).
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

### Uninstalling

A pod package is removed by the package manager ([The pod
package](#the-pod-package-debian-ubuntu-fedora)). A pod from a checkout:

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

## Tutorial: following a wallet

This walks through what a wallet back end typically does with the API, on a
store that is already running on `localhost:3000`.

### 1. Wait for the store to be ready

```sh
curl -s -o /dev/null -w '%{http_code}\n' localhost:3000/health
```

`200` means the index is caught up with its node. While it syncs you get
`503`, and the body says which check fails.

### 2. Get the balance of a wallet

Most wallets are an extended public key. Ask for its summary, and say which
kind of addresses it derives (`legacy`, the default, `compat` for nested
SegWit, `segwit` for native SegWit, `taproot` for the Taproot addresses of
BIP 86, one key each, as Bitcoin Core's descriptor `tr(KEY)` gives them):

```sh
curl -s 'localhost:3000/xpub/xpub6C...?derive=segwit' | jq
```

The answer has confirmed and unconfirmed balances, and the index of the last
used receiving and change address, so the wallet knows where to derive the
next address.

If you get `derive` wrong, the store says so: a wallet with no transactions
of the kind you asked for, but some of another kind, gets a 400 whose message
names the right one, instead of an empty wallet that looks like a zero
balance.

On Bitcoin Cash, which has no SegWit, `derive` does nothing: every value
gives the legacy addresses of the key, as if the parameter were not there.

The store derives each address two levels below the key, chain then index,
and BIP 32 stops at depth 255. A key at depth 254 or 255 has no addresses,
so a request for one gets a 400 that says so, and so does an `/events`
filter that names one.

### 3. List its transactions, page by page

```sh
curl 'localhost:3000/xpub/xpub6C.../transactions?derive=segwit&limit=50'
```

Results are newest first, unconfirmed ones on top. To get the next page, start
from the last transaction you received instead of using an offset:

```sh
curl 'localhost:3000/xpub/xpub6C.../transactions?derive=segwit&limit=50&offset=1&height=<last txid>'
```

`offset=1` skips the transaction you already have. Paging by starting point
stays fast however deep you go, and does not shift when new transactions
arrive.

### 4. Find spendable outputs

```sh
curl 'localhost:3000/xpub/xpub6C.../unspent?derive=segwit'
```

Each output comes with its derivation path, so the wallet knows which key signs
it.

### 5. Broadcast a payment

```sh
curl -X POST --data-binary @tx.hex localhost:3000/transactions
```

The body is the signed transaction in hex. The store gives it to its node
(`sendrawtransaction`), and answers 202 with the transaction id once the
node took it. The node relays it to the network, and says over ZeroMQ
that it took it: then the wallet's history shows it.

A transaction that the node refuses is answered 400 with the node's
reason. Posting the same transaction again is safe: it goes to the node
again, which gets a payment that the node forgot back into its mempool.
[Publishing](#publishing) has the rest.

### 6. Stay up to date without polling

```sh
curl -N localhost:3000/events
```

Each line is a new block or a mempool change. A wallet back end keeps this open
and refreshes the affected wallets when an event arrives, instead of asking
every few seconds.

After a lost connection, come back with the hash of the last event you
heard, and the stream starts with what came after it:

```sh
curl -N "localhost:3000/events?after=9a5c…"
```

The server keeps its last 10,000 events. It answers 404 when it no longer
has the one you name: read your wallets again, and listen without `after`.

A block whose parent is not the last block you heard is a
reorganisation: the node replaced its newest blocks. What spent from the
transactions of the abandoned blocks leaves the pool, and the keeper puts
back what the node takes back into its mempool
([docs/fleet-mempool.md](docs/fleet-mempool.md#when-the-tip-moves)).
Read `/mempool` again, and the wallets that the abandoned blocks touched.

Over a WebSocket at the same path, a client can ask for only the
transactions it cares about. It sends one or more of these, as text:

```json
{"type":"watch","addresses":["bc1q…","1A1z…"]}
{"type":"watch","xpub":"xpub6C…","derive":"segwit"}
{"type":"filterload","filter":"b50f","functions":11,"tweak":0,"flags":0}
```

From then on it hears of a transaction only when it touches one of the
addresses, an address of the key, or matches the Bloom filter (BIP 37, as
SPV wallets use, matched as the node of the network matches it). Blocks are always sent. A key is followed as a wallet
uses it: the gap of unused addresses moves on as payments come. For a key
with several types of address, send one message for each type.

A client that connects and then sends its messages gets every transaction
until the first message is read. To start with a choice, put it in the URL,
of the WebSocket or of the HTTP stream:

```sh
curl -N "localhost:3000/events?quiet=true"                  # blocks only
curl -N "localhost:3000/events?addresses=bc1q…,1A1z…"
curl -N "localhost:3000/events?xpub=xpub6C…&derive=legacy,segwit"
```

`quiet=true` sends blocks alone until the client watches something; a
WebSocket client with a long list connects with it and sends the list in
messages. The API reference (`/` of a server, [API](#api)) has every
message and parameter.

A stream stays open however long it has nothing to tell. The server
pings a WebSocket every 30 seconds, and closes it only when a ping has
had no answer for a minute: a client that answers pings, as WebSocket
libraries do, is not cut off for being quiet.

### 7. Make big wallets fast

Wallets are answered from the fleet's cache in Redis, which follows every
block and the shared mempool.

- **Every xpub is cached** on its first query. The query waits while one
  store of the fleet reads the wallet, ten seconds at most.
  If the wallet is not expected that soon, or the wait runs out, the store
  answers 429 with `Retry-After`, the same on every store: ask again then.
- **The cache keeps the costly ones longest**, up to 10,000 entries and
  `--redis-max-xpub-mb` of the memory of Redis. The cache cannot be turned
  off; that option sets only its bound of memory, at least 1. A wallet
  whose entry alone would take more than the whole cache is not cached:
  its queries are answered 400 (`user-error`), with a message that names
  the setting. The refusal is remembered, so later queries get the 400
  at once, until the cache is emptied, the xpub is deleted from it, or the
  setting is raised. `nocache` is accepted and ignored: an
  answer from the cache is always exact.

`docs/xpub-indexing.md` has the details.

## Configuration

Every option has an environment variable that sets its default, which is handy
in containers. Booleans in variables accept `true`/`false`, `yes`/`no`,
`on`/`off` and `1`/`0`. An empty variable counts as unset; one that does
not parse stops the store at its start, with its name and its value (the
value is left out for `NODE_RPC` and `REDIS_URL`, which can hold a
password). `haskoin-store --help` shows the current
values.

What has no option here is fixed, by a constant of the module that uses
it. A builder who wants another value changes the constant and builds the
store again. Store 2 had an option for 29 of them; the CHANGELOG
(3.0.0, Removed) lists them with their values. Where they are:

- **RocksDB:** `Haskoin.Store.Database.Reader`: 256 MiB of memtables
  (`writeBufferBytes`), 1 GiB of write-ahead log (`maxWalBytes`), every
  table file open (`maxOpenFiles`), Bloom filters on what is read by key;
  and `defaultBackgroundJobs` of `Haskoin.Store.Database.Stalls`, one
  background job a core, 2 to 16 ([RocksDB](#rocksdb)).
- **The cache of xpubs:** `defaultSettings` of `Haskoin.Store.XPub.Indexer`:
  one thread a core, a wait of 10 seconds for a request, a horizon of 30
  seconds past which no job is queued, a queue of 1,000; `xpubGapInit` of
  `Haskoin.Store.Database.Reader`, 20 addresses looked at for an xpub with
  no transactions; `maxCachedXPubs` of `Haskoin.Store.Manager.Fleet`,
  10,000 entries.
- **The web server:** `Haskoin.Store.Web.State`: 200,000 items in a list
  (`maxListItems`), 5,000 full transactions or items named in a list
  (`maxFullListItems`), an `offset` of 50,000 at most (`maxListOffset`),
  100 items when no `limit` is given (`defaultListItems`).
  `Haskoin.Store.Web`: the admission control's minimum of two long requests
  a core (`minRequestsPerCore`), target of 25 ms (`targetDelay`), line of
  64 (`requestQueue`) and wait of a second (`requestWait`)
  ([Overload](#overload)), and a warning in the log for a request of 5
  seconds (`slowRequest`). `tickerRefresh` of `Haskoin.Store.Web.Binfo`,
  prices every 90 seconds. `socketMode` of `Haskoin.Store.Web.Listen`,
  `0660`.
- **Health:** `laggingBlocks` of `Haskoin.Store.Web.Config`, 3 blocks;
  `maxPendingTxs` of `Haskoin.Store.Web.Health`, 10,000 transactions.
- **StatsD:** `app/Main.hs`: the prefix `haskoin_store`, single samples
  sent, no aggregates ([StatsD](#statsd)).

### Network and node

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `-n`, `--net` | `NET` | the node's | Network: `btc`, `bch`, the testnets `btctest4`, `bchtest4`, `bchtest3` and `btctest` (Bitcoin testnet3, deprecated), or regtest `btcreg`, `bchreg`. Without it, the network of the node that the store follows, as the node says ([Running](#running)). Until 3.0.0 the default was `bch` |
| `-d`, `--dir` | `DIR` | `~/.haskoin-store` | Data directory: a folder of each network in it |
| `--replace-old-database` | `REPLACE_OLD_DATABASE` | off | Delete a database of an older version, which no migration converts, and build it again from the node's files, which takes as long as a first start. Without it, the store refuses such a database and stops. A database of a newer version is refused either way ([A database of another version](#a-database-of-another-version)) |
| `--node-rpc` | `NODE_RPC` | the user's node | JSON-RPC URL of the node to follow, such as `http://user:password@127.0.0.1:8332/`. The store takes the node's best chain and its mempool over it, unchecked, publishes transactions through it, and asks it where it publishes over ZeroMQ ([The node](#the-node), [docs/node.md](docs/node.md)). Without it, the node that `bitcoin-cli` would reach; when nothing runs there, the store does not start |
| `--node-rpc-socket` | `NODE_RPC_SOCKET` | none | Unix socket to send the requests of `--node-rpc` through, in place of the host and port of its URL; the URL still gives the user and password. Neither node listens on one itself: it is something that joins it to the node, such as socat, which must have room for connections waiting to be taken (socat's `backlog=64`; its default of 5 is too few for the store's calls at once) |
| `--node-blocks` | `NODE_BLOCKS` | the node's own | The `blocks` folder of the node, which the store reads in place, keeping no block files of its own ([Shared block files](#shared-block-files)). Without it, the folder of the configuration of the node found, or, for `--node-rpc`, the folder beside the log that the node's `getrpcinfo` names. The store refuses to start if it cannot find or read the node's files, naming the folder that it tried |

### Web server and limits

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--host` / `--port` | `HOST` / `PORT` | `*` / `3000` | Address the API listens on |
| `--socket` | `SOCKET` | none | Listen on a Unix socket at this path instead of `--host` and `--port`, with the permissions `0660` ([Unix sockets](#unix-sockets)) |
| `--noweb` | `NO_WEB` | off | Index only, no API |
| `--tls-cert` / `--tls-key` | `TLS_CERT` / `TLS_KEY` | none | Serve HTTPS with this certificate chain and private key, both files in PEM |
| `--no-blockchain-info` | `NO_BLOCKCHAIN_INFO` | off | Disable the `/blockchain/` endpoints and price lookups |
| `--max-requests` | `MAX_REQUESTS` | 16 a core | Most long requests (lists, whole blocks, xpubs) answered at once, the ceiling of a limit that adapts; see [Overload](#overload) (0 = no limit) |
| `--xpub-gap` | `XPUB_GAP` | `32` | Unused addresses kept after the last used one of each chain of an xpub; payments further away are not seen |
| `--ticker-url` | `TICKER_URL` | Blockchain.info ticker | Source of current prices |
| `--price-history-url` | `PRICE_HISTORY_URL` | Blockchain.info price index | Source of historical prices |

### Redis: the fleet

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--redis-url` | `REDIS_URL` | the Redis on port 6379 | Redis of the fleet, which every store needs: its tip, mempool and xpub cache; `redis://:PASSWORD@HOST:6379` for one with a password, `unix:PATH` for a Redis on a Unix socket. Without it, the Redis that answers on port 6379 of this machine; anything else there is an error; and when nothing listens there, the store does not start ([docs/containers.md](docs/containers.md#which-redis-the-users-or-the-machines)) |
| `--redis-max-xpub-mb` | `REDIS_MAX_XPUB_MB` | `2048` | Memory of Redis that the xpub cache may take, in megabytes, at least 1, as the store estimates it; evicted past it, by cost to index again and by use, as past its 10,000 entries |

Redis is how stores agree, and every store is a member of a fleet, even a
fleet of one. Every key starts with `hs3:<network>:`. A Redis that may
evict keys with no expiry (`maxmemory-policy` `allkeys-lru`,
`allkeys-lfu`, `allkeys-random`) is refused at the store's start,
whatever its `maxmemory` is now: the store's keys have none, and would be
dropped in silence. `noeviction`, the default, and the `volatile-`
policies are taken. The store reads the policy with `INFO memory`, which
an ACL user needs (`+info`, or the category `@dangerous` that holds it).
**Give Redis room.** A Redis that reaches its `maxmemory` refuses the
store's writes, and every store stops, saying so, until someone raises
`maxmemory`, lowers `--redis-max-xpub-mb`, or deletes the xpub cache
(`hs3:<network>:fx:*` and `hs3:<network>:areas:fx:`); nothing is left half
written ([docs/fleet-mempool.md](docs/fleet-mempool.md), "Weak points").
Set `maxmemory` to the sum of:

- **the pool**, which follows the node's mempool, and so is bounded by the
  node's own limit (`maxmempool`, 300 MB by default): about 300 MB of
  Redis for each 100,000 transactions, measured on regtest;
- **the xpub cache**, `--redis-max-xpub-mb` (2,048 MB by default), which
  the store keeps by evicting entries, by its estimate of what they take
  ([docs/xpub-indexing.md](docs/xpub-indexing.md), "How much memory");
- **a margin** for the rest of the fleet (the tip, the leases, the stream
  of events, the double-spend proofs) and for what Redis needs to work,
  say a tenth.

What the stores of a fleet share, and how one of them, the keeper, keeps
the pool, is in [How it works](#how-it-works) and the pages it points
to. What an operator needs of it:

- **Redis is a hard dependency.** A store that loses its connection to
  Redis stops, with a message that names Redis, and whatever runs it
  (systemd, Kubernetes) starts it again. Nothing keeps a store running
  without Redis. A store that starts with an empty Redis works: the first
  store of a fleet sets the tip, the keeper fills the pool from its node,
  and xpub entries are built as requests ask for them.
- **A Redis that lost its data, or was restored from an older copy,** can
  make the stores answer from an older state than they already showed,
  and they cannot tell
  ([docs/one-fleet.md](docs/one-fleet.md#the-fleet-only-moves-forward)).
- **The node is the only memory of the mempool.** A node that crashed
  loses its mempool (both nodes write `mempool.dat` only when they stop
  cleanly), and the pool loses it too.
- **`/events` is the same stream on every store**, written to Redis with
  each change of the pool and each move of the tip.

### Health check

`/health` answers a list of checks, each of a type
([Health](#health) has the format and examples). A store is healthy, and
answers 200, when no check fails; a check that is degraded leaves it
healthy, and says that someone should look, as does `degraded` at the
root of the answer. Redis is not checked: a store
that loses Redis stops.

| Type | What it looks at | Fails | Degraded |
| --- | --- | --- | --- |
| `service` | What the store is: its version, its network, the time of the answer | never | never |
| `node` | How the store stands with its node | its RPC does not answer, its ZeroMQ messages do not arrive, it is in its initial block download, or the store stopped following it | never |
| `blocks` | Whether the database has the node's blocks, and whether the node's best block is recent | more than 3 blocks behind, the node's best block not known yet, or older than the limit of the chain (4 hours on Bitcoin, 8 on Bitcoin Cash, 90 minutes on Bitcoin Cash after its switch to one-minute blocks) or than `--block-timeout` | never |
| `database` | Whether RocksDB takes writes | writes stopped, or not known | writes delayed, or background errors |
| `mempool` | How the shared mempool stands with the node's | never | no transaction and no block for `--tx-timeout`, or more than 10,000 asked of the node and not taken in |
| `fleet` | How the store stands with its fleet | its node is on another chain than the block that the keeper holds next, or two blocks or more behind it | never |
| `prices` | The price service of the Blockchain.info endpoints | never | its last request to the ticker or the history failed |
| `preparation` | What a store that is not ready yet is doing | always | never |

The checks of the mempool and the prices never fail: a store at the head
of the chain answers every request rightly from what it has, and a price
service that does not answer leaves the prices of its answers stale or
missing, nothing more. A store run with `--no-blockchain-info` asks for no
price, and has no check `prices`. The check `preparation` is the only
check but `service` of a store that is not ready yet
([Running](#running), the empty database); a store that is ready has
none.

The `data` of each check holds what it found, with these fields. A later
version may add fields: a client ignores those that it does not know.

**`node`** (`NodeHealth` of `Haskoin.Store.Data`, in haskoin-core, which
the store fills in `followHealth` of `Haskoin.Store.Manager.Node`):

| Field | What it says |
| --- | --- |
| `rpc` | The node answers its JSON-RPC: its last call answered. Fails the check when false |
| `zmq` | The store's subscription to the node's ZeroMQ messages is connected, and nothing else. Fails the check when false. A gap in the messages leaves it `true`: the store then reads the node's mempool again, which `dirty` of `mempool` shows while it lasts, and asks the node for its best block again, which `blocks` shows until the blocks are in |
| `synced` | The node is out of its initial block download, as it last said. Fails the check when false |
| `following` | The store follows the node's chain: its follower has not stopped. Fails the check when false |
| `stop` | Why the follower stopped, in its own words, one sentence, when `following` is `false`; `null` otherwise. The `text` and the log say it too |
| `reorganising` | The store is taking a reorganisation of the node's chain in: requests go on meanwhile, from the fleet tip ([How it works](#how-it-works)). Decides nothing |

Each request of `/health` makes the store ask the node how it stands
(`getblockchaininfo`), and is answered at once from what the store knew
before: the answer of a request shows in the next one. The checks that
the store runs by itself, as it starts and when something they depend on
changes, ask the node nothing.

**`blocks`:** `headers`, the height of the node's best header (`null`
until the store has heard it since it started); `blocks`, the height of
the best block of the database, or, while the store walks over a
reorganisation, that of the block it walked from until its database is
higher again; `lag`, how many blocks the store is behind (`null` with
`headers`); `max-lag`, the most allowed
(3, `laggingBlocks`); `age`, the seconds since the best header came
([Health](#health) says from when); and `max-age`, the most allowed: the
limit of the chain, or `--block-timeout` if it was given ([Health](#health)
says what the limit is and why).

**`database`:** what RocksDB said at its last reading, every five
seconds ([Health](#health)).

**`mempool`** says how the pool stands with the mempool of the keeper's
node, as the keeper reports it to the whole fleet
([docs/mempool-mirror.md](docs/mempool-mirror.md)):

| Field | What it says |
| --- | --- |
| `synced` | Whether the pool holds the node's mempool as the keeper last read it: everything that the reading named is taken in, and the keeper has missed nothing since. What the node takes after the reading is on its way, and does not make it `false`: a busy node never stops taking transactions. `true` or `false`, never unknown |
| `primed` | Whether the pool has been synced at least once since the store started, as a pump is primed once it was first filled. A store whose pool started again is primed and not synced |
| `dirty` | Whether the keeper may have missed some, and is about to read the node's mempool again |
| `known`, `held` | How many transactions are on their way to the pool, and how many of them the keeper holds |
| `pending`, `max-pending` | How many of the node's transactions this store asked for and has not taken in yet, and the most before the check is degraded (10,000, `maxPendingTxs`) |
| `age`, `max-age` | Seconds since the newest transaction of the pool or the best header came, whichever is newer, and the most before the check is degraded (`--tx-timeout`) |

To give a new store traffic only once its mempool is as full as it can
be, wait for `synced` to be `true`: a store whose pool is not synced is
healthy, and its check `mempool` passes.

**`fleet`:** `rebuilding`, whether the shared mempool fills again from the
keeper's node, after it was emptied or another store took the keeping,
until the keeper's mirror is in sync: answers show part of the mempool
meanwhile, and the check is degraded and passes; `keeper`, whether this store
keeps the pool of the fleet: it writes the shared mempool and moves the
fleet tip ([docs/fleet-mempool.md](docs/fleet-mempool.md)); and two that
fail the check, each true when it is wrong. `conflict`: the store's node
follows another chain than the block that the keeper holds next, with at
least as much work. `behind`: the store's newest block is two blocks or
more below that block, a catch-up rather than one import. Each store takes the work of a block
from its own node (`getblockheader`, its `chainwork`), and never works it
out itself. A store that fails either does not answer for its fleet, so
that a balancer sends its requests elsewhere; it goes on following its
node and voting ([docs/one-fleet.md](docs/one-fleet.md), "Health").

**`prices`:** `ticker`, the latest prices asked on a period, and
`history`, the past prices asked when a request needs them. Each has
`asked`, false until the store has asked since it started, and then `up`,
whether the last request succeeded, and `success-age`, the seconds since
the last success (`null` for none).

**`service`:** `version`, `net` (the name of the network: `btc`, `bch`,
`btctest`...) and `time`, when the store answered, in ISO 8601 and UTC.

**`preparation`:** `phase` (`starting`, `asking`, `waiting-for-node`,
`waiting-for-download`, `waiting-for-index` or `bootstrap`), `rpc` and
`synced` as in `node`, then `headers` and `blocks`, the heights
of the node's best header and best block at its last answer, `index`, the
height of its index of coin statistics while the store waits for it,
`step`, the step of the bootstrap, `problem`, why the node does not
answer, and `rebuild`, why the database is built again; each of these
`null` when there is none.

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--block-timeout` | `BLOCK_TIMEOUT` | none: the limit of the chain, 14400 (4 hours) on Bitcoin, 28800 (8 hours) on Bitcoin Cash, 5400 (90 minutes) on Bitcoin Cash after its switch to one-minute blocks | Most seconds since the node's best block was made, or since the store heard of it if that is earlier, whatever the chain; given, it replaces the limit of the chain ([Health](#health)) |
| `--tx-timeout` | `TX_TIMEOUT` | `1800` | Most seconds since the newest transaction or the best block, past which the check `mempool` is degraded |

### Metrics and logging

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--statsd-host` / `--statsd-port` | `STATSD_HOST` / `STATSD_PORT` | none / `8125` | StatsD server; metrics are sent exactly when a host is given |
| `--access-log` | `ACCESS_LOG` | off | Log every request, with the address of the client and the time it took |
| `--debug` | `DEBUG` | off | Verbose logging |

### RocksDB

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--block-cache-mb` | `BLOCK_CACHE_MB` | `1024` | Shared block cache for data blocks; indexes and filters stay in memory outside it (0 = RocksDB default) |

Memory used by RocksDB is roughly the block cache plus the memtables, on top of
the Haskell heap. `/dbstats` shows where it goes (`total.memory-bytes`).

Every table file stays open by default, and keeps its index and its
filter in memory while it is open.

- **Why all files open:** a lookup in a file that is not open opens it
  first, which reads its footer and properties again. A store of Bitcoin
  Cash with 8,357 files and the old limit of 2,000 opened some 70,000 files
  to send one block of 166,739 transactions. An open file costs a file
  descriptor and a few kilobytes. The store raises its limit of open
  files to the most that the system allows at its start, and the reader
  of the node's files keeps each block and undo file of the node open too
  once it has read a record there. So the hard limit of the process
  (`LimitNOFILE` in systemd, `ulimit -Hn`) must be above the number of
  table files (about one for each 64 MiB of database, and
  `total.table-files` of `/dbstats`) plus the node's block and undo files
  (about 11,000 on mainnet). A store whose limit cannot hold its open
  files, the node's, and 4 for each processor and 64 more for its other work refuses to
  start, and says the limit and what it needs.
- **Indexes and filters stay in memory**, with their open files and
  outside the block cache, so that data blocks cannot push them out: when
  they were in the cache and a busy store evicted them, nearly every
  lookup read megabytes back, 0.8 ms of processor time each and 18 seconds
  to import a block of Bitcoin. They come to about 0.9% of the database:
  16 GB for Bitcoin (a database of 1.7 TB) and 4 GB for Bitcoin Cash
  (461 GB) on api.haskoin.com, on Thu 19 Nov 2026 (`/dbstats`,
  `total.table-reader-bytes`). Keep all files open
  (above) so that they are read once, when the store starts, which takes
  longer on a large database. The block cache (`--block-cache-mb`) holds
  data blocks only.

RocksDB flushes and compacts in the background. The store gives it one
thread a core, at least 2 and at most 16, a quarter of them for flushes
and the rest for compactions (`defaultBackgroundJobs`, a constant: no
option sets another number).

- **Why not RocksDB's two:** a fresh sync writes faster than one
  compaction thread keeps up with. RocksDB then delays writes once 64 GiB
  of compaction is pending in a column family, and stops them at 256 GiB.
  A sync of Bitcoin Cash on 24 cores froze at height 436,814 that way, with
  209 GB pending, and moved again at once with 12 jobs. The store logs
  when RocksDB delays or stops writes, and `/health` reports it (see
  [Health](#health)).
- **Why not more than 16:** past that the disk is the limit, and more
  threads only make reads wait longer for it. On a store of Bitcoin on a
  SATA SSD, the one compaction thread was on a core a third of the time
  and waiting for the disk the rest.
- **Subcompactions** would let one large compaction use several threads,
  but `rocksdb-haskell-jprupp` 2.8.0 cannot set `max_subcompactions`, so
  each compaction has one thread.

Bloom filters are on by default. They let RocksDB skip the table files that
cannot have a key, which is most of what a lookup of a transaction, an
output or a balance would otherwise read.

- **What has them:** the data that is read by key: transactions, spenders,
  unspent outputs, blocks and balances. The two indices by
  address, which are scanned, do not.
- **What they cost:** about 1.25 bytes for each key, held in memory with
  the indexes, outside the block cache (above). On a chain with billions
  of keys that is gigabytes: plan memory for it. They cannot be turned
  off: 3.0.0 refuses `--bloom` and `--no-bloom` of 2.2.0 as unknown
  options.

## API

Full reference: served by every server about itself (below), generated
from the endpoint values of haskoin-core that the server's routes and the
Haskell client are made of. It explains the conventions of the API
(amounts, ordering, paging, formats, errors, unconfirmed transactions and
reorganisations) and the reasons for them, as well as every endpoint.

```sh
curl localhost:3000/address/bc1q…/balance
curl localhost:3000/xpub/xpub6C…/balances
curl localhost:3000/transaction/<txid>
curl -N localhost:3000/events              # stream of new blocks and txs
```

- The root of the server, `/`, is the reference of its API as a page that
  can try requests, and `/swagger.yaml` the OpenAPI file behind it, as
  YAML; `/openapi.json` is the same file as JSON. The file names one
  server, `./`, so requests tried from the page go to the server that
  served it, also behind a proxy that mounts it under a path such as
  `/btc/`. The reference always matches the version that is running, and
  the limits that it was started with. Its examples are values of the
  network served (the genesis block, height 0, its transaction, an address
  and an extended key written for the network), so that "Try it out" and
  "Execute", with nothing typed, succeed; a required parameter that no
  value serves on every network, such as a token category, is left blank
  for the reader to fill.
- Answers are JSON, without spaces. Pipe them through `jq` to read them
  indented.
- Lists are paged with `limit` and `offset`, newest first. `height` begins
  a page at a transaction hash, a block hash, a block height or a Unix time
  instead.
- What one request can make the server do is bounded. A `limit` above
  200,000 (5,000 for full transactions) is cut down to it, and so is
  `limit=0`, on `/mempool` too: the pool has no `height` to page from, so
  paging reaches its first 250,000 transactions, a page of 200,000 past
  the largest `offset`, 50,000. An `offset` above 50,000 is refused with
  400. So is a request that names more than 5,000 items in
  one list: `addresses`, `txids`, `blocks`, `heights`, and the wallet of a
  Blockchain.info request (`active`, `activeP2SH` and `activeBech32`
  counted together, and `onlyShow`), repeats included; and
  `/blockchain/export-history` for a range of more transactions than
  that, as its answer holds them all. A list is refused whole, never cut:
  an answer about some of the items named would be wrong without saying
  so. The refusal says which list and the cap:
  `{"error":"user-error","message":"addresses exceeded: 5001 > 5000"}`.
  The longest lists that clients sent the production servers in a day of
  December 2026 had 210 addresses, 100 transaction ids and 144 heights.
- Parameters are checked: a parameter that an endpoint does not accept, or
  a value it cannot read, gives 400 with a message that names it, instead of
  being ignored. The Blockchain.info endpoints accept `format=json`, which
  clients written for them often send.
- Errors come back as JSON with an HTTP status: 400 for bad input, 404 for
  unknown things, 405 with `Allow` for a method that the path does not
  take, 409 when a short transaction number is ambiguous, 413 for requests
  that ask for too much.

### HTTP and HTTPS

- **`HEAD` and `OPTIONS`** are answered, the second with what a browser
  may send from another site.
- **Answers are compressed** with zstd for a client that accepts it
  (`curl --compressed` does, and Chrome and Firefox over HTTPS), else with
  gzip for one that accepts that, by warpy-server's `Warpy.Compression`.
  zstd makes most answers smaller than gzip, for less than half of its CPU
  time: a raw block of 32 MB (64 MB of JSON) becomes 18.6 MB in 0.12 s of
  CPU, where gzip made 21.8 MB in 0.46 s. Long answers are compressed as
  they are sent, piece by piece. Left as they are: the stream of events,
  which stays open for hours and would hold a compressor (1.4 MB) for each
  client; answers under 860 bytes; and answers to a client that accepts
  neither coding. Every answer of JSON has `Vary: Accept-Encoding`.
- **Long answers are sent while they are read.** The endpoints that answer
  with all the transactions that the database lists somewhere read them a
  hundred at a time and send each hundred while they read the next: the
  full transactions of addresses and of an xpub (`.../transactions/full`),
  the transactions of a block (`/transactions/block/:block` and its `/raw`),
  the raw blocks (`/block/.../raw`), and the blocks of the Blockchain.info
  API (`/blockchain/rawblock/:block`, `/blockchain/block-height/:height`).
  The first byte leaves sooner and the server holds two hundred
  transactions, not the whole answer. A block is the exception: its
  transactions are read with one read of the block, from the node's
  block files, and then sent a hundred at a time, so the server holds
  the block. These answers have no
  `Content-Length`. What can refuse a request is checked before the first
  byte; a failure after it ends the answer before it is complete. Lists
  that the client names, such as `/transactions?txids=`, are read whole
  first, because what is asked for may not be there.
- **Long lists go in a body.** The endpoints that take a list of
  addresses, blocks, heights or transactions also take it under `POST`,
  as a form (`application/x-www-form-urlencoded`), so that it does not
  have to fit in a URL. `/transactions` does not: `POST` there publishes
  a transaction.
- **A transaction to publish has a largest size**: the body of
  `POST /transactions` may be as long as the longest transaction of the
  network in hexadecimal, 8 MB with SegWit and 2 MB on Bitcoin Cash. More
  is answered 413 without being read whole.
- **A 503 or a 429 says when to try again**, in `Retry-After`.
- **HTTPS is optional and off by default.** With `--tls-cert` and
  `--tls-key` the server speaks HTTPS on its port, and nothing else. A
  public service usually has a proxy in front that holds the certificate;
  this is for a server by itself. The files are read at start, so a
  renewed certificate takes a restart.

### Unix sockets

A store with its proxy on the same machine needs no TCP port. On a Unix
socket, who may connect is set by the file's owner and mode, and nothing
on the network can reach the store by mistake. There are two ways to get
one:

- **`--socket PATH`**: the store makes the socket, with the mode `0660`
  (owner and group: `socketMode`), and removes it when
  it stops. A socket left by a store that did not stop cleanly is removed
  at start if nothing answers on it; a store already listening there, or a
  file that is not a socket, stops the new one instead. The path may be at
  most 107 bytes long.
- **Socket activation by systemd**: a `.socket` unit makes the socket and
  owns its path and permissions, and the store takes it from systemd
  (`LISTEN_FDS`). Clients that connect while the store restarts wait
  instead of failing. A socket from systemd wins over `--socket`, which
  wins over `--host` and `--port`, so adding the unit needs no change to
  the store's options. For a user service:

  ```ini
  # ~/.config/systemd/user/haskoin-store-bch.socket
  [Socket]
  ListenStream=%t/haskoin-store/bch.sock
  SocketMode=0660

  [Install]
  WantedBy=sockets.target
  ```

  A `.socket` unit starts the `.service` of the same name.

Test it with `curl --unix-socket /run/user/1000/haskoin-store/bch.sock
http://localhost/health`. nginx reaches it with
`server unix:/run/user/1000/haskoin-store/bch.sock;` in an `upstream`. A
client on a Unix socket has no address, so the access log shows `unix` for
it unless the proxy sends `X-Forwarded-For`. Nothing else in the store
looks at the client's address, and WebSocket events work the same.

### Endpoints at a glance

| Area | Endpoints |
| --- | --- |
| Blocks | `/block/best`, `/block/latest`, `/block/:hash`, `/blocks`, `/block/height/:h`, `/block/heights`, `/block/time/:t`, `/block/mtp/:t`, each with a `/raw` variant where it makes sense |
| Transactions | `/transaction/:txid`, `/transactions`, `/transactions/block/:hash`, `/transaction/:txid/after/:height`, `POST /transactions`, `/raw` variants |
| Mempool | `/mempool`; on Bitcoin Cash `/dsproof` and `/dsproof/:id` (double-spend proofs, as `getdsprooflist` of the node shows them, [Redis: the fleet](#redis-the-fleet)) |
| Addresses | `/address/:addr/{transactions,transactions/full,balance,unspent}` and the multi-address forms `/address/{transactions,transactions/full,balances,unspent}?addresses=…` |
| Xpubs | `/xpub/:xpub`, `/xpub/:xpub/{transactions,transactions/full,balances,unspent}`, `DELETE /xpub/:xpub` (drop from cache); `derive=legacy\|compat\|segwit\|taproot` picks the address type (`normal`, the old name of `legacy`, still works) |
| Tokens | `/address/:addr/tokens`, `/token/:category/{holders,unspent,transactions}`; outputs, inputs and UTXO have a `token` field on Bitcoin Cash (`docs/cashtokens.md`) |
| Store | `/health` (503 when unhealthy), `/dbstats` |
| Events | `/events`, as JSON lines over HTTP or as a WebSocket; `after=` resumes, and a WebSocket client can filter by address, xpub or Bloom filter |
| Blockchain.info | `/blockchain/multiaddr`, `/blockchain/balance`, `/blockchain/rawaddr/:addr` (also at its aliases `/blockchain/address/:addr` and `/blockchain/xpub/:addr`, the paths of Blockchain.info's older JSON API), `/blockchain/unspent`, `/blockchain/rawtx/:txid`, `/blockchain/rawblock/:hash`, `/blockchain/block-height/:height`, `/blockchain/blocks/:milliseconds`, `/blockchain/latestblock`, `/blockchain/unconfirmed-transactions`, `/blockchain/export-history`, `/blockchain/q/…` |

Turn off the Blockchain.info endpoints with `--no-blockchain-info`. They
keep the API of Blockchain.info as it is, field for field. `connected`
in `info` of `/blockchain/multiaddr`, the count of the server's peers, is
always 0: the store has no peers, it follows its node. The xpub
endpoints are always on: they answer from the fleet's cache in Redis.
Unless asked for CashAddr with `cashaddr=true`, `/blockchain/balance`
keys the addresses of Bitcoin Cash in the legacy form of Base58, with the
prefixes of the network, on every network of Bitcoin Cash, its test
networks and regtest included. `/blockchain/multiaddr` does the same on
mainnet only, until the store takes a haskoin-core whose encoder of its
answer has the same fix.
A number or a hash in a path is read exactly: decimal digits within the
range of what it names (32 bits for a height, 64 for a time in
milliseconds), and exactly 20 bytes for the hash160 of
`/blockchain/q/hashtoaddress/:hash`. Anything else is answered 404, as a
parameter that does not parse.

### Tokens of Bitcoin Cash

Since May 2023 an output on Bitcoin Cash can hold tokens (CashTokens): a
fungible amount of one category, a non-fungible token, or both. The store
reads them from every output, keeps a token balance for each address and
category, and indexes each category. On Bitcoin there are no tokens: the
token endpoints answer with empty lists, and the JSON has no `token` field.

The token balances of an address, one per category:

```sh
curl http://localhost:3000/address/bitcoincash:qz.../tokens
```

```json
[
  {
    "address": "bitcoincash:qz...",
    "category": "084c...93ae",
    "confirmed": "1000",
    "unconfirmed": "0",
    "nfts": 0,
    "utxo": 1,
    "txs": 2,
    "received": "2000"
  }
]
```

- **Amounts are strings**, since a category can have up to 2^63 − 1 tokens,
  more than a JSON number holds exactly in many languages.
- **They count the mempool**, as the balance of an address does: `confirmed`
  is what blocks hold and the mempool does not spend, and `unconfirmed` what
  the mempool adds. Their sum is what the address holds now.
- **`nfts`** is the number of non-fungible tokens, **`utxo`** the number of
  unspent outputs that hold the category, **`txs`** the number of
  transactions that moved it to or from the address, and **`received`**
  every fungible token that the address ever received, spent ones included,
  counted again each time they come back. It is exact up to 2^64 − 1,
  where it stops: from then on it means "at least this much", never a
  number that wrapped around. A category can hold up to 2^63 − 1 tokens,
  so only an address that receives about twice the largest supply gets
  there. After that, taking back blocks in a reorganisation can leave it
  below the true sum, still a lower bound.

The category is the id of the transaction whose output 0 the first
transaction of the tokens spent. Its endpoints:

```sh
curl 'http://localhost:3000/token/084c...93ae/holders?limit=10&offset=0'
curl 'http://localhost:3000/token/084c...93ae/unspent?limit=10'
curl 'http://localhost:3000/token/084c...93ae/transactions?limit=10'
```

- **`/holders`**: a token balance for each address that holds some of the
  category now: `confirmed`, `unconfirmed` or `nfts` above zero, so tokens
  in the mempool count and tokens that the mempool spends do not. An
  address that gave away or burned all it held is not listed; its balance
  stays at `/address/:addr/tokens`. In the order of the addresses' bytes,
  a page at a time with `limit` and `offset`, which count holders. A page
  reads at most 250,000 balances, those of past holders included, and one
  that needs more is refused with a 400 (`docs/cashtokens.md`, "Who is a
  holder"). Tokens in outputs without an address are in no one's balance.
- **`/unspent`**: the unspent outputs that hold it, newest first: those of
  the mempool, then those of blocks that the mempool does not spend. Pages
  as an address's unspent outputs, with `limit`, `offset` and `height`.
- **`/transactions`**: the transactions that created, moved or burned it,
  newest first, those of the mempool first, paged the same way.

Every output, input (the output it spends) and unspent output has a `token`
field on Bitcoin Cash: `null` without tokens, and otherwise the tokens as the
CashTokens test vectors and Bitcoin Cash Node's RPC write them:

```json
"token": {
  "category": "084c...93ae",
  "amount": "1000",
  "nft": {"capability": "minting", "commitment": "01"}
}
```

`nft` is there only for an output that holds a non-fungible token. The
tokens are written at the front of an output's script, so its `pkscript`
has them too. The Haskell client of
[haskoin-core](https://github.com/jprupp/haskoin-core) has a
request for each endpoint (`GetAddrTokens`, `GetTokenHolders`,
`GetTokenUnspent` and `GetTokenTxs`), and `scriptTokens` reads the tokens of
a script. The API reference describes every field, with an example of
each answer.

## How it works

This is an overview. Each mechanism has one page in `docs/` that explains
it in full; [docs/README.md](docs/README.md) lists them, with the words
that they share. Start with [docs/architecture.md](docs/architecture.md):
the parts of a store and how data flows between them, with figures of
every key of the database.

```
            RPC, ZeroMQ
full node ─────────────► follower ──► RocksDB ──► web server ──► clients
    │                                                 ▲
    └──────────────────► mirror ──► Redis: tip, pool, cache ◄──► other stores
```

- The **follower** (`Haskoin.Store.Follower`) walks the node's best
  chain. When the node says over ZeroMQ (the messages that it publishes
  when it takes a block or a transaction) that its chain moved, the
  follower asks the node's RPC where the chain is, takes back the blocks
  that the node left, and imports the blocks that it lacks, each read
  from the node's files in place. It checks no rule of the chain: only
  that the bytes are the block that it asked for
  ([docs/node.md](docs/node.md)).
- **A fleet** is the stores that share one Redis; a store alone is a
  fleet of one. Redis holds the **fleet tip**, the block that every store
  of the fleet answers from, the **pool**, the fleet's one mempool, and
  the cache of xpubs. One store, the **keeper**, holds the keeping, a
  claim in Redis that it renews: it alone writes the pool and moves the
  tip. If it stops, another store takes the keeping ([docs/one-fleet.md](docs/one-fleet.md),
  [docs/keeper.md](docs/keeper.md)).
- The **mirror** (`Haskoin.Store.Mirror.Run`) runs in the keeper. It keeps
  the pool equal to the mempool of the keeper's node: what the node takes
  enters the pool, and what the node lets go leaves it
  ([docs/mempool-mirror.md](docs/mempool-mirror.md),
  [docs/fleet-mempool.md](docs/fleet-mempool.md)).
- The **web server** answers each request from one state: the view of
  RocksDB at the fleet tip (the database as it was at that block), with
  the pool on top, and xpubs from their
  cache in Redis ([docs/one-fleet.md](docs/one-fleet.md#one-state-for-a-request)).

**Reorganisations** are the node's: it replaces its newest blocks with
another branch of more work. The follower takes back blocks until
its tip is on the node's chain, then imports the node's new blocks, of
any depth, reading each block in the node's files. Requests go on
meanwhile, from the fleet tip, and `/health` passes, with
`"reorganising": true` in its check `node`. The store takes a block back
only when the node says that its best chain does not hold it, never
because the node is behind: a node that crashed before it flushed its
newest blocks makes the store wait, with `/health` failing, until the
node has them again ([docs/architecture.md](docs/architecture.md#a-reorganisation)).
What stops the store for good, and what to do then, is in
[docs/node.md](docs/node.md#what-stops-the-store).

### Importing a block

Each block is one atomic RocksDB batch, so a crash never leaves a
half-written block. A block goes through four stages: what it needs is
worked out from the block alone on all cores, every key that the rules
will read is read ahead, many at once, the rules of the indexes run in
memory, and the batch is written. The store reads nothing to check a
block, as the node validated it, and the balances and spenders are
written without being read. A block of 3,500 transactions takes about
150 ms on four cores in the benchmark
([docs/block-import.md](docs/block-import.md#the-benchmark), and
[Measurements for importing blocks](#measurements-for-importing-blocks)
to run it).
[docs/block-import.md](docs/block-import.md) has the design, and the
stages are timed for StatsD ([StatsD](#statsd)).

### Publishing

A transaction that a client posts (`POST /transactions`) goes to the node
that the store follows (`sendrawtransaction`), and the answer is what the
node said (`Haskoin.Store.Web.Publish`):

| What happened | Answer |
| --- | --- |
| The store has the transaction in a block | 200 with its id; nothing is sent |
| The node has it in a block that the fleet has not reached yet | 200 with its id |
| The node took it, or had it | 202 with its id and "A full node took the transaction." |
| The node refused it | 400 with "A node refused the transaction: " and the node's reason |
| The node did not answer | 500 |

The store checks nothing of the transaction itself: the node judges it
and relays it. A 202 says that the node took the transaction, not that
the network did, and the answer does not wait for the transaction to
come into the pool, which has it a moment later. The store is no peer of
any node, so when its node does not answer, the transaction is not sent
at all. [docs/publishing.md](docs/publishing.md) has the design.

### The database

RocksDB holds the chain alone: the indexes of every block of the node's
best chain, by address, transaction and block. The mempool is the pool
in Redis. A confirmed transaction has the time of its block, and what
spends its outputs is under keys of its own, so the record of a
transaction never changes, and the database is the same on every server
that has the same blocks.

Each request reads one view of the database, at the fleet tip, so
everything in an answer is of the same moment. Heights, the newest block
and the searches by time (`/block/time`, `start=<time>`, the
Blockchain.info queries) come from that view too, never from the store's
newest block or its node's best header: a store whose node runs ahead of
the fleet answers as one whose node does not.

A transaction that leaves the mempool unconfirmed is forgotten: the node
replaced it, a block spent its coins, or the node let it go. The store
expires nothing by a clock of its own. The API answers 404 for it, as for
a transaction that it never had. The layout of every key is in
[docs/architecture.md](docs/architecture.md#the-database-rocksdb-key-by-key)
and `Haskoin.Store.Database.Types`.

### The block files

The store keeps no block files of its own. Every block that it imports,
and the coins that each block spent, are in the node's `blk*.dat` and
`rev*.dat`, which it reads where they are. The database says where each
block and its undo record are in them. A raw block
(`/block/:hash/raw`, `/blockchain/rawblock/:hash?format=hex` and the
other raw blocks) is one read of a file, whose header must hash to the
block asked for. The chain is on the machine once, in the node's folder,
which must not be pruned. [docs/block-files.md](docs/block-files.md) has
the reader, and why it never writes.

### Shared block files

The store reads the node's files where they are, and never writes,
renames, truncates or locks anything in the node's folder. The folder is
`--node-blocks`, or else the `blocks` folder beside the log that the
node's `getrpcinfo` names, checked to be the node's.

- **The node must run on this machine, with files that the store can
  read**, or its `blocks` folder be mounted here read only, over NFS as
  [docs/fleet.md](docs/fleet.md) has it. Otherwise the store does not start: it names the folder that it
  tried, and says to give the folder with `--node-blocks` if it is
  elsewhere, and to run the store as the node's user or give the store's
  user read access ([The node](#the-node) has the permissions).
- **The folder is kept**: the database records it at the first start,
  and a start that would read another folder is refused with what to do
  (name the recorded folder with `--node-blocks` if it is still the
  node's, or build a new database).
- **What can move**: a node that is killed writes the blocks that it had
  not flushed again, at other places, after it starts. The store finds
  their new places and records them. A file shorter than what the node
  had flushed stops the store for good: the node's files were replaced,
  and only a new database mends that.

[docs/shared-files.md](docs/shared-files.md) has the design, what was
observed of both nodes after a crash, and every case that stops the
store.

The program `haskoin-node-files` builds the map of a node's chain from
its files (`Haskoin.Store.NodeFiles.ChainMap`), to compare with the
node's best block:

```sh
haskoin-node-files map btc ~/.bitcoin/blocks --tip "$(bitcoin-cli getbestblockhash)"
```

It prints the counts of the files and their records, the main chain, its
stale blocks, how the undo records were paired, the time of each step and
the peak memory.

### The bootstrap build

A store with an empty database builds it from its node's block and undo
files, where importing every block would take days on Bitcoin
(`Haskoin.Store.Bootstrap`). It reads every block on every core, matches
every spend with its output, compares the count and amount of the coins
that are left with the node's (`gettxoutsetinfo`, which needs
`-coinstatsindex=1`), and only then writes the database, which ends at
the node's best block. The database is the one that importing every
block would leave, key for key. A bootstrap that stops starts again from
nothing at the next start. What it needs is in [Running](#running);
[docs/bootstrap.md](docs/bootstrap.md) has the steps, what is checked and
what is trusted.

### A database of another version

This is version 31 of the database. **No release converts a database of
another version yet.** Later releases of Store 3 will convert the
databases of earlier ones; a database of Store 2 is never converted.
When the store starts, it reads the version of its database before
anything else opens it, and then:

| The database | Without `--replace-old-database` | With it |
| --- | --- | --- |
| none, or of this version | used | used |
| of an older version (2.2.0 wrote 24) | refused | deleted, and built again |
| of a newer version | refused | refused |

- **Refused:** the store stops, says the version that it found and what
  to do, and changes nothing in the database.
- **Deleted, and built again:** the store says in its log the version that
  it found and the one that it runs on, deletes the database, and goes on
  as on a first start ([The bootstrap build](#the-bootstrap-build)). That
  takes as long as a first start, and `/health` says meanwhile what the
  store is doing, with `rebuild` naming the old version
  ([Health check](#health-check)). The setting saves the deletion by
  hand at an upgrade that changes the layout; a store started again and
  again by its service manager would otherwise stop at every start. In
  the Podman pod, the installer's `--replace-old-database` sets it
  ([Upgrading](#upgrading)).
- **Never deleted:** a database that a newer release wrote, the node's
  files, and anything else in the data directory. Only the folder `db` of
  the network goes.

By hand, without the setting: remove the database folder, or point the
store at a new data directory (`--dir`), and let the store build it again.
A store killed while it deletes a database leaves a part of it in
`db-replaced`, which no store opens, and the next start deletes it
([docs/block-files.md](docs/block-files.md#a-database-of-another-version)).

### Tokens

On Bitcoin Cash, an output with tokens has the address of its locking
script without the token prefix, so the coins of one script stay under
one address with or without tokens. Importing a block writes the token
balance of each address and category, and for each category its
transactions, its unspent outputs and its holders; the pool keeps the
same for its transactions, which the endpoints lay over those of the
blocks. [docs/cashtokens.md](docs/cashtokens.md) has the details.

### Extended public keys

**The gap.** Addresses are derived up to an exact gap: every address up to
the last used one of each chain, then exactly `--xpub-gap` unused ones, and
always the first 20 (`xpubGapInit`). A payment further away is not seen, as
a wallet following BIP 44 with the same gap would not see it. Raise the gap
to see it.

**The type of address.** An xpub does not record which kind of address its
wallet derives, so a request names it with `derive`.

- If the xpub has no transactions of the kind asked for, the store looks at
  the first 20 addresses of the other kinds.
- If one of them is used, it refuses the request with 400 and names that
  kind. An empty answer would look like a wallet with no money, a mistake
  that is easy to miss.
- The extra reads happen only for wallets that look empty, and never on
  networks without SegWit, which have one kind of address.
- On a network without SegWit, such as Bitcoin Cash, `derive` is taken and
  ignored everywhere it is accepted: the `/xpub` endpoints, `rawaddr`,
  `activeP2SH` and `activeBech32` of the Blockchain.info endpoints, and the
  keys of `/events`. Every kind is the legacy one before it is used, so the
  cache keeps one entry for a key, and no SegWit address, Taproot included,
  is ever derived there.
- Blockchain.info's own parameters name three kinds (`active`,
  `activeP2SH`, `activeBech32`) and no Taproot one; the store adds none, to
  keep that API as it is. A Taproot wallet is read there with `rawaddr`
  (and its other path `/blockchain/xpub/`), which takes the store's own
  `derive`, `derive=taproot` included.

### The cache of a fleet

The fleet keeps a cache of xpubs in Redis (`Haskoin.Store.Fleet.XPub`).
An entry holds what the chain has for the addresses of an xpub at the
fleet tip; what the pool has for them is added at each read. The store
that moves the tip updates every entry in the same step, so an answer
from the cache is always exact, and no request sees half a move. A
reorganisation empties the cache, and entries are built again on demand.
[docs/xpub-indexing.md](docs/xpub-indexing.md) has the design.

### Where the code is

| Module | What it does |
| --- | --- |
| `Haskoin.Store.BlockStore.Import` | The importer that the follower writes blocks with: the import and its metrics |
| `Haskoin.Store.Follow` | How a store follows its node's best chain: each step from the node's answers, pure, and the walk over any source of answers |
| `Haskoin.Store.Follower` | The follower: the walk on events, its stops, and the chain that the web server reads |
| `Haskoin.Store.Mirror`, `Haskoin.Store.Mirror.Run` | The mirror of the node's mempool: the pure machine, and the runner that the keeper of the pool runs (`docs/mempool-mirror.md`) |
| `Haskoin.Store.Mirror.Node` | What the mirror asks the node: its mempool, its transactions, the double-spend proofs |
| `Haskoin.Store.Node.Link` | The link to the node that a store follows: its RPC, its ZeroMQ socket, the two waits of the nodes, the check of the node |
| `Haskoin.Store.Node.Rpc` | Where the node's RPC is, the store's words for a call that failed, the methods that haskoin-core's client lacks, and the lists of the methods that the store and the bootstrap call; the clients themselves are haskoin-core's (`Haskoin.Bitcoind.Rpc`, `Haskoin.Bitcoind.Zmq`) |
| `Haskoin.Store.Node.Locate` | Where the block files of the store's node are, and whether the store can read them: the rule, pure, and the check of a folder |
| `Haskoin.Store.Node.Watch` | The watch of a node's files: where each block is, and when its place is durable, from the stamps of the node's block index |
| `Haskoin.Store.Node.Shared` | The watch as the follower holds it: a block read and checked in the node's files, the places that moved |
| `Haskoin.Store.Node.Spends` | The coins that a block spends, as the store's database holds them as of the block's parent: what tells the block's undo record in the node's files from a sibling's |
| `Haskoin.Store.Manager.Files` | Where a store reads its blocks, decided at its start, and the start of the watch |
| `Haskoin.Store.Logic` | The rules that import and revert blocks, which check nothing of the chain |
| `Haskoin.Store.Database.Writer` | A batch of writes, with its read cache and its reads ahead |
| `Haskoin.Store.Database.Table` | The hash tables of a batch, whose keys are hashed quickly |
| `Haskoin.Store.Database.Merge` | The merge operator of balances, which is C functions (`cbits/`) |
| `Haskoin.Store.Database.Query` | The queries of the chain's column families |
| `Haskoin.Store.Database.Reader` | Opening the database, with its column families and metrics |
| `Haskoin.Store.Database.Query.Pooled` | The queries of the chain with the fleet's pool on top |
| `Haskoin.Store.Database.Views` | Views of the database at recent blocks, one of them the fleet tip |
| `Haskoin.Store.Database.Views.Readers` | The count of readers of each view, and when it is released, with its proof |
| `Haskoin.Store.Database.Slices` | Stored blocks read in part, for what an answer needs |
| `Haskoin.Store.Database.Bodies` | Confirmed transactions read in the node's block and undo files, where the database says |
| `Haskoin.Store.Database.Version` | The version of the database, read before anything opens it, and what a start does with another: refuse it, or replace an older one with `--replace-old-database` |
| `Haskoin.Store.Bootstrap` | The bootstrap of an empty database: its steps in order, from the node's files to the table files loaded into the database |
| `Haskoin.Store.Bootstrap.Coins` | The unspent outputs read from the block files, counted with their amounts, and written as the tables of `unspent` and `addr-out` |
| `Haskoin.Store.Bootstrap.Node` | What a bootstrap asks the node: where its files are, a flush of them, and the count and amount of its coins |
| `Haskoin.Store.Bootstrap.Survey` | The map of the node's folder that a bootstrap starts with: a walk of every file, several at once |
| `Haskoin.Store.Bootstrap.Table`, `.Rows`, `.Blocks` | The table files of RocksDB, written in C from sorted buckets (`tx`, `addr-tx`, `balance`, `spender`) or row by row (the blocks) |
| `Haskoin.Store.Settled.Build.*` | The scan and the join of spends and outputs, the memory plans of the steps, and the twins |
| `Haskoin.Store.Settled.Files.*` | The files of the blocks and the spenders that the join writes for the coins, pure |
| `Haskoin.Store.Settled.Kernel.*`, `Settled.Scan.*` | The bindings of the kernels in C (`cbits/`), their records, and the slow function that says what the scanner must give |
| `Haskoin.Store.BlockFiles` | The one reader of the node's block and undo files, for the follower, the requests, the watch and the bootstrap: a record at its place, or a walk of a whole file; it has no function that writes |
| `Haskoin.Store.NodeFiles` | The records of the block and undo files of either node: the mask, the walk of a file, a block, the checksum and the coins of an undo record, and the same records written |
| `Haskoin.Store.NodeFiles.ChainMap` | The map of the chain from a node's files: which blocks are the main chain, where each is, and where its undo record is (with `BlockTable` and `HashIndex`, its columns) |
| `Haskoin.Store.NodeFiles.Compress` | The compact forms in which the nodes write a coin: amounts, scripts and the numbers of the disk formats |
| `Haskoin.Store.Database.BlockIndex` | Where each block is in the files, written with its batch; a raw block from the files |
| `Haskoin.Store.Database.Stalls` | The default number of RocksDB background jobs, and the watch on write stalls |
| `Haskoin.Store.XPub` | The vocabulary of the xpub cache: its reads and the cost of an entry |
| `Haskoin.Store.XPub.Indexer` | The threads that read xpubs into the cache, and the queue of their jobs |
| `Haskoin.Store.Alarm` | A sleep in the system until a deadline, which another thread cuts short: for the threads that wake only when something is due |
| `Haskoin.Store.XPub.Lock` | The lock in Redis that keeps two stores from reading the same xpub |
| `Haskoin.Store.XPub.Service` | The door to the fleet's cache of xpubs: a hit answers, a miss asks the indexer |
| `Haskoin.Store.Fleet.Member`, `Haskoin.Store.Fleet.XPub` | A fleet, and its cache |
| `Haskoin.Store.Fleet` | The rules of the fleet tip, as pure decisions |
| `Haskoin.Store.Fleet.Redis` | Those rules carried out in Redis, each change in one step, and the reads of the pool at the version that a request took |
| `Haskoin.Store.Fleet.Lease` | The lease in Redis that makes one store of the fleet the keeper of the pool |
| `Haskoin.Store.Fleet.Proofs` | The double-spend proofs of the pool in Redis, as Bitcoin Cash Node shows them |
| `Haskoin.Store.Fleet.Atomic` | A decision made in Haskell from what Redis says, and carried out only if Redis still says the same |
| `Haskoin.Store.Fleet.Atomic.Cells` | What a write does to one cell, said once, with the proof that a decision sees its own writes as the model of Redis has them |
| `Haskoin.Store.Fleet.Atomic.Keys` | The questions and writes of a decision, with the kind of each key in its type |
| `Haskoin.Store.Fleet.Pool.Layout` | How the shared mempool lies in Redis, and the sums made from it when it is read |
| `Haskoin.Store.Fleet.Pool.Write` | The writes of the keeper to the shared mempool: batches of native transactions of Redis, each a new version |
| `Haskoin.Store.Fleet.Pool.Decide` | The move of the tip, the emptying of the shared mempool and the lease, as such decisions |
| `Haskoin.Store.Fleet.XPub.Decide` | Every change to the cache of extended public keys, the same way |
| `Haskoin.Store.Web`, `Haskoin.Store.Web.Events` | The web server, made of the endpoints of haskoin-core |
| `Haskoin.Store.Web.State`, `...Web.Blocks`, `...Web.Binfo` and the others | Its handlers, by area |
| `Haskoin.Store.Web.Pinned` | The one state that a request answers from, the only way a handler has to read |
| `Haskoin.Store.Web.Config` | The configuration of the server, with the store, which only the server and its reports read |
| `Haskoin.Store.Web.ToNode` | A posted transaction given to the node, apart from the handlers |
| `Haskoin.Store.Web.Paging` | The limit and offset of a page, from the request and the server's limits, with their proof |
| `Haskoin.Store.Web.Pieces` | Answers that are sent while they are read |
| `Haskoin.Store.Web.Listen` | A Unix socket to listen on, made by the store or passed by systemd |
| `Haskoin.Store.Web.Certificates` | The authorities that the requests for prices trust: the system's, or a bundle that the static build compiles in |
| `Haskoin.Store.Web.Admission` | The limit on long requests answered at once, and the line in front of it (CoDel) |
| `Haskoin.Store.Web.Congestion` | The delay of GHC's scheduler, and the controller that moves the limit with it |
| `Haskoin.Store.Runtime` | GHC's garbage collector, as StatsD metrics |
| `Haskoin.Store.Exception` | Handlers that let a thread be stopped, and cleanups that cannot be cut short |
| `Haskoin.Store.Manager` | Wires a store together from its two halves |
| `Haskoin.Store.Manager.Fleet` | The half that stays: RocksDB, the watch on its stalls, the fleet in Redis |
| `Haskoin.Store.Manager.Node` | The half that follows the node: the link, the follower, the watch of the node's files, the mirror |
| `Haskoin.Store.Manager.Config` | The configuration of a store, which both halves read |
| `Haskoin.Store.ChainView` | The chain of one reader of the database: its best block, the searches by time |
| `Haskoin.Store.NodeHealth` | What `/health` reads of the node, the follower and the mirror, and the body of its answer |
| `Haskoin.Store.Startup` | Errors that stop the store from starting, said so an operator can act |
| `Haskoin.Store.Log` | The log of the store: a plain record of a level, a tag and a function that writes a line, to standard error by default |
| `Haskoin.Store.Web.Publish` | Giving a posted transaction to the node over its RPC, and the answer from what the node said |

## Monitoring

`tools/hsq/hsq` is a small client for people: `hsq` prints a summary of a
store's health, and `hsq /block/best` any answer of the API, laid out and
coloured, over a Unix socket, HTTP or HTTPS. See `docs/hsq.md`.

### Health

`/health` says whether the store can serve, and why not. Point your load
balancer at it: a store that answers 503 should get no requests until it
answers 200 again. A store that syncs from scratch answers 503 until it
has its node's blocks.

| Status | Meaning |
| --- | --- |
| 200 | No check fails; some may be degraded |
| 503 | A check fails; the body says which, and the header `Retry-After` says to ask again in 5 seconds |

Every answer has `Cache-Control: no-store`: a proxy keeps no copy, and a
monitor sees the store as it is. `/health` is never held in the line of
the admission controller ([Overload](#overload)).

**The format** is made to outlive the checks that it carries: a client
written today reads the answer of a store of a later version, whatever
checks it adds or drops. At the root, `ok`, `degraded` and a `text` for
people; then `checks`, a list of objects, each with:

| Field | What it says |
| --- | --- |
| `type` | What the check looks at: a stable name in lower case, with hyphens ([Health check](#health-check) lists them) |
| `ok` | The check passes or is degraded: `false` only when it fails |
| `degraded` | The check works, and someone should look: a price service that fails, writes that RocksDB delays. It does not fail the health |
| `text` | What the check found, in words for people |
| `data` | What the check found, for programs: an object whose fields depend on the type, `{}` when there is none |

A check is in one of three states: passing (`ok` true, `degraded` false),
degraded (`ok` true, `degraded` true) or failing (`ok` false, `degraded`
false). `ok` false with `degraded` true is not a state, and a client reads
it as failing. The root is in one of the same three states: its `ok` is
true exactly when no check fails, and its `degraded` is true exactly when
no check fails and at least one is degraded; a store with a check that
fails is failing, with `degraded` false, whatever else is degraded. The
root's `text` says the state, then what fails, then what is degraded.

The rules that a client can rely on, for any later version of the store:

- **Ignore what you do not know.** A check of a type that a client does not
  know, and a field of `data` that it does not know, are skipped, never an
  error: a later version may add checks and fields, and may drop checks.
- **`ok`, `degraded` and `text` are enough** for any monitor, at the root
  or in each check. A program that wants more reads `data` of the types
  that it knows.
- **Every fact of a `text` is also a field of `data`.** The words may change
  between versions; the fields keep their names and meanings.
- **The list may hold two checks of one type** in a later version; today
  each type is there at most once.

The Haskell client of haskoin-core reads the format so
(`Health` of `Haskoin.Store.Data`): a check of a type that it does not
know, or whose `data` it cannot read, is kept as it came.

<!-- JSON has no way to continue a string: the texts of the checks stay on one line each. -->

These are answers of the stores of the test suite, on regtest, laid out
to be read. A healthy store, the keeper of its fleet:

<details>
<summary>200, healthy</summary>

```json
{
  "ok": true,
  "degraded": false,
  "text": "Healthy. It has every block of its node up to height 152.",
  "checks": [
    {
      "type": "service",
      "ok": true,
      "degraded": false,
      "text": "Haskoin Store test on bchreg, at 2026-12-06T20:42:33Z.",
      "data": {"version": "test", "net": "bchreg", "time": "2026-12-06T20:42:33Z"}
    },
    {
      "type": "node",
      "ok": true,
      "degraded": false,
      "text": "The store follows its node: the node answers its RPC, its ZeroMQ messages arrive, and it is out of its initial block download.",
      "data": {
        "rpc": true,
        "zmq": true,
        "synced": true,
        "following": true,
        "stop": null,
        "reorganising": false
      }
    },
    {
      "type": "blocks",
      "ok": true,
      "degraded": false,
      "text": "The database has every block up to the best header, at height 152. The best header is new, within the 4 hours allowed.",
      "data": {"headers": 152, "blocks": 152, "lag": 0, "max-lag": 100, "age": 0, "max-age": 14400}
    },
    {
      "type": "database",
      "ok": true,
      "degraded": false,
      "text": "RocksDB writes at full speed. The database has written no files yet: what it holds is in memory. Nothing waits to be compacted or flushed.",
      "data": {
        "writes": "flowing",
        "pending-compaction-bytes": 0,
        "delayed-write-rate": 0,
        "running-compactions": 0,
        "running-flushes": 0,
        "immutable-memtables": 0,
        "size-bytes": 0,
        "live-data-bytes": 0,
        "background-errors": 0
      }
    },
    {
      "type": "mempool",
      "ok": true,
      "degraded": false,
      "text": "The shared mempool holds what the node's holds.",
      "data": {
        "synced": true,
        "primed": true,
        "dirty": false,
        "known": 0,
        "held": 0,
        "pending": 0,
        "max-pending": 10000,
        "age": 0,
        "max-age": 1800
      }
    },
    {
      "type": "fleet",
      "ok": true,
      "degraded": false,
      "text": "The store is the keeper of its fleet: it writes the shared mempool and moves the fleet tip.",
      "data": {"rebuilding": false, "keeper": true, "conflict": false, "behind": false}
    },
    {
      "type": "prices",
      "ok": true,
      "degraded": false,
      "text": "The ticker of prices has not been asked since the store started. The history of prices has not been asked since the store started.",
      "data": {"ticker": {"asked": false}, "history": {"asked": false}}
    }
  ]
}
```

</details>

A healthy store whose price service does not answer: the check `prices`
is degraded, and the store answers 200.

<details>
<summary>200, degraded</summary>

```json
{
  "ok": true,
  "degraded": true,
  "text": "Healthy, degraded (prices). The prices are stale or missing: the price service failed its last request. The ticker of prices has not been asked since the store started. The history of prices failed its last request, and has not answered once since the store started.",
  "checks": [
    {
      "type": "service",
      "ok": true,
      "degraded": false,
      "text": "Haskoin Store test on btcreg, at 2026-12-06T20:43:01Z.",
      "data": {"version": "test", "net": "btcreg", "time": "2026-12-06T20:43:01Z"}
    },
    {
      "type": "node",
      "ok": true,
      "degraded": false,
      "text": "The store follows its node: the node answers its RPC, its ZeroMQ messages arrive, and it is out of its initial block download.",
      "data": {
        "rpc": true,
        "zmq": true,
        "synced": true,
        "following": true,
        "stop": null,
        "reorganising": false
      }
    },
    {
      "type": "blocks",
      "ok": true,
      "degraded": false,
      "text": "The database has every block up to the best header, at height 150. The best header is new, within the 4 hours allowed.",
      "data": {"headers": 150, "blocks": 150, "lag": 0, "max-lag": 100, "age": 0, "max-age": 14400}
    },
    {
      "type": "database",
      "ok": true,
      "degraded": false,
      "text": "RocksDB writes at full speed. The database has written no files yet: what it holds is in memory. Nothing waits to be compacted or flushed.",
      "data": {
        "writes": "flowing",
        "pending-compaction-bytes": 0,
        "delayed-write-rate": 0,
        "running-compactions": 0,
        "running-flushes": 0,
        "immutable-memtables": 0,
        "size-bytes": 0,
        "live-data-bytes": 0,
        "background-errors": 0
      }
    },
    {
      "type": "mempool",
      "ok": true,
      "degraded": false,
      "text": "The shared mempool holds what the node's holds.",
      "data": {
        "synced": true,
        "primed": true,
        "dirty": false,
        "known": 0,
        "held": 0,
        "pending": 0,
        "max-pending": 10000,
        "age": 0,
        "max-age": 1800
      }
    },
    {
      "type": "fleet",
      "ok": true,
      "degraded": false,
      "text": "The store is the keeper of its fleet: it writes the shared mempool and moves the fleet tip.",
      "data": {"rebuilding": false, "keeper": true, "conflict": false, "behind": false}
    },
    {
      "type": "prices",
      "ok": true,
      "degraded": true,
      "text": "The prices are stale or missing: the price service failed its last request. The ticker of prices has not been asked since the store started. The history of prices failed its last request, and has not answered once since the store started.",
      "data": {"ticker": {"asked": false}, "history": {"asked": true, "up": false, "success-age": null}}
    }
  ]
}
```

</details>

A store that has not heard its node's best block since it started: the
check `blocks` fails ("Until the store has heard its node's best block",
below), and the mempool is not synced yet, which passes.

<details>
<summary>503, failing</summary>

```json
{
  "ok": false,
  "degraded": false,
  "text": "Not healthy (failing: blocks). The best block of the node is not known yet: the store has not heard it from its node since it started. The best header is new, within the 4 hours allowed.",
  "checks": [
    {
      "type": "service",
      "ok": true,
      "degraded": false,
      "text": "Haskoin Store test on btcreg, at 2026-12-06T20:42:47Z.",
      "data": {"version": "test", "net": "btcreg", "time": "2026-12-06T20:42:47Z"}
    },
    {
      "type": "node",
      "ok": true,
      "degraded": false,
      "text": "The store follows its node: the node answers its RPC, its ZeroMQ messages arrive, and it is out of its initial block download.",
      "data": {
        "rpc": true,
        "zmq": true,
        "synced": true,
        "following": true,
        "stop": null,
        "reorganising": false
      }
    },
    {
      "type": "blocks",
      "ok": false,
      "degraded": false,
      "text": "The best block of the node is not known yet: the store has not heard it from its node since it started. The best header is new, within the 4 hours allowed.",
      "data": {"headers": null, "blocks": 150, "lag": null, "max-lag": 100, "age": 0, "max-age": 14400}
    },
    {
      "type": "database",
      "ok": true,
      "degraded": false,
      "text": "RocksDB writes at full speed. Its files hold 75.1 kB, 75.1 kB of them live data. Nothing waits to be compacted or flushed.",
      "data": {
        "writes": "flowing",
        "pending-compaction-bytes": 0,
        "delayed-write-rate": 0,
        "running-compactions": 0,
        "running-flushes": 0,
        "immutable-memtables": 0,
        "size-bytes": 75190,
        "live-data-bytes": 75190,
        "background-errors": 0
      }
    },
    {
      "type": "mempool",
      "ok": true,
      "degraded": false,
      "text": "Its mempool is not synced yet: it has not taken in all that it read of its node's mempool. It may have missed some, and is about to read the node's mempool again.",
      "data": {
        "synced": false,
        "primed": false,
        "dirty": true,
        "known": 0,
        "held": 0,
        "pending": 0,
        "max-pending": 10000,
        "age": 0,
        "max-age": 1800
      }
    },
    {
      "type": "fleet",
      "ok": true,
      "degraded": false,
      "text": "The store is not the keeper of its fleet.",
      "data": {"rebuilding": false, "keeper": false, "conflict": false, "behind": false}
    },
    {
      "type": "prices",
      "ok": true,
      "degraded": false,
      "text": "The ticker of prices has not been asked since the store started. The history of prices has not been asked since the store started.",
      "data": {"ticker": {"asked": false}, "history": {"asked": false}}
    }
  ]
}
```

</details>

A store with an empty database whose node is in its initial block
download: it waits for the download to end before it builds its database
([Running](#running)), and answers every other request with 503
(`behind-fleet`).

<details>
<summary>503, preparing</summary>

```json
{
  "ok": false,
  "degraded": false,
  "text": "Not healthy (failing: preparation). The store is not ready: it waits for its node's initial block download to end, at block 0 of 0 headers.",
  "checks": [
    {
      "type": "service",
      "ok": true,
      "degraded": false,
      "text": "Haskoin Store test on btcreg, at 2026-12-06T20:42:58Z.",
      "data": {"version": "test", "net": "btcreg", "time": "2026-12-06T20:42:58Z"}
    },
    {
      "type": "preparation",
      "ok": false,
      "degraded": false,
      "text": "The store is not ready: it waits for its node's initial block download to end, at block 0 of 0 headers.",
      "data": {
        "phase": "waiting-for-download",
        "rpc": true,
        "synced": false,
        "headers": 0,
        "blocks": 0,
        "index": null,
        "step": null,
        "problem": null,
        "rebuild": null
      }
    }
  ]
}
```

</details>

Each request works out the checks when it comes, the ages included,
from what the store keeps: nothing in the answer is older than the
request, but the database, which the store reads every five seconds.
Redis is not a check: a store runs only while it has Redis, and stops
when it loses it. The store also runs the checks by itself, to log a
change of health and to tell its fleet whether it may take its turns:
as it starts, at each new block, at each change of its node's state or
best block, of the state of its mirror of the mempool or of whether its
database takes writes, and when the best block becomes older than its limit
(`max-age`); never on a clock. `--health-check-interval` of 2.2.0,
which set a period for that check, is gone.

**A reorganisation passes.** `reorganising` of the check `node` says that
the store is taking the node's reorganisation in, and requests go on
meanwhile. `rebuilding` of the check `fleet` says that the shared mempool
of its fleet fills again from the keeper's node, after Redis lost it, a
restart of the pool or a change of keeper: the check is degraded until
the keeper's mirror is in sync, and passes.

**Until the store has heard its node's best block** since it started, it
cannot tell how far behind its node it is, and does not pretend to:
`blocks` fails, with `"headers": null` and `"lag": null`, and its text
says that the best block of the node is not known yet. That lasts a
moment after the store starts, or for as long as its node does not
answer. A store in a fleet takes no turn in it until then, and none
while it is more than 3 blocks behind (`laggingBlocks`): a store that
measured itself against its own best block would find itself well, and
could move the fleet back to it. Nor does it take one
while it is more than 50 blocks behind its node, whatever
the 3 blocks allow: that lag is the threshold for traffic,
and decides `/health`; 50 blocks is the distance at which the fleet
starts its shared mempool again. The age of the best block decides
nothing of the turns: a fleet whose network found no block for a while
still moves.

**A reorganisation deeper than 3 blocks** does not fail
`blocks`. While the store takes blocks back and puts the node's new ones
in, its database is below the node's best block by as many as the walk
takes back, and that is no lag: the store measures itself from the block
it walked from until the walk is over.

**The limit of the age of the best block** (`max-age` of the check `blocks`)
follows the chain, because the longest wait that a working node shows
depends on it. Without `--block-timeout` it is 4 hours on Bitcoin and its
test networks, 8 hours on Bitcoin Cash and its test networks, and 90
minutes on Bitcoin Cash once its chain has switched to blocks of one minute
(May 2027, CHIP-2025-03): the block that the store waits for decides, so the
limit changes when the store imports the first block of one minute. Each is
a length that a node that works should reach less than once in a thousand
years, by the real times of every block that both chains have made;
[docs/block-gaps.md](docs/block-gaps.md) has the data, the method, the
margins, and what the check cannot tell apart (a network that lost most of
its hash rate looks like a stuck node). `--block-timeout`, given, is used as
it is, on every network. Where the chain switched is found from the times of
its headers, once for each new best block, and kept with that block's hash,
so a request of `/health` reads nothing for it, and a reorganisation needs
no care.

**The ages of the best block and of the newest transaction** (`age` of
the checks `blocks` and `mempool`) count from the block's time, or from
when the store first heard of the block if that is earlier, and are never
negative. A block's time may be up to two hours ahead of the clock by the
rules of consensus, and is on testnet4 as a rule: counted from its own
time alone, such a block would be younger than nothing, and the checks
could not fail until up to two hours after the limit. Counted
from when the store heard of it, they fail on time. After a restart, the store first
hears of its node's best block as it starts; the block's own time is then
the earlier, and keeps an old tip old: a chain that stopped does not look
new because the store started again.

**The database** is in the check `database`, as RocksDB reports it every
five seconds: `"writes"` is `flowing`, `delayed` or `stopped`, with
`"pending-compaction-bytes"` and `"delayed-write-rate"` (bytes a second, 0
when not delayed), and the work that explains it: `"running-compactions"`,
`"running-flushes"`, `"immutable-memtables"` (full tables in memory waiting
to be flushed), `"size-bytes"` and `"live-data-bytes"` of the files, and
`"background-errors"` since the database opened. RocksDB delays writes and
then stops them when its compactions fall behind ([RocksDB](#rocksdb)). A
number that RocksDB does not give is `null`, never 0. A `"writes"` of
`null`, which the store gives too before its first reading at start, fails
the check: the store cannot tell whether it imports blocks. Any other
`null` decides nothing. `"size-bytes"` counts the table files that the
database reads now (`rocksdb.live-sst-files-size`), not those that only
an old version of RocksDB's file list still holds, whose count walks
every file of every version. The
store logs a warning when writes are delayed or stopped and a line when
they recover.

- **Stopped writes make the store unhealthy:** it imports nothing until
  they flow again.
- **Delayed writes, and background errors, make the check degraded.**
  RocksDB slows writes for seconds at a time during a sync, and the store
  answers requests at full speed meanwhile. If the delay makes it fall
  behind, the check of the blocks fails.

**A server that is not synchronized with the network**, because it does
not have the block to answer from yet and is two blocks behind the keeper or in
conflict with it, answers any request with 503 and `{"error": "behind-fleet"}`
(one that is only a block behind waits for the block instead), with the message
"This server is not synchronized with the network". Have the load balancer
try another server, and alert if one keeps saying it: its `/health` and
its log will say why.

### Overload

A store asked for more than its cores can do still answers the simple
requests at once. Only so many long requests run at once, and the limit
follows what the cores keep up with.
[docs/congestion-control.md](docs/congestion-control.md) explains the
design.

- **What is limited:** the long routes, those that answer lists, whole
  blocks and xpubs. Each holds a slot until its last byte is sent.
  Requests for one thing by its key, such as a transaction or a balance,
  and those that read nothing from the database, such as `/health` and
  `/events`, are not limited.
- **The limit adapts.** A probe on each core notes how late a woken
  thread runs, less the pauses of GHC's collector: a hundred times a
  second while long requests run, and never while none does, so that an
  idle store costs nothing. Every half second, if
  the slowest tenth of those delays was over 25 ms (`targetDelay`)
  and the cores were used at 90%, the limit comes down by a quarter, at most once in the time a request
  holds its slot. If it was under, every slot was in use and the cores
  were used under 90%, the limit grows as TCP CUBIC's window does: fast
  back toward the level of the last cut, then past it. It stays between
  two a core (`minRequestsPerCore`) and `--max-requests` (sixteen a core).
  Requests that wait for the disk give their cores back, so the limit
  grows for them; busy cores stop it growing.
- **A request for an xpub that is not cached** gives its slot back while
  it waits for the indexer, which bounds that work itself.
- **The line** in front of the slots holds up to 64 requests
  (`requestQueue`) for up to a second (`requestWait`). It is managed by CoDel:
  when even the shortest wait in 100 ms was over 5 ms, the line is
  overloaded, and a request that finds no slot free is refused at once.
  While the cores have room and the limit is under its ceiling, the line
  waits for the limit to grow instead.
- **A refused request** gets 429, `{"error": "server-busy"}` and
  `Retry-After: 1`, as nginx's `limit_conn_status 429` does: clients and
  proxies take it to mean "come back later", where some retry a 503 at
  once. Have the load balancer try another server on a 429 (with nginx,
  `proxy_next_upstream error timeout http_429`).
- **Xpubs:** reading an xpub into the cache is the work of the indexer,
  in threads of its own, not of a request. A request that would wait for
  the indexer too long gets 429, with when to come back
  ([Extended public keys](#extended-public-keys)).
- **Behind nginx:**
  - **Keep connections to the store open:** `keepalive` in the
    `upstream`, with `keepalive_timeout` under Warp's idle timeout of 30
    seconds, and `proxy_http_version 1.1` with
    `proxy_set_header Connection ""` in the `location`. A new connection
    for each request makes the slowest requests much slower under load.
  - **Keep clients apart in the proxy.** The store does not tell clients
    apart. `limit_conn` per client address and `limit_req` do.
- **During a reorganisation** the slots and the line work as at any other
  moment ([docs/congestion-control.md](docs/congestion-control.md)).
- **Off:** `--max-requests 0` answers every request as it comes, during a
  reorganisation too.
- **Watch** `web.cap.limit`, `web.cap.delay_us` and the refusals in
  StatsD ([StatsD](#statsd)). A limit stuck at the ceiling with long waits
  points at the disk; one stuck at the minimum with a high delay points at
  work that is not limited.

### StatsD

With `--statsd-host`, the store reports:

| Prefix | What |
| --- | --- |
| `web.*` | Timing of every kind of request |
| `web.reruns` | Requests answered again because a cached xpub that they read changed meanwhile |
| `db.*` | Database reads |
| `store.*` | The height of the best block, and the import of each block |
| `fleet.cache.*` | What a server of a fleet does with the fleet's cache of xpubs |
| `rts.*` | GHC's garbage collector |

Every name starts with the prefix and the network: `web.reruns` of a
store of Bitcoin is `haskoin_store.btc.web.reruns`.

It sends each sample as it is taken, and no statistics of its own
(`statsdSamples` and `statsdAggregates` of `app/Main.hs`): the StatsD
server, such as Telegraf, works them out. Of the commonest it sends one
sample in ten, marked `@0.1` so that the server counts it ten times: the
timings of the kinds of request and of the builds of the cache, the
counters `web.server_errors`, `web.client_errors` and `web.reruns`, the
reads of the database and the counters of the fleet's cache. The others
are sent whole. A gauge is sent when it changes; `web.events_connected`
and `db.iterators` as changes, `+1` and `-1`, which the server adds up.

The metrics of the web server:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.<kind>` | timing | Milliseconds to answer a request of one kind, one metric for each: `web.address_balance`, `web.xpub_balances`, `web.transaction`, `web.blockchain_multiaddr` and so on |
| `web.server_errors` | counter | Requests that failed with a server error |
| `web.client_errors` | counter | Requests that failed with a client error |
| `web.reruns` | counter | Requests answered again because a cached xpub that they read changed meanwhile |
| `web.events_connected` | gauge | Clients connected to the stream of events |

The reads of the database, each a count of the items read:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `db.best_block` | counter | Reads of the best block |
| `db.blocks` | counter | Blocks |
| `db.txs` | counter | Transactions |
| `db.balances` | counter | Balances |
| `db.unspents` | counter | Unspent outputs |
| `db.iterators` | gauge | Iterators open on RocksDB |

The metrics of the block store:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `store.blocks` | gauge | Height of the best block |
| `store.block` | timing | Milliseconds to import a block, with publishing its events |
| `store.block_prepare` | timing | Of those, working out what the import needs of the block |
| `store.block_prefetch` | timing | Reading ahead what the rules will read |
| `store.block_read_unspents` | timing | Of the read ahead: the unspent outputs that the block spends |
| `store.block_apply` | timing | The rules, in memory |
| `store.block_write` | timing | Writing the batch to RocksDB |
| `store.last_block_ms`, `store.last_block_prepare_ms`, `store.last_block_prefetch_ms`, `store.last_block_apply_ms`, `store.last_block_write_ms` | gauge | The same times of the latest block, kept until the next one, so that a chart averaging seconds shows them right at any zoom |
| `store.block_pool`, `store.block_tip` | timing | Sent by the keeper alone, once for each move of the fleet tip: milliseconds from the end of the import of a block until the shared mempool is in step with the keeper's node again, and of those, until the keeper moved the fleet tip to the block. `store.block` does not count them ([docs/mempool-mirror.md](docs/mempool-mirror.md), "The time of the pool after a block") |
| `store.last_block_pool_ms`, `store.last_block_tip_ms` | gauge | The same times of the latest block, kept until the next one |
| `db.pending_compaction_bytes` | gauge | Bytes RocksDB has to compact, over every column family, every five seconds |
| `db.write_delayed` | gauge | Writes to RocksDB: 0 flowing, 1 delayed, 2 stopped |

- **The four stages add up to nearly all of `store.block`.** A slow
  `store.block_prefetch` is the disk or RocksDB's cache, and the
  `store.block_read_*` timings say which kind of key it waited for. The
  other three stages are mostly CPU: the write too, which serialises the
  batch and has RocksDB add it to its tables in memory.
- **Every sample of these timings is sent**: there is one a block. Until
  version 1.15.1 `store.block` was made with a sampling rate of zero and
  never reached the StatsD server.

The metrics of the fleet's cache:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `fleet.cache.hits` | counter | Requests about an xpub whose balances the cache gave |
| `fleet.cache.misses` | counter | Requests about an xpub that the cache did not have |
| `fleet.cache.builds` | counter | Entries that this server built, or added addresses to |
| `fleet.cache.build` | timing | Milliseconds to build an entry |
| `fleet.cache.abandoned` | counter | Builds given up because the fleet or the entry moved on |
| `fleet.cache.evictions` | counter | Entries evicted, those of the lowest priority first (GreedyDual) |
| `fleet.cache.emptied` | counter | Times that this server emptied the cache |
| `fleet.cache.xpubs` | gauge | Xpubs in the cache, whichever server cached them |
| `fleet.cache.addresses` | gauge | Addresses that those xpubs have between them |

- **Misses include xpubs being built**, and those built for other
  addresses than they have now. So the share of hits says how much of the
  load the cache takes, not how well it holds what it has.
- **`fleet.cache.emptied`** moves only when the pool starts again: the way
  to the new tip is longer than the stores go through, abandons blocks (a
  reorganisation), or the keeper does not know it. The log says
  why each time.
- With `--debug` the log also has a line for each entry built and each
  block that the cache was brought to.

The metrics of the garbage collector, sent once a second:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `rts.gcs` | counter | Collections |
| `rts.major_gcs` | counter | Collections of the whole heap |
| `rts.gc_pause_us` | counter | Microseconds that every thread was stopped for the collector |
| `rts.gc_pause_mean_us` | gauge | Mean pause of a collection in the last second |
| `rts.gc_pause_percent` | gauge | Share of the last second that every thread was stopped |
| `rts.gc_cpu_us` | counter | Microseconds of CPU that the collector used, on all cores |
| `rts.nonmoving_sync_us` | counter | Microseconds stopped to end a mark of the non-moving collector |
| `rts.nonmoving_mark_us` | counter | Microseconds that the non-moving collector marked, while the store ran |
| `rts.allocated_bytes` | counter | Bytes allocated |
| `rts.live_bytes` | gauge | Bytes live after the major collections of the second; unchanged without one ([Memory](#memory)) |
| `rts.heap_bytes` | gauge | Bytes that the heap holds from the system |

- **Every collection stops every thread**, the small ones too. While it is
  stopped the store answers nothing, not even `/health`, so a high
  `rts.gc_pause_percent` shows up as slow answers everywhere.
- **The executable runs with `+RTS -T`**, which GHC needs to keep these
  statistics. Without it, as in a program that uses the library, the log
  says so and there are no `rts.*` metrics.
- **The `rts.nonmoving_*` metrics** stay at zero unless the store runs
  with GHC's non-moving collector, as with `GHCRTS=--nonmoving-gc` in its
  environment. The executable uses GHC's default collector (see
  [Memory](#memory)).

The metrics of admission control ([Overload](#overload)):

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.cap.limit` | gauge | The limit on long requests, every half second while long requests run; the gauges of the controller keep their last value while none does |
| `web.cap.delay_us` | gauge | 90th percentile of the scheduler's delay in the last half second, without the collector's pauses, in microseconds |
| `web.cap.lateness_us` | gauge | The same with the collector's pauses |
| `web.cap.used` | gauge | Use of the cores that the controller sees, smoothed over two seconds, in hundredths of the capabilities |
| `web.cap.round_trip_us` | gauge | Time that a long request holds its slot, smoothed, in microseconds: the controller cuts at most once in it |
| `web.cap.overloaded` | gauge | 1 while CoDel finds the line overloaded |
| `web.cap.sojourn` | timing | Milliseconds that an admitted long request waited for its slot |
| `web.cap.refused_full` | counter | Requests refused because the line was full |
| `web.cap.refused_waited` | counter | Requests refused after waiting a second (`requestWait`) |
| `web.cap.refused_codel` | counter | Requests refused by CoDel |
| `web.requests_refused` | counter | Requests refused with `server-busy`, for any reason |
| `web.requests_running` | gauge | Long requests being answered, sent when it changes, at most once a second |
| `web.requests_waiting` | gauge | Long requests waiting for a slot, sent as `web.requests_running` |

And for each long route, named by the fixed segments of its path, such as
`address_transactions_full` or `blockchain_multiaddr`:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.cap.<route>.running` | gauge | Slots that it holds, sent as `web.requests_running` |
| `web.cap.<route>.waited` | timing | Milliseconds that a request waited for its slot |
| `web.cap.<route>.held` | timing | Milliseconds that a request held its slot, to the last byte |
| `web.cap.<route>.refused` | counter | Requests refused |

`tools/grafana/haskoin-store.json` is a Grafana dashboard for these,
read from InfluxDB as [Telegraf](https://github.com/influxdata/telegraf)
writes the samples that a store sends. It needs Telegraf's `statsd`
input with percentiles of timings and `delete_gauges = false`:
`docs/grafana.md` has the configuration, how to install the dashboard,
and what each panel's figure is made of.

### Database statistics

`/dbstats` answers the state of the RocksDB database in JSON: where its
memory goes, how big it is on disk, whether it keeps up with the writes,
and the limit of open files it runs under. Each number is an integer, in
bytes or a count, with its unit in its name. A number that RocksDB does
not give is `null`, never 0. Each part has a `text`, which says what its
numbers mean for an operator. A program reads the numbers: the texts may
change between versions. The client of haskoin-core reads it with
`GetDbStats` (a `DbStats`).

Read it in this order:

1. **Memory.** `total.memory-bytes` is what RocksDB uses outside the GHC
   heap: `total.memtable-bytes`, `total.table-reader-bytes` (the indexes
   and filters of the open table files) and `block-cache.usage-bytes`.
   The block cache fills up to `block-cache.capacity-bytes` and stays
   there. `families` says which column family holds what.
2. **Disk.** `sst-file-bytes` and `live-data-bytes` of each column family
   and of `total`: what is above the live data is data deleted or written
   over that compaction has not dropped yet. `files-per-level` counts the
   table files, level 0 first.
3. **Keeping up.** `total.pending-compaction-bytes`, `immutable-memtables`
   (more than one in a column family: flushes are behind),
   `running-compactions` and `running-flushes`, `write-stopped` and
   `delayed-write-rate-bytes-per-second` (0 when writes are not slowed
   down). The top `text` says whether anything needs attention.
4. **Limits.** `total.table-files` against `open-files-limit`, a number or
   `"unlimited"` (see [RocksDB](#rocksdb)).

A call reads some fifteen properties of each column family, and eight of
the whole database. All but two answer at once from what RocksDB keeps up
to date; the table readers and the live data walk the list of the table
files in memory, with no read of a file: about 0.3 microseconds a file,
0.9 ms for a column family of 3,000 files. The endpoint is cheap enough
to poll. It leaves out RocksDB's own report (`rocksdb.stats`),
which is text with tables and histograms whose format changes with
RocksDB. Before 3.0.0, `/dbstats` was that report in text.

A store of Bitcoin answers this, with two of its column families shown.
The texts are each on one line, as JSON has no way to continue a string:

```json
{
  "text": "The database keeps up with the writes of the store. Writes go through at full speed. Compaction has 1.1 GiB to rewrite. Running now: 1 compaction and 0 flushes.",
  "families": [
    {
      "name": "tx",
      "memtable-bytes": 67108864,
      "table-reader-bytes": 5100000000,
      "immutable-memtables": 0,
      "pending-compaction-bytes": 0,
      "live-data-bytes": 540000000000,
      "sst-file-bytes": 552000000000,
      "files-per-level": [1, 5, 52, 512, 7630],
      "estimated-keys": 1180000000,
      "text": "Column family tx: memtables 64.0 MiB, table readers (indexes and filters) 4.7 GiB. On disk, 514.0 GiB of table files in 8,200 files (1, 5, 52, 512, 7,630 by level), live data 502.9 GiB. About 1,180,000,000 keys. Nothing to compact. No full memtable waits to be flushed."
    },
    {
      "name": "addr-tx",
      "memtable-bytes": 33554432,
      "table-reader-bytes": 2400000000,
      "immutable-memtables": 1,
      "pending-compaction-bytes": 1200000000,
      "live-data-bytes": 300000000000,
      "sst-file-bytes": 310000000000,
      "files-per-level": [3, 6, 48, 470, 4100],
      "estimated-keys": 2900000000,
      "text": "Column family addr-tx: memtables 32.0 MiB, table readers (indexes and filters) 2.2 GiB. On disk, 288.7 GiB of table files in 4,627 files (3, 6, 48, 470, 4,100 by level), live data 279.3 GiB. About 2,900,000,000 keys. 1.1 GiB to compact. 1 full memtable waits to be flushed."
    }
  ],
  "total": {
    "memtable-bytes": 100663296,
    "table-reader-bytes": 7500000000,
    "immutable-memtables": 1,
    "pending-compaction-bytes": 1200000000,
    "live-data-bytes": 840000000000,
    "sst-file-bytes": 862000000000,
    "table-files": 12827,
    "estimated-keys": 4080000000,
    "memory-bytes": 8671663296,
    "text": "Memory of RocksDB outside the GHC heap: 8.0 GiB, of which memtables 96.0 MiB, table readers 6.9 GiB and block cache 1,021.3 MiB. Table files: 802.8 GiB, live data 782.3 GiB. 12,827 table files, with no limit of open files: all stay open."
  },
  "block-cache": {
    "capacity-bytes": 1073741824,
    "usage-bytes": 1071000000,
    "pinned-bytes": 2097152,
    "text": "Block cache: used 1,021.3 MiB of 1.0 GiB (99.7%), pinned by reads in progress 2.0 MiB."
  },
  "running-compactions": 1,
  "running-flushes": 0,
  "write-stopped": false,
  "delayed-write-rate-bytes-per-second": 0,
  "background-errors": 0,
  "open-files-limit": "unlimited"
}
```

### Memory

The resident memory of the store is its GHC heap plus RocksDB.

- **RocksDB:** the block cache and memtables fill up to `--block-cache-mb`
  and 256 MiB (`writeBufferBytes`), then stay there. The indexes and filters of the
  open table files come on top, about 0.9% of the database (see
  [RocksDB](#rocksdb)). `/dbstats` gives the three and their sum
  (`total.memory-bytes`, [Database statistics](#database-statistics)).
- **The heap** gives memory back to the system as soon as it no longer
  needs it. The executable is built with
  `--disable-delayed-os-memory-return` for that. Without the flag, Linux
  keeps counting returned memory as resident until it needs it, and the
  heap looks as if it never shrinks after a peak.
- **The heap collects less often**, with 64 MiB of new objects for each
  core between collections (`-A64m`), where GHC's default is 4. Every
  collection stops every thread. Measured under load on a store of mainnet
  and one of testnet, collections fell from 50 to 110 a second to 2 to 4,
  the time that the stores spent stopped fell by half (11% to 6%, and 24%
  to 14%), and the testnet store answered 19% more requests.
- **The price** is about 60 MiB more memory for each core, and pauses of
  about 30 ms where they were 2 to 4 ms. To change it, set for example
  `GHCRTS=-A16m` in the environment of the store.
- **The collector is GHC's default**, which the executable does not
  choose: in GHC 9.12 it copies. Version 1.15.1 chose the non-moving
  collector; in the same measurements it gained nothing, and with `-A64m`
  the copying one did a little better. `GHCRTS=--nonmoving-gc` selects it.
- If you build the store some other way, pass
  `+RTS -A64m --disable-delayed-os-memory-return -RTS` yourself.
- **The watch of the node's files** holds the records of the node's
  files that the store has not taken in or checked yet
  (`docs/shared-files.md`). Its first walk reads every file from the
  first that may not be left for good, which a bootstrap writes: a few
  files on a main network. A database that followed from the genesis
  block has every file walked, which on a chain of small blocks is
  hundreds of thousands of records: 95 MB at the start for 301,000
  records, given back at the next major collection. Each undo record that
  it holds is found by the checksum of the record that the database
  recorded, as well as by its count of entries, which keeps the first
  check of the store's chain linear: 208 bytes a held undo record, 80 more
  than without that index (measured on the release build, 301,000
  records, live bytes after a major collection), so about 24 MB more for
  those 301,000 records.
- **`rts.live_bytes`** is the live heap after the major collections of
  the second, and `rts.heap_bytes` what the heap holds from the system.
- **A quiet store collects as an idle program.** GHC collects the whole
  heap of a program that has had nothing to run for 0.3 s (`-I`), and
  gives back what that frees. Nothing in the store wakes more often
  than that while it has no request to answer: the web server's probes
  and its controller run only while long requests do, and the `Date` of
  the responses is made by the responses. So the garbage of the start,
  such as that of the first walk of the node's files, goes at the first
  quiet moment: on a regtest chain of 301,000 blocks a store is at
  357 MB resident ten minutes after its start, for a live heap of 5 MB
  (349 MB with `--noweb`). What remains is mostly the space for new
  objects (`-A64m` for each core, above) and RocksDB.
- **What still wakes an idle store.** Each wake that follows 0.3 s of
  quiet runs that collection again, on every core, and that is most of
  what an idle store costs: one on regtest, on 24 cores, switched
  threads about 185 times a second (71 times with `+RTS -I0`, which
  turns the idle collection off). What wakes it: the
  member's turn every two seconds and the renewal of the lease of the
  mirror, which keep its place in the fleet; the poll of RocksDB's
  stalls, every five seconds. Nothing else wakes on a
  clock: the read of the fleet's events waits in Redis until there is
  one, and the indexer of xpubs, the health check, the link to the node
  and the gauges wait for their events. `docs/concurrency.md` ("What
  still waits on a clock") lists every wait on a clock, and why.
- **A Redis that is gone ends what waits in it.** The read of the
  fleet's events and the subscriber of Redis's announcements wait without
  end. A Redis that dies closes their connection; one whose machine or
  network vanished is found by TCP keepalive, which hedis turns on, at
  the system's timing: on Linux `net.ipv4.tcp_keepalive_time`,
  `tcp_keepalive_intvl` and `tcp_keepalive_probes`, two hours of silence
  and then nine probes 75 seconds apart unless you set them shorter. The
  store has no time of its own for it.
- **A stop ends in bounded time.** The web server closes the connections
  that it still serves, streams of events included, and the keeper gives
  the keeping up waiting for Redis for one lease at most: a frozen Redis
  delays the stop of a store by a lease (ten seconds by default), and no
  more. Past it, the lease has run out, and the next store takes the
  keeping as it would have.
- **A store that is never idle** for 0.3 s collects its old generation
  only when that has doubled since the last collection. The garbage of
  its start may then stay until its requests make enough new objects;
  a store that busy needs the memory anyway.

### Logs

Logs go to standard error, one line per message, tagged with the component,
such as `[Info#Follower] Best block: ...`.

| Level | What it is for |
| --- | --- |
| Error | Something wrong with the store or its database. Alert on these |
| Warn | Something unusual that the store dealt with: the link to the node down, the price service not answering, a block taken back, the shared mempool of a fleet started again |
| Info | Milestones: start-up, the link to the node up, each new best block |
| Debug | Everything else, with `--debug`: each transaction, each request |

What the log says about the server itself, without `--debug`:

- **Health.** One line when `/health` changes: `No longer healthy: `
  with the texts of the checks that fail, such as `The database is 5
  blocks behind the best header, at height 900, more than the 3 allowed:
  ...`, as a warning, and `Healthy again`. A store that is still syncing
  says `Not healthy yet` once, which is not a warning. A store that is not
  ready yet logs each change of its phase, with the text of its check
  `preparation`.
- **Slow requests.** A warning for a request that took 5 seconds
  (`slowRequest`) or more to answer, with the request and how long it took, until
  the last byte was sent. A client or proxy that reads slowly can make a
  request slow too. A response cut short ends in `, cut short`. The stream
  of events is left out.
- **Every request**, with `--access-log`, which is off by default:
  `203.0.113.7 GET /block/best HTTP/1.1: 200 OK, 0.4 ms`. A public
  server usually has a proxy in front that keeps this log better. The
  address is the first of `X-Forwarded-For` when a proxy sent one, and
  `unix` for a client on a [Unix socket](#unix-sockets) without one.

A store that loses Redis stops, and says so in its last line:
`haskoin-store: Redis closed its connection to the store: …`.

Nothing that a client does is an error. A transaction that the node
refuses, a request with a bad parameter or for something unknown, and a
client that hangs up are all ordinary on a public server: the first is
logged as information, the others for debugging.

## Using it from Haskell

Query a running server with the client of haskoin-core
(`Haskoin.Store.WebClient`):

```haskell
{-# LANGUAGE OverloadedStrings #-}

import Data.Default (def)
import Haskoin (btc, textToAddr)
import Haskoin.Store.WebClient

main :: IO ()
main = do
  let cfg = def {net = btc} -- https://api.haskoin.com/btc/...
      Just addr = textToAddr btc "bc1q…"
  r <- apiCall cfg (GetAddrBalance addr)
  print r
```

`apiCall` answers `Right` the result or `Left` an error. `apiEvents`
listens to `/events`, and `apiEventsAfter` takes up from an event.

The tokens of Bitcoin Cash, by address and by category:

```haskell
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

import Data.Default (def)
import Haskoin (bch, hexToTxHash, textToAddr)
import Haskoin.Store.Data (SerialList (..), TokenBalance (..))
import Haskoin.Store.WebClient

main :: IO ()
main = do
  let cfg = def {net = bch}
      Just addr = textToAddr bch "bitcoincash:qz…"
      Just category = hexToTxHash "084c…93ae"
  -- the fungible tokens of each category that the address holds now
  Right (SerialList balances) <- apiCall cfg (GetAddrTokens addr)
  mapM_ (\b -> print (b.category, b.confirmedTokens + b.unconfirmedTokens)) balances
  -- the first page of the holders of a category
  Right (SerialList holders) <- apiCall cfg (GetTokenHolders category Nothing (OffsetParam 0))
  print (length holders)
```

The client appends the network name to `host`, as in the layout of
api.haskoin.com. To reach your own server, put it behind a proxy that maps
`/btc/` (or the name of your network) to it.

Or embed the indexer in your own program with `haskoin-store`:

- `withStore` starts the link to the node, the follower, the mirror of
  the mempool and the cache from a `StoreConfig`, whose `follow` (a
  `FollowNode`: `rpc`, `zmq`, `blocks` and the rest) names the node. Its
  `clocks` are the timings that no option of the command line names: give
  it `defaultClocks`, those of the program, unless the store runs against
  a node of a test that holds a few transactions.
- The functions of `Haskoin.Store.Database.Query` query the chain in its
  database in `IO`, such as `getBalance store.db addr`, and `chainRead`
  gives them as a `StoreRead`.
- The token queries of a `StoreRead` (`getAddressTokens`,
  `getTokenHolders`, `getTokenTxs` and `getTokenUnspents`) answer for the
  tokens of Bitcoin Cash. `getTokenHolders` takes the most balances of the
  chain to read, and gives `Nothing` for a page that needs more.
- Subscribe to `Store.pub` to receive `StoreEvent`s.

Every module has Haddock documentation; build it with `stack haddock`.

## Packages

Haskoin Store is two Haskell packages, each in its own repository:

- **`haskoin-store`**, this repository: the indexer, the web server and the
  executables.
- **[`haskoin-core`](https://github.com/jprupp/haskoin-core)**: the types
  of Bitcoin, the data types of the API with their JSON
  (`Haskoin.Store.Data`), the client of the API
  (`Haskoin.Store.WebClient`), and the clients of a node's JSON-RPC and
  ZeroMQ (`Haskoin.Bitcoind.Rpc`, `Haskoin.Bitcoind.Zmq`). Use it to talk
  to a Haskoin Store server from Haskell: it has no database. From its
  version 4.0.0 it holds the types and the client of the API, with the
  same module names, which were a package of their own before.

A change to the wire format is made in haskoin-core, released, and then
picked up here. haskoin-core also holds every endpoint of the API as a
value of [warpy](https://github.com/jprupp/warpy) (`Haskoin.Store.Api`):
its path, its parameters, its body, its answer and their documentation.
The client renders its requests from those values, the server of this
package makes its routes of them with
[warpy-server](https://github.com/jprupp/warpy-server), and the API
reference is generated from them, so the three cannot disagree.

## Development

This section is the short how-to. [docs/testing.md](docs/testing.md) has
the whole picture of the tests: every way the store is tested, from one
spec to the virtual machines run before a release, what each proves, and
how long it takes cold and warm.

```sh
stack build --test --no-run-tests
stack test
haskell-format                 # ormolu, the code style used here (jprupp/tools)
scripts/bench-web.sh           # load-test the API with wrk, on a made-up chain
stack bench haskoin-store:bench:haskoin-store-bench \
  --ba 'import +RTS -N4 -A64m' # time the import of full blocks
scripts/heap-profile-summary.py FILE.hp  # what grew in a heap profile
check-stack-paths              # what CI checks: no local paths in stack.yaml
scripts/install-system-libraries.sh  # the libraries of the build, on Ubuntu, Debian or Fedora
haskell-release --dry-run      # build and check a release, upload nothing
```

`haskell-format`, `check-stack-paths`, `haskell-release` and `haskell-dev`
are scripts of [jprupp/tools](https://github.com/jprupp/tools), shared by the
Haskell packages of this family. Clone that repository once and put its
folder on your `PATH`, for example in `~/.bashrc`; a terminal opened before
the change needs `source ~/.bashrc`.

```sh
git clone https://github.com/jprupp/tools.git ~/Source/tools
echo 'export PATH="$HOME/Source/tools:$PATH"' >> ~/.bashrc
```

The Stack commands build the store as it is released, with optimisation,
which takes minutes. For the time between two commits there is a faster
loop, `haskell-dev`. Run it from the top folder of haskoin-store:

```sh
haskell-dev test                     # build, then run all the tests
haskell-dev test Fleet.Redis         # the specs with Fleet.Redis in their module name
haskell-dev test Fleet.Redis Web     # the specs of several modules
haskell-dev test --match "/Haskoin.Store.Integration/Regtest Bitcoin Core/"
                                     # one path, in one process
haskell-dev test --seed 12345        # run a failure again
haskell-dev test --jobs 4            # fewer processes, to save memory
haskell-dev test --release           # the same tests on the build that is released
haskell-dev build                    # build without optimisation
haskell-dev docs                     # build the documentation and check its comments
```

`test` builds first, so a separate `build` is not needed. A run of all the
tests takes about a minute and a half on a machine of 12 cores once
everything is built, and about one minute with `--release`, though most
of them drive nodes and a Valkey in containers
([docs/testing.md](docs/testing.md) gives the figures, cold and warm).
`haskell-dev.toml` sets the count of test processes (`test-jobs`, 12, the
count measured fastest on a machine of 12 cores, and never more than a
machine has processors; `--jobs` overrides it), and names the slow spec
modules, whose groups are shared out between the processes:

- `Haskoin.Store.Integration` (`test/Haskoin/Store/IntegrationSpec.hs`),
  whose environments then run at the same time, each with its own node,
  Valkey and store in Podman;
- `Haskoin.Store.Mempool`, `Haskoin.Store.MirrorNode` and
  `Haskoin.Store.NodeAxioms`: the mirror of the mempool against Bitcoin
  Core and Bitcoin Cash Node, and what it assumes of them, a pod for
  each test;
- `Haskoin.Store.SharedNode`: a store that reads a node's files, and a
  node killed and started again, with a watch of its files beside the
  store;
- `Haskoin.Store.Start`: the start of a store on a node of the user's, a
  node shared by the examples of the same configuration;
- `Haskoin.Store.Fleet.Decide` and `Haskoin.Store.Fleet.Redis`: the
  decisions of the pool and of the cache, in the model of Redis and
  against a Redis;
- and the others that `slow-specs` of `haskell-dev.toml` lists.

A test that starts a node runs on both nodes only where what it checks is
something that the nodes do differently and the store has code for: what
each publishes over ZeroMQ, the answers of its RPC, its block and undo
files, its words for what it has already, double-spend proofs and tokens on
Bitcoin Cash Node, replacement and eviction on Bitcoin Core, how the
user's node is found and its files bootstrapped. The rest runs on Bitcoin
Core. Those differences, and the test against a real node that keeps
each, are listed in [docs/coverage.md](docs/coverage.md#what-differs-by-node).

The tests name no address or port of the machine. The nodes, Valkey, and
openssl and curl for the test of HTTPS, run in containers of
[podman-test](https://github.com/jprupp/podman-test), reached through Unix
sockets of their pods; the web servers of the store listen on Unix sockets
of their own, which the tests and the client of haskoin-core reach.
Nothing in the tests uses a Bitcoin Core or a Bitcoin Cash Node of the
machine.

When a test fails, the output gives the seed: run the
test again alone with `--seed` and `--match` on its path, which prints the
usual output of hspec.

Without a checkout or Stack, Nix can build the tests of any commit and run
them on the machine, with its rootless Podman, split into processes the
same way, with the same `--jobs`, `--match` and `--seed`:

```sh
nix run github:jprupp/haskoin-store/COMMIT#test
```

[docs/nix.md](docs/nix.md#running-the-tests) says what it builds, where it
works and how it differs from `haskell-dev test`.

A property of QuickCheck tries ten random cases at each run (the default of
the suite, set in `test/Main.hs`) unless a comment beside it says why it
needs more. What so few cases would miss, the empty case, the largest, one
past a limit, every order of a few events, is written out beside it as
examples, or as every small case. To try more for once, give
`--qc-max-success 1000` to the test binary itself: `build/spec/spec` in
the folder that `stack path --dist-dir` names.

The integration tests, and those of the fleet, need rootless Podman (see
below); without it they are pending, and the others run. Now and then a test
fails with `InsecureConnectionDenied`, an exception of the HTTP client, and
passes when run again with the same seed: its cause is not known yet, so run
such a failure again before taking it for a fault of a change.

Do not mix the two kinds of build in one folder. When no source has changed,
Stack does not see that the flags have, and keeps the objects of the other
build: a plain `stack build` or `stack test` right after `haskell-dev build`
uses code without optimisation. Only what runs from this folder uses it, such
as the tests and `stack exec haskoin-store`: a package that depends on
haskoin-store builds its own copy. After the next change to a source,
everything compiles again. `stack bench` configures the package again and
compiles it with optimisation. Never time the store with `haskell-dev`: the
benchmarks run with `stack bench`.

A release is made with `haskell-release`, once the version in
`package.yaml` is bumped, its CHANGELOG entry written and the commit pushed.
It builds and tests the package, builds the source and documentation
archives, and only if all of that works tags the commit, pushes the tag and
uploads both archives to Hackage. It uploads the documentation itself,
because `stack upload --documentation` fails here: the internal library
`integration` gets a documentation file named `haskoin-store:integration.txt`,
and Hackage refuses a colon in a file name. The script leaves the
documentation of the internal libraries out, as they are only for the tests.

A release also brings the page of the public service up to date, through the
hooks of [`release.d`](release.d/README.md), which `haskell-release` runs:
before the tag, a check that it can be done; after the upload, an agent
that edits the page from the released README and CHANGELOG, a check of its
work by plain code, and the publication. They need the maintainer's
settings file; `haskell-release --dry-run` stops without it, and
`WEBSITE=off` in it leaves the page alone.

`stack.yaml` must pin released versions, or git commits, of every
dependency. Pointing
`extra-deps` at a sibling checkout such as `../haskoin-core` is fine for
local testing, but CI rejects it.

The tests use [hspec](https://hspec.github.io/). The unit tests need no network
access. The integration tests (`Haskoin.Store.IntegrationSpec`) run regtest
chains of Bitcoin Core and Bitcoin Cash Node, and Valkey, in
[Podman](https://podman.io/) containers, and check the store against them: the
exact gap, spends and change, mempool order, multiaddr counts, reorganisations,
and that the cache answers exactly like the database on every xpub endpoint.

- The containers run through
  [podman-test](https://github.com/jprupp/podman-test), in a pod for each
  environment. The store reaches Valkey, the RPC of the node and its
  ZeroMQ messages through Unix sockets of the pod (`--redis-url unix:PATH`,
  `--node-rpc-socket`, and the node's socket of ZeroMQ given to the store
  as the library takes it, `FollowNode`), so the pod has no network, and
  environments that run at once never meet. The tests of the start
  (`Haskoin.Store.StartSpec`) run a node of the user's in a container
  whose files and sockets are at the same paths inside as outside, with
  its RPC published on a port of `127.0.0.1`.
- They are skipped if Podman cannot run containers, or if
  `PODMAN_TEST_SKIP` is set.
- The first run builds the images of the repository's Containerfiles
  (`containers/`, [docs/containers.md](docs/containers.md)), which needs
  network access: Ubuntu 26.04 pinned by digest, Valkey from a fixed
  snapshot of the Ubuntu archive, and the release archives of both nodes,
  checked against the SHA-256 hashes pinned in their Containerfiles. An
  image is built again only when its file changes. No third-party image
  is used.
- Pods are removed when the tests end, and those of a run that was killed
  by the next run. Data lives in tmpfs mounts and under `/dev/shm`, and every
  container has a memory limit.
- Set `HASKOIN_TEST_LOG=1` to print the log of the store under test.

The test suite runs with at most four cores and a 4 GiB heap, so that a
runaway test fails instead of exhausting the machine.

`package.yaml` is the source of the package description. Change it rather
than `haskoin-store.cabal`, which
[hpack](https://github.com/sol/hpack) generates.

### Looking for a leak

Run the server with a heap profile by type, which needs no profiling build,
for example `haskoin-store ... +RTS -hT -i10 -po/tmp/heap`, and summarise it
with `scripts/heap-profile-summary.py /tmp/heap.hp`: the live heap over time,
and the types of closure that grew most.

### Measurements for importing blocks

`haskoin-store-bench import [OUTPUTS [TXS [BLOCKS [CACHE_MIB [DIR]]]]]`
(`bench/Import.hs`) times the import of full blocks, in stages with the
reads made ahead, and with every read made when the rules come to it.

1. It builds a regtest database with a million unspent outputs at half a
   million addresses, closes it so that RocksDB writes it to table files,
   and copies it.
2. It imports the same blocks of 3,500 transactions into each copy, five
   of each of two kinds:
   - with inputs that spend outputs spread over the set;
   - with chains of transactions in the block, so that three inputs in
     four spend an output of the same block, as on Bitcoin mainnet today.
3. It prints milliseconds a block for each stage, and the number of keys
   and bytes of the batch of a block.

Give it the cores of the machine you care about with `+RTS -N4`, and the
allocation area of the store with `-A64m`.

`haskoin-store-bench catchup [BLOCKS [TXS [COINS [RUNS [DIR]]]]]`
(`bench/Catchup.hs`) times the import of heavy blocks from a node's files,
one on the tip after the other, as the follower takes them in:

1. It writes a made-up chain to block and undo files as a node writes
   them: blocks that make COINS coins (2,000,000), then BLOCKS blocks
   (200) of TXS transactions (3,000). Each transaction has two or three
   inputs and two or three outputs. Three inputs in ten spend an output
   of the same block, two in ten one of the ten blocks before, and the
   rest a coin of the whole set.
2. It imports the first blocks into a database opened with the store's
   default options, and copies it for each run.
3. Each run of RUNS (`f,1`) imports the heavy blocks into a copy: `f` as
   the follower does, each block found and read through the watch of the
   node's files; a number `n`, `n` blocks a batch, each read at its place.
4. It prints milliseconds a block for each stage, the blocks,
   transactions and inputs a second, and the keys and bytes written.

Run it in a slice of four cores, `+RTS -N4`, on the release build. The
files and the database are in the page cache, so a read of the database
costs CPU only: on a disk, the read of the coins that a block spends
costs more.

`haskoin-store-bench rawblock [TXS [READS [DIR]]]` (`bench/RawBlock.hs`)
imports a full block whose records are in block files written as a node
writes them, and times the raw block of `/block/:hash/raw` read from
those files (`docs/block-files.md`).

`haskoin-store-bench merge [KEYS [READS [CACHE_MIB [DIR]]]]`
(`bench/Merge.hs`) times what the merge records of blocks cost the readers
of the database: the balance of an address, for keys with no merge
record, one, three and six, each in a table file of its own, and then the
same keys once compacted.

### Measurements of the cache of xpubs

`haskoin-store-bench xpub-page [ROUNDS [SIZES]]` (`bench/XPubPage.hs`)
starts a Valkey in Podman, writes into it the entries of keys of 100,
1,000 and 5,000 used addresses as the indexer does, and reads them as a
request does: the balances alone, what a page reads first alone, and pages
of 100 transactions and of 100 unspent outputs at offset 0 and at the last
page. It does this with the pool empty, and again after a payment in the
pool to the key. It prints the median time of each read, the bytes that
Redis sent for it and the commands that Redis ran, with the time of the
scripts in Redis (`INFO commandstats`). Build it as the release build
(`stack build --bench --no-run-benchmarks`).

On a desktop of 2026, for the key of 5,000 used addresses, the balances
take 19 to 22 ms and 541 KB, of which the script runs for 10 to 11 ms in
Redis. A page of transactions or of unspent outputs takes 4.4 to 5.8 ms
and 7 to 13 KB, nearly all of it the script, at the first page and at
the last alike, with a payment in the pool or without. The bench also
says what the entry holds in Redis for each of its addresses: 111 bytes
in the hash of its addresses, 47 in their set, about 450 in its lists
and what it keeps for its outputs, and 112 in the set of the entries of
the address.

### Measurements of the web server

`scripts/bench-web.sh [BLOCKS] [DURATION] [CONNECTIONS]` runs the load-test
server of `bench/Main.hs` and measures each of a list of endpoints with
`wrk`: requests a second, latency and the server's processor time per
request. The server makes up a regtest chain of BLOCKS blocks (1,000), each
with ten transactions that pay an extended public key and a "hot" address,
and imports it into a fresh database itself, with the import that a store
runs for the blocks of its node (`Haskoin.Store.Logic.importBlock`): no node
would take a made-up chain. It then serves the chain with the store's own
web server and readers, with no node behind them, and a Redis for its fleet
(`REDIS_URL`). The script's header says what it needs and how to read the
numbers.

### Measurements of the shared mempool

`haskoin-store-bench pool-reads [ROUNDS [BATCH]]` (`bench/PoolReads.hs`)
starts a Valkey in Podman and fills it with a pool of 100,000 made-up
transactions, with the writes of the keeper in batches of BATCH (200,
`batchSize` of `Haskoin.Store.Fleet.Pool.Write`), one in ten paying a
"hot" address as an exchange's. Then it moves the tip over a block of
4,000 of them, and times the reads of a store. It prints the time of the
import, the time that a batch held Redis, the longest command (from the
slow log of Redis), the parts of the move, the memory of Redis, and the
median and worst time of ROUNDS (200) of each read. Build it as the
release build (`stack build --bench --no-run-benchmarks`), and run it
with `+RTS -A64m`, as a store runs; with `+RTS -A64m -T` it also prints
what the import allocated.

On a desktop of 2026: the import takes 6.6 to 7.3 seconds, with a batch
holding Redis for 5.4 to 5.8 ms on average and 27 to 34 ms at most (6.5 s
and 24 ms on average in batches of 1,000), and allocates 6.2 to 7.0 GB;
the marks of what changed where, for the folds that the readers keep, add
8 to 9% to the import, about 0.6 s, and 0.6 GB. The move over the block
writes ahead in 20 to 29 ms, publishes in 0.1 ms, and cleans up in 0.42 to
0.48 seconds; Redis holds 298 MB. The summary of
an ordinary address is read in 0.05 to 0.09 ms, the newest 100
transactions of the hot address in 0.24 to 0.34 ms, its whole summary, of
10,000 transactions, in 22 to 30 ms when it is folded (34 ms for the first
reader after a change, which keeps the fold) and in 0.05 ms as kept
(`docs/fleet-mempool.md`, "Folds kept for each change"). Which addresses
of a cached key the pool touches takes 0.04 ms for a key of 100
addresses and 0.45 ms for one of 10,000. For a
category of tokens moved by 5,000 transactions of the pool among 500
holders, its summary and its holders are folded in 17 to 21 ms each and
its summary read as kept in 0.06 ms, its newest 100 transactions in
0.3 ms, and the tokens of one holder in 0.12 to 0.15 ms.

### Contributing

Pull requests are welcome.

- Format the code with `haskell-format` (Ormolu, from jprupp/tools), and keep every line of
  code shorter than 120 columns.
- Put scripts in files of their own rather than embedding them: Lua for
  Redis under `src/Haskoin/Store/Fleet/lua/` or `src/Haskoin/Store/XPub/lua/`,
  shell under `scripts/`, called from CI rather than written into the
  workflow.
- Catch any error with `catchAny`, `handleAny` or `tryAny` of
  `Haskoin.Store.Exception`, and clean up with its `bracket`, `finally` and
  `onException`, not with those of `Control.Exception`. A request that
  times out and a loop that is cancelled are stopped by an exception: a
  handler for `SomeException` would take it for an error and go on, and a
  cleanup of `Control.Exception` can be cut short, with a snapshot not
  released or a gauge left too high. The module says more.
- Add tests for the behaviour you change.
- Describe the change under a new version in `CHANGELOG.md`, which follows
  [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).
- A change of the API is a change of its endpoint values in haskoin-core
  (`Haskoin.Store.Api`), which carry its documentation too; the store
  serves what they say.

## Related projects

- [haskoin-core](https://github.com/jprupp/haskoin-core) has the Bitcoin data
  types and protocol.
- [nqe](https://github.com/jprupp/nqe),
  [rocksdb-haskell-jprupp](https://github.com/jprupp/rocksdb-haskell),
  [rocksdb-query](https://github.com/jprupp/rocksdb-query) and
  [statsd-rupp](https://github.com/jprupp/statsd-rupp) provide concurrency,
  storage and metrics.

## License

Haskoin Store is released under the [MIT License](LICENSE).
