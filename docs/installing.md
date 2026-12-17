# Installing Haskoin Store

This page takes you from a Linux machine that you have just installed to Haskoin Store 3 running on it, and
answering `curl -s localhost:3000/health`. Pick a way, then follow its recipe from the top.

A store needs three programs on one machine:

- **a full node**: Bitcoin Core for Bitcoin, Bitcoin Cash Node for Bitcoin Cash. It downloads and checks the
  chain;
- **Valkey**, a small in-memory database (an open-source fork of Redis). The store keeps its shared state there;
- **the store** itself, `haskoin-store`, which reads the node's blocks, builds its own database and serves the
  HTTP API.

Every way below installs and starts all three for you; the last builds the store on the machine.

## Which way?

| Way | Suits |
| --- | --- |
| [Packages](#packages) | Debian, Ubuntu and Fedora on x86-64: `apt install` or `dnf install`; updates with the system. |
| [Podman](#podman) | Other distributions on x86-64, or one user alone. One command; updates itself. |
| [Fedora CoreOS](#fedora-coreos) | Machines of Fedora CoreOS: a Butane file, or the same script. |
| [Nix, on any Linux](#nix-on-any-linux) | Nix users on a distribution other than NixOS; no containers. |
| [NixOS](#nixos) | Machines that run NixOS. A few lines of the system's configuration. |
| [From source](#from-source-stack-or-cabal) | Ubuntu or Fedora, with Stack: you build the store. Developers. |

Each recipe ends with the store running. [Updating](#updating) and [Removing](#removing) cover every way.

## What the machine needs

A **network** here is a chain the store follows. Each way can run several at once:

| Network | What it is | Disk |
| --- | --- | --- |
| `btc` | Bitcoin | 1975 GB |
| `bch` | Bitcoin Cash | 547 GB |
| `btctest4` | Bitcoin testnet4, a public test chain | 30 GB |
| `bchtest4` | Bitcoin Cash testnet4 | 3 GB |
| `btcreg` | Bitcoin regtest: a private chain on this machine, where you make the blocks | 2 GB |
| `bchreg` | Bitcoin Cash regtest | 2 GB |

The disk figures are those that the Podman install script checks: the node's files and the store's database, with
a third added for growth. During its first build the store needs more room for a while
([bootstrap.md](bootstrap.md#what-it-needs)).

- **Processor:** x86-64 (64-bit Intel or AMD). Nix and NixOS also offer ARM (`aarch64`), untested, and there
  everything is compiled on the machine, which takes hours.
- **Memory:** for `btc`, 16 GB is comfortable and 8 GB is the least. The store's first build plans to use half
  the free memory and wants that half to be 4 GB or more ([bootstrap.md](bootstrap.md#what-it-needs)); Valkey
  takes up to 2 GB. The test networks run in a few GB.
- **Time:** the node downloads the whole chain first: hours on a test network, a day or more on Bitcoin. Then the
  store builds its database from the node's files (hours on Bitcoin). Until then `/health` answers 503 and says
  what it is waiting for. That is normal.

**For a first try**, take `btcreg`: it needs 2 GB and no download, and is ready in minutes. `bchtest4` is the
smallest public network.

## Packages

On Debian 13, Debian testing and unstable, Ubuntu 26.04 and 26.10, and Fedora 45 and Rawhide, `.deb` and `.rpm`
packages from `packages.haskoin.com` give the same pod as the script below: a package for the store of each
network, one for its Valkey, one for its node, and one for the image that holds them. Two commands add the
repository, one installs the pod:

```sh
# Debian (on Ubuntu: ubuntu.sources)
sudo install -d -m 755 /etc/apt/keyrings
sudo curl -fsSLo /etc/apt/keyrings/haskoin-store.asc https://packages.haskoin.com/keys/haskoin-store.asc
sudo curl -fsSLo /etc/apt/sources.list.d/haskoin-store.sources https://packages.haskoin.com/keys/debian.sources
. /etc/os-release && \
  sudo sed -i "s/^Suites: .*/Suites: $VERSION_CODENAME/" /etc/apt/sources.list.d/haskoin-store.sources
sudo apt update && sudo apt install haskoin-store-btc
```

```sh
# Fedora
sudo curl -fsSLo /etc/yum.repos.d/haskoin-store.repo https://packages.haskoin.com/keys/haskoin-store.repo
sudo dnf install haskoin-store-btc
```

Debian and Ubuntu start the pod and start it at every boot. Fedora starts nothing:
[packages.md](packages.md#fedora-the-pod-does-not-start-by-itself)
has the three lines that do. Check it as in [the Podman recipe](#recipe), with the new names:
`sudo journalctl -f -u haskoin-store-btc`. Another network is another package name (`haskoin-store-bch`, ...).
[packages.md](packages.md) has the rest: pre-releases, another Valkey or node, upgrading, removing, and the
warning about `apt purge`, which deletes the data.

## Podman

The node, Valkey and the store run as three containers of one **pod** (a group of containers that Podman runs
together), one pod for each network. systemd starts the pod at boot. A script installs it: it asks four
questions, writes the files and starts the pod. [pod.md](pod.md) has the details.

On Debian, Ubuntu and Fedora (the targets above), in system mode and on x86-64, the script installs the
[packages](#packages) in place of Quadlet files: it adds the key and the repository, installs `haskoin-store-NET`
for each network, and on Fedora starts the pod. A **target** is a release it knows exactly, by `ID` and
`VERSION_CODENAME` or `VERSION_ID` of `/etc/os-release`: Debian `trixie` and `forky`, Ubuntu `resolute` and
`stonking`, Fedora `45` and `46`. Mint, Rocky and the like are not targets, and nor is Fedora CoreOS: they get the
Quadlet files. User mode always gets them. A network that the script's own pod already runs stays on the Quadlet
path. The script stops and says so if the repository does not answer; it does not fall back to the other path.
Packaged pods update with `apt upgrade` or `dnf upgrade`, not by themselves, and are named as in
[packages.md](packages.md#the-packages).

### Recipe

1. **Install Podman, pasta and curl.**

   On Ubuntu 26.04 or 26.10:

   ```sh
   sudo apt-get update
   sudo apt-get install -y podman passt uidmap curl jq
   ```

   On Fedora:

   ```sh
   sudo dnf install -y podman passt curl jq
   ```

   The Quadlet path needs Podman 5.6 or newer; `podman --version` shows yours. On a target in system mode the
   packages need 5.4 and install Podman if it is missing. `jq` is only to read the answers below.

2. **Log in as the user who will run the store**, directly or over SSH. Do not use `su` or `sudo -u` to become
   that user: the pod runs under that user's own systemd, which a `su` session lacks.

3. **Run the install script:**

   ```sh
   curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-pod | bash
   ```

4. **Answer its questions.** For a pod of your own on Bitcoin, press Enter at each:

   | It asks | Type | What it means |
   | --- | --- | --- |
   | `For the whole machine (system) or for you alone (user)?` | Enter (`user`) | `system`: as root, by `sudo` |
   | `Which networks? (Enter: btc)` | Enter, or `btcreg` for a first try | It lists each network's disk need first |
   | `A user and password for the node's RPC, from this machine?` | Enter (no) | Only to call the node yourself |
   | `The pod's own Valkey, or an outside Valkey or Redis ...?` | Enter (`own`) | `outside`: [fleet.md](fleet.md) |

   When the disk looks too small, it asks whether to go on. It then downloads the image and starts the pod, and
   ends with a summary: the store's port, and the commands for its health, its log and its removal.

5. **Check that it runs:**

   ```sh
   curl -s localhost:3000/health | jq
   ```

   Bitcoin's store answers on port 3000, Bitcoin Cash on 3001, `btcreg` on 3004
   ([pod.md](pod.md#the-networks-and-their-ports) has them all). While the node downloads the chain, the answer
   has `"ok": false` and a `text` that says what the store waits for.

6. **Read the logs:**

   ```sh
   journalctl --user -f -u haskoin-btc-store   # the store; haskoin-btc-node for the node
   podman ps --pod                             # the containers and the node's health
   ```

   For a pod of the whole machine, use `sudo journalctl -u ...` and `sudo podman ps --pod`.

On `btcreg` you make the blocks. The store waits for the first ones; make 101:

```sh
podman exec haskoin-btcreg-node bitcoin-cli-btc -conf=/etc/haskoin/btcreg/bitcoin.conf \
  -datadir=/home/haskoin/.bitcoin generatetoaddress 101 mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
curl -s localhost:3004/health | jq
```

The pod starts at boot. For a pod of your own, the script turns on **lingering** (your systemd runs with nobody
logged in). If it could not, it says so; then run `sudo loginctl enable-linger "$USER"`.

A firewall treats the pod's ports as the machine's own. The node works without incoming connections; to serve the
API to other machines, open its port (Fedora: `sudo firewall-cmd --permanent --add-port=3000/tcp` and
`sudo firewall-cmd --reload`).

### Removing the pod

```sh
curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-pod \
  | bash -s -- --remove --mode user --networks btc
```

It stops the pod and removes its files. The data stays, in Podman volumes. To delete it as well:

```sh
podman volume rm haskoin-btc-node haskoin-btc-store haskoin-btc-sockets
```

On a target in system mode, `--remove` removes the network's packages, never purges them, and prints the purge
command with its warning: `apt purge` deletes the data ([packages.md](packages.md#removing-and-purging)).

### The script's flags

Each flag answers a question, which is then not asked. With all the answers given, the script runs with no
terminal: `... | bash -s -- --mode user --networks btcreg`.

| Flag | What it does |
| --- | --- |
| `--mode system` or `--mode user` | For the whole machine, or for you alone (default `user`; root: `system`) |
| `--networks "btc bch"` | The networks (default `btc`) |
| `--rpc-user NAME`, `--no-rpc-user` | An RPC user, or none ([pod.md](pod.md#the-nodes-rpc-from-this-machine)) |
| `--redis-host HOST`, `--redis-port PORT`, `--redis-password-file FILE` | An outside Valkey ([fleet.md](fleet.md)) |
| `--pod-valkey` | Back to the pod's own Valkey |
| `--pre-release` | On a target in system mode, also the repository of pre-releases ([packages.md](packages.md#pre-releases-opt-in)); never by itself |
| `--remove` | Remove the pods; the volumes, and the data, stay |
| `--dry-run` | Print what it would write and run; change nothing |
| `--no-prompt` | Ask nothing: a missing answer is an error |
| `--ignore-disk-space` | Go on when the disk looks too small |
| `--help` | The list of flags |

Run again, the script updates the files, and Enter keeps what each network has. It writes the Quadlet files
(Podman's unit files, from `quadlet/NET/` of this repository) to `~/.config/containers/systemd/`, or to
`/etc/containers/systemd/` for the whole machine, and the RPC password, when you ask for one, to
`~/.config/haskoin-store/NET-node-rpc.secret` (or `/etc/haskoin-store/`), readable by its owner only.

## Fedora CoreOS

Fedora CoreOS is a Fedora made to run containers. Its operating system is one image that updates itself as a
whole and reboots into the update (**Zincati** is the service that does it, by default as soon as an update is
ready). `/usr` cannot be written; `/etc` and `/var` can. A machine is set up once, at its first boot, by
**Ignition**, from a file that you write in **Butane**, a readable form of it. Software runs in containers, and
CoreOS's own documents show a service as a Quadlet file that Butane writes to `/etc/containers/systemd/`.

**Our packages are not for CoreOS.** Adding a package to the operating system (`rpm-ostree install`) is "strongly
discouraged" there, takes effect only after a reboot, would tie each update of the system to our repository
answering, and gives nothing that the Quadlet files do not. The script knows CoreOS (`VARIANT_ID=coreos` in
`/etc/os-release`, or any system with `/run/ostree-booted`): it never calls `dnf` or `rpm-ostree` there, and
writes the Quadlet files of the pod to `/etc/containers/systemd/`, with the image from the registry.

**At first boot, with a Butane file.** `coreos/haskoin-NET.bu`, one for each network, holds those Quadlet files
and turns on `podman-auto-update.timer`. It sets no user, no SSH key, no disk and no update hours: those are
yours. Make the Ignition file, or merge it into a configuration of your own:

```sh
butane --pretty --strict coreos/haskoin-btc.bu > haskoin-btc.ign
```

```yaml
# your own configuration: variant: fcos, version: 1.6.0
ignition:
  config:
    merge:
      - local: haskoin-btc.ign        # butane --files-dir DIR finds it
```

The machine comes up with the pod running, and nobody types a command. The example is written for the Podman of
CoreOS's stable stream (Podman 6, where a network's files are in a folder `haskoin-NET/`).

**On a machine that runs, with the script:**

```sh
curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-pod | bash
```

On CoreOS the mode question's answer in brackets is `system`. User mode works too, as user `core`. The script
takes over a pod that the Butane file made: it stops it, removes its files with `podman quadlet rm` and installs
them again, once, and says so. From then on `--rpc-user`, `--redis-host` and `--remove` work as everywhere.

- The image updates itself from the registry, daily, by `podman-auto-update.timer`. The system updates by Zincati,
  and **reboots**: the pod starts again with the machine. To choose the hours of the reboots, write a file in
  `/etc/zincati/config.d/` ([the CoreOS document](https://docs.fedoraproject.org/en-US/fedora-coreos/auto-updates/)).
- A network's data lives in `/var`: give the machine a large disk for it ([the table above](#what-the-machine-needs)).
- Do not run Docker beside Podman on CoreOS, as the CoreOS documents say.

## Nix, on any Linux

For a machine with Nix but not NixOS. Nix downloads the three programs, built by this repository's flake (its Nix
build recipe), and you run them as systemd services of the machine. The recipe below is for Bitcoin (`btc`); the
end of this section says what changes for another network. The settings are those of the pod and of the NixOS
module, which are tested.

### Recipe

Until 3.0.0 is released, write `master` in place of `v3.0.0` below. Nix then downloads everything if the commit
has a pre-release image, and otherwise builds the store itself, which takes about an hour; the libraries and the
nodes come from the binary cache (see [nix.md](nix.md), "The binary cache").

1. **Install Nix.**

   On Ubuntu 26.04 or 26.10, with the official installer, for all users:

   ```sh
   sudo apt-get update
   sudo apt-get install -y curl xz-utils jq
   sh <(curl --proto '=https' --tlsv1.2 -L https://nixos.org/nix/install) --daemon
   ```

   Then open a new terminal, so that `nix` is on your `PATH`.

   On Fedora, from its own packages. SELinux knows nothing of `/nix`, so first tell it what the folders hold: the
   daemon's socket, and the programs, libraries and files that Nix installs. Without these labels, systemd can
   neither start Nix's daemon nor the programs:

   ```sh
   sudo dnf install -y nix nix-daemon jq policycoreutils-python-utils
   sudo semanage fcontext -a -t var_run_t '/nix/var/nix/daemon-socket(/.*)?'
   sudo semanage fcontext -a -t bin_t '/nix/store/[^/]+/s?bin(/.*)?'
   sudo semanage fcontext -a -t lib_t '/nix/store/[^/]+/lib(/.*)?'
   sudo semanage fcontext -a -t etc_t '/nix/store/[^/]+/etc(/.*)?'
   sudo semanage fcontext -a -t usr_t '/nix/store/[^/]+/share(/.*)?'
   sudo restorecon -R /nix
   sudo systemctl enable --now nix-daemon.socket
   ```

2. **Turn on flakes and the project's binary cache.** The cache holds the store and the nodes ready built, so Nix
   downloads them rather than compiles them for hours. Nix checks each file against the key
   ([nix.md](nix.md#the-binary-cache)). If the cache cannot be reached, Nix compiles instead
   (`fallback = true`): an outage only means a longer build.

   ```sh
   sudo tee -a /etc/nix/nix.conf <<'EOF'
   extra-experimental-features = nix-command flakes
   extra-substituters = https://packages.haskoin.com/nix
   extra-trusted-public-keys = packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=
fallback = true
   EOF
   sudo systemctl restart nix-daemon
   ```

3. **Get the programs.** Each goes into a Nix profile of its own, a fixed path that systemd can name and that a
   later update moves to the new version:

   ```sh
   sudo -i nix build --no-link --profile /nix/var/nix/profiles/haskoin-store \
     github:jprupp/haskoin-store/v3.0.0#haskoin-store
   sudo -i nix build --no-link --profile /nix/var/nix/profiles/haskoin-bitcoind \
     github:jprupp/haskoin-store/v3.0.0#bitcoind
   sudo -i nix build --no-link --profile /nix/var/nix/profiles/haskoin-valkey \
     github:jprupp/haskoin-store/v3.0.0#valkey
   ```

   On Fedora, label the programs just installed, as step 1 told SELinux to (files that Nix adds later are not
   labelled by themselves):

   ```sh
   sudo restorecon -R /nix/store
   ```

   For Bitcoin Cash, take `#bitcoin-cash-node` in place of `#bitcoind`, in the profile `haskoin-bitcoin-cash-node`
   (and use that path in the node's unit). Nix may print "ignoring untrusted flake configuration setting": that is
   harmless, as step 2 gave it the cache.

4. **Make a user and its folders.** All three programs run as the system user `haskoin-store`, so that the store
   can read the node's files ([shared-files.md](shared-files.md#file-permissions)):

   ```sh
   sudo useradd --system --user-group --home-dir /var/lib/haskoin-store \
     --shell /usr/sbin/nologin haskoin-store
   sudo install -d -m 0755 /var/lib/haskoin-store
   sudo install -d -o haskoin-store -g haskoin-store -m 0750 \
     /var/lib/haskoin-store/btc /var/lib/haskoin-store/btc/.bitcoin
   ```

5. **Write the node's settings.** The store finds its node as `bitcoin-cli` does, in `~/.bitcoin` of its user:

   ```sh
   sudo tee /var/lib/haskoin-store/btc/.bitcoin/bitcoin.conf <<'EOF'
   [main]
   server=1
   listen=1
   port=8333
   rpcport=8332
   coinstatsindex=1
   disablewallet=1
   printtoconsole=1
   zmqpubhashblock=unix:/run/haskoin-btc-node/zmq.sock
   zmqpubsequence=unix:/run/haskoin-btc-node/zmq.sock
   txindex=0
   blockfilterindex=0
   txospenderindex=0
   peerbloomfilters=0
   peerblockfilters=0
   rest=0
   natpmp=0
   listenonion=0
   i2pacceptincoming=0
   cjdnsreachable=0
   EOF
   ```

   What the store needs of its node, line by line:

   - `server=1`: the RPC, which the store calls with the node's cookie (a password that the node writes in its
     folder at each start).
   - `zmqpub...`: the messages that the node publishes for each new block and transaction (ZeroMQ), here on a Unix
     socket. Bitcoin Core must publish `hashblock` and `sequence` ([node.md](node.md#setting-it-up)).
   - `coinstatsindex=1`: an index that the store checks its first build against
     ([bootstrap.md](bootstrap.md)).
   - No `prune` line: the node keeps every block, which the store reads from the node's files.
   - `disablewallet=1`: the store needs no wallet.

   The other lines turn off what the store does not use. To add your own, such as `dbcache=4000`, put them under
   `[main]` too ([pod.md](pod.md#what-the-pods-node-has-on-and-off) says what each is).

6. **Write Valkey's settings.** Valkey listens on a Unix socket only, and keeps nothing on disk; the store
   refuses a Valkey without the two `maxmemory` lines ([configuration.md](configuration.md#redis-the-fleet)):

   ```sh
   sudo install -d -m 0755 /etc/haskoin-store
   sudo tee /etc/haskoin-store/btc-valkey.conf <<'EOF'
   port 0
   unixsocket /run/haskoin-btc-valkey/valkey.sock
   unixsocketperm 700
   protected-mode yes
   supervised systemd
   daemonize no
   appendonly no
   save ""
   logfile ""
   dir /tmp
   maxmemory 2gb
   maxmemory-policy volatile-lru
   EOF
   ```

7. **Write the systemd units.** Three services and a target (a unit that starts and stops the three together):

   ```sh
   sudo tee /etc/systemd/system/haskoin-btc.target <<'EOF'
   [Unit]
   Description=haskoin-store on Bitcoin

   [Install]
   WantedBy=multi-user.target
   EOF

   sudo tee /etc/systemd/system/haskoin-btc-node.service <<'EOF'
   [Unit]
   Description=haskoin-store on Bitcoin: Bitcoin Core
   PartOf=haskoin-btc.target
   Wants=network-online.target
   After=network-online.target

   [Service]
   User=haskoin-store
   Group=haskoin-store
   ExecStart=/nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoind -datadir=/var/lib/haskoin-store/btc/.bitcoin
   RuntimeDirectory=haskoin-btc-node
   RuntimeDirectoryMode=0750
   TimeoutStopSec=600
   Restart=on-failure
   PrivateTmp=yes
   ProtectSystem=full
   ProtectHome=yes
   NoNewPrivileges=yes
   PrivateDevices=yes
   MemoryDenyWriteExecute=yes

   [Install]
   WantedBy=haskoin-btc.target
   EOF

   sudo tee /etc/systemd/system/haskoin-btc-valkey.service <<'EOF'
   [Unit]
   Description=haskoin-store on Bitcoin: Valkey
   PartOf=haskoin-btc.target

   [Service]
   Type=notify
   User=haskoin-store
   Group=haskoin-store
   ExecStart=/nix/var/nix/profiles/haskoin-valkey/bin/valkey-server /etc/haskoin-store/btc-valkey.conf
   RuntimeDirectory=haskoin-btc-valkey
   RuntimeDirectoryMode=0750
   Restart=on-failure
   PrivateTmp=yes
   ProtectSystem=full
   ProtectHome=yes
   NoNewPrivileges=yes
   PrivateDevices=yes
   MemoryDenyWriteExecute=yes

   [Install]
   WantedBy=haskoin-btc.target
   EOF

   sudo tee /etc/systemd/system/haskoin-btc-store.service <<'EOF'
   [Unit]
   Description=haskoin-store on Bitcoin: the store
   PartOf=haskoin-btc.target
   Wants=network-online.target
   After=network-online.target haskoin-btc-node.service haskoin-btc-valkey.service

   [Service]
   User=haskoin-store
   Group=haskoin-store
   Environment=NET=btc
   Environment=HOME=/var/lib/haskoin-store/btc
   Environment=LANG=C.UTF-8
   Environment=REDIS_URL=unix:/run/haskoin-btc-valkey/valkey.sock
   Environment=PORT=3000
   ExecStart=/nix/var/nix/profiles/haskoin-store/bin/haskoin-store
   RuntimeDirectory=haskoin-btc
   RuntimeDirectoryMode=0750
   Restart=always
   RestartSec=5
   RestartPreventExitStatus=78
   PrivateTmp=yes
   ProtectSystem=full
   ProtectHome=yes
   NoNewPrivileges=yes
   PrivateDevices=yes

   [Install]
   WantedBy=haskoin-btc.target
   EOF
   ```

   The store keeps its database in `~/.haskoin-store` of its user, here `/var/lib/haskoin-store/btc/.haskoin-store`.
   Other settings go in more `Environment=` lines ([configuration.md](configuration.md)).

8. **Start them, now and at every boot:**

   ```sh
   sudo systemctl daemon-reload
   sudo systemctl enable --now haskoin-btc-node haskoin-btc-valkey haskoin-btc-store haskoin-btc.target
   ```

9. **Check that it runs:**

   ```sh
   curl -s localhost:3000/health | jq
   sudo journalctl -f -u haskoin-btc-store     # the store; haskoin-btc-node for the node
   sudo -u haskoin-store /nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoin-cli \
     -datadir=/var/lib/haskoin-store/btc/.bitcoin getblockchaininfo
   ```

### Another network

Replace `btc` everywhere (folders, file names, units, `NET=`) with the network's name, and change:

| Network | Node (step 3) | `bitcoin.conf` (step 5) | `PORT` |
| --- | --- | --- | --- |
| `bch` | `#bitcoin-cash-node`, profile `haskoin-bitcoin-cash-node` | below | 3001 |
| `btcreg` | `#bitcoind` | below | 3004 |
| others | by chain | as `btcreg`, ports of [pod.md](pod.md#the-networks-and-their-ports) | 3002, 3003, 3005 |

A different `PORT` for each network lets several run on one machine. For Bitcoin Cash, Bitcoin Cash Node writes
its socket as `ipc://` and publishes other messages:

```ini
[main]
server=1
listen=1
port=8433
rpcport=8432
coinstatsindex=1
disablewallet=1
printtoconsole=1
doublespendproof=1
zmqpubhashblock=ipc:///run/haskoin-bch-node/zmq.sock
zmqpubhashtx=ipc:///run/haskoin-bch-node/zmq.sock
zmqpubhashds=ipc:///run/haskoin-bch-node/zmq.sock
txindex=0
peerbloomfilters=0
rest=0
natpmp=0
upnp=0
listenonion=0
```

For `btcreg`, the network's flag goes at the top and the rest in its section, listening on this machine only; add
`Environment=HOST=127.0.0.1` to the store's unit too:

```ini
regtest=1

[regtest]
server=1
listen=1
bind=127.0.0.1
port=18444
rpcport=18443
coinstatsindex=1
disablewallet=1
printtoconsole=1
zmqpubhashblock=unix:/run/haskoin-btcreg-node/zmq.sock
zmqpubsequence=unix:/run/haskoin-btcreg-node/zmq.sock
txindex=0
blockfilterindex=0
txospenderindex=0
peerbloomfilters=0
peerblockfilters=0
rest=0
natpmp=0
listenonion=0
i2pacceptincoming=0
cjdnsreachable=0
```

On `btcreg`, make 101 blocks so that the store starts:

```sh
sudo -u haskoin-store /nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoin-cli \
  -datadir=/var/lib/haskoin-store/btcreg/.bitcoin generatetoaddress 101 mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
curl -s localhost:3004/health | jq
```

The testnet4 sections are named `[testnet4]` on Bitcoin Core and `[test4]` on Bitcoin Cash Node, with
`testnet4=1` at the top ([nix.md](nix.md#the-settings-as-data)).

### Removing, with Nix

To remove, stop and delete the units, then the profiles:

```sh
sudo systemctl disable --now haskoin-btc-store haskoin-btc-valkey haskoin-btc-node haskoin-btc.target
sudo rm /etc/systemd/system/haskoin-btc-*.service /etc/systemd/system/haskoin-btc.target
sudo systemctl daemon-reload
sudo rm /nix/var/nix/profiles/haskoin-{store,bitcoind,valkey}*  # and haskoin-bitcoin-cash-node*
sudo -i nix-collect-garbage
```

The data stays in `/var/lib/haskoin-store/btc` until you delete it (`sudo rm -rf /var/lib/haskoin-store/btc`).

## NixOS

On NixOS, a module of this repository's flake makes the node, Valkey and the store services of the machine, from
a few lines of its configuration. [nixos.md](nixos.md) has every option.

### Recipe

Until 3.0.0 is released, write `master` in place of `v3.0.0` below. Nix then downloads everything if the commit
has a pre-release image, and otherwise builds the store itself, which takes about an hour; the libraries and the
nodes come from the binary cache (see [nix.md](nix.md), "The binary cache").

1. **Turn on flakes**, if the machine does not use them yet. Add this line inside
   `/etc/nixos/configuration.nix`, then rebuild:

   ```nix
   nix.settings.experimental-features = [ "nix-command" "flakes" ];
   ```

   ```sh
   sudo nixos-rebuild switch
   ```

2. **Write `/etc/nixos/flake.nix`.** If the machine has none, this is a complete one. It keeps your
   `configuration.nix`, adds the store's flake, and turns on the binary cache (the store and nodes ready built):

   ```nix
   {
     inputs = {
       nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
       haskoin-store.url = "github:jprupp/haskoin-store/v3.0.0";
     };
     outputs = { nixpkgs, haskoin-store, ... }: {
       nixosConfigurations.haskoin = nixpkgs.lib.nixosSystem {
         system = "x86_64-linux";
         modules = [
           ./configuration.nix
           haskoin-store.nixosModules.default
           {
             services.haskoin-store.binaryCache.enable = true;
           }
         ];
       };
     };
   }
   ```

   If the machine has a flake already, add the `haskoin-store` input, the module and the block to it. Do not
   write `inputs.haskoin-store.inputs.nixpkgs.follows`: the store must keep its own nixpkgs to match the cache.

3. **Rebuild once, to add the binary cache.** Nix reads it only from the next rebuild on:

   ```sh
   sudo nixos-rebuild switch --flake /etc/nixos#haskoin
   ```

4. **Turn on a network.** In the block of step 2, add a line beside the cache's (`btcreg` for a first try):

   ```nix
   services.haskoin-store.networks.btc.enable = true;
   ```

   Then rebuild again:

   ```sh
   sudo nixos-rebuild switch --flake /etc/nixos#haskoin
   ```

5. **Check that it runs:**

   ```sh
   curl -s localhost:3000/health
   sudo systemctl status haskoin-btc.target
   sudo journalctl -f -u haskoin-btc-store     # the store; haskoin-btc-node for the node
   ```

   Each network has its own port: 3000 for `btc`, 3001 for `bch`, 3004 for `btcreg`
   ([pod.md](pod.md#the-networks-and-their-ports)). The data is in `/var/lib/haskoin-store/btc`.

### Removing, on NixOS

To remove a network, delete its line and rebuild: its services stop and
go, and its data stays in `/var/lib/haskoin-store/NETWORK` until you delete it.

## From source (Stack or Cabal)

For Ubuntu 26.04 or 26.10, or Fedora 45, with Stack (a Haskell build tool) and the system's own libraries. You
build the store yourself and install it in `/usr/local/bin`. Bitcoin Core comes from its release archive, and
Valkey from the distribution. The services are the Nix recipe's, so that its steps hold here unchanged where
this recipe says so. The recipe is for Bitcoin (`btc`); [Another network](#another-network) applies as well.

### Recipe

Until 3.0.0 is released, write `master` in place of `v3.0.0` below. The build takes an hour or more: Stack
compiles the store and every library it uses.

1. **Install the system packages**: a C compiler and Git, the libraries that the build links (RocksDB,
   libsecp256k1, zlib, GMP, ncurses), and `jq` for the check at the end.

   On Ubuntu:

   ```sh
   sudo apt-get update
   sudo apt-get install -y build-essential curl git gnupg netbase xz-utils jq pkg-config \
     libffi-dev libgmp-dev libncurses-dev libnuma-dev zlib1g-dev librocksdb-dev libsecp256k1-dev
   ```

   On Fedora:

   ```sh
   sudo dnf install -y gcc gcc-c++ make perl git gnupg2 xz tar jq pkgconf-pkg-config \
     gmp-devel libffi-devel ncurses-devel numactl-devel zlib-ng-compat-devel rocksdb-devel libsecp256k1-devel
   ```

2. **Install Stack**, with its official script. It puts `stack` in `/usr/local/bin`:

   ```sh
   curl -sSfL https://get.haskellstack.org/ | sh
   ```

3. **Build the store** and copy it to `/usr/local/bin`. Stack downloads the right GHC (the Haskell compiler) by
   itself, into `~/.stack`:

   ```sh
   git clone --branch v3.0.0 https://github.com/jprupp/haskoin-store.git
   cd haskoin-store
   stack install
   sudo install -m 0755 ~/.local/bin/haskoin-store /usr/local/bin/haskoin-store
   ```

4. **Install Bitcoin Core**, version 32.1, the one that this repository's flake pins. Download its archive for
   x86-64 and the list of checksums from bitcoincore.org, check the archive against the list, and copy the two
   programs that the store needs:

   ```sh
   cd /tmp
   curl -sSfLO https://bitcoincore.org/bin/bitcoin-core-32.1/bitcoin-32.1-x86_64-linux-gnu.tar.gz
   curl -sSfLO https://bitcoincore.org/bin/bitcoin-core-32.1/SHA256SUMS
   sha256sum --ignore-missing --check SHA256SUMS
   tar -xzf bitcoin-32.1-x86_64-linux-gnu.tar.gz
   sudo install -m 0755 bitcoin-32.1/bin/bitcoind bitcoin-32.1/bin/bitcoin-cli /usr/local/bin/
   ```

   `sha256sum` must print `bitcoin-32.1-x86_64-linux-gnu.tar.gz: OK`. The list is signed
   (`SHA256SUMS.asc`); bitcoincore.org says how to check that too.

5. **Install Valkey**, and turn off the service that its package starts, since the store's own comes in step 9
   and uses its own settings. The package is `valkey-server` on Ubuntu and `valkey` on Fedora.

   On Ubuntu:

   ```sh
   sudo apt-get install -y valkey-server
   sudo systemctl disable --now valkey-server
   ```

   On Fedora, SELinux keeps the distribution's Valkey to the folders of Redis and Valkey. The label below lets it
   make its socket in the folder that the unit of step 9 gives it, `/run/haskoin-NETWORK-valkey`:

   ```sh
   sudo dnf install -y valkey policycoreutils-python-utils
   sudo systemctl disable --now valkey
   sudo semanage fcontext -a -t redis_var_run_t '/run/haskoin-[^/]+-valkey(/.*)?'
   ```

6. **Make a user and its folders**: step 4 of the [Nix recipe](#nix-on-any-linux), as it is.

7. **Write the node's settings**: step 5 of the Nix recipe, as it is.

8. **Write Valkey's settings**: step 6 of the Nix recipe, as it is.

9. **Write the systemd units**: step 7 of the Nix recipe, with these three `ExecStart=` lines in place of its
   own. The node's, in `haskoin-btc-node.service`:

   ```ini
   ExecStart=/usr/local/bin/bitcoind -datadir=/var/lib/haskoin-store/btc/.bitcoin
   ```

   Valkey's, in `haskoin-btc-valkey.service`:

   ```ini
   ExecStart=/usr/bin/valkey-server /etc/haskoin-store/btc-valkey.conf
   ```

   The store's, in `haskoin-btc-store.service`:

   ```ini
   ExecStart=/usr/local/bin/haskoin-store
   ```

10. **Start them, now and at every boot**: step 8 of the Nix recipe, as it is.

11. **Check that it runs**: step 9 of the Nix recipe, with `/usr/local/bin/bitcoin-cli` in place of
    `/nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoin-cli`.

For another network, the changes of [Another network](#another-network) apply, and its `bitcoin-cli` line takes
`/usr/local/bin/bitcoin-cli` too. For Bitcoin Cash, install Bitcoin Cash Node in step 4 from its own release
archive instead.

### Removing, from source

To remove, stop and delete the units, then the programs:

```sh
sudo systemctl disable --now haskoin-btc-store haskoin-btc-valkey haskoin-btc-node haskoin-btc.target
sudo rm /etc/systemd/system/haskoin-btc-*.service /etc/systemd/system/haskoin-btc.target
sudo systemctl daemon-reload
sudo rm /usr/local/bin/haskoin-store /usr/local/bin/bitcoind /usr/local/bin/bitcoin-cli
```

The data stays in `/var/lib/haskoin-store/btc` until you delete it (`sudo rm -rf /var/lib/haskoin-store/btc`).
Stack, the `haskoin-store` folder, `~/.stack` and the distribution's Valkey stay too; remove Valkey with
`sudo apt-get remove valkey-server` or `sudo dnf remove valkey`.

### With Cabal

Cabal builds the same package. Take step 1, a GHC of the version in `tested-with` of `package.yaml` and
`cabal-install` (for instance from GHCup), and run
`cabal install --installdir=$HOME/.local/bin --install-method=copy` where step 3 has `stack install`. Stack is the
tested way: its `stack.yaml` pins what the snapshot lacks (`extra-deps`), and until those are on Hackage a Cabal
build needs the same pins in a `cabal.project` of your own.

Other layouts, with your own node or Valkey, take `--node-rpc`, `--node-blocks`, `--redis-url` and `--net` on the
command line ([configuration.md](configuration.md)). One node can serve several stores ([fleet.md](fleet.md)).

## Updating

Updating never deletes your data. Each way below has the same five steps: see what runs, read the release notes,
update, check, and go back if something is wrong.

### Before you update

1. **See which version runs.** `/health` gives it under `service.version` (the port is 3000 for `btc`; see each
   recipe for the others):

   ```sh
   curl -s localhost:3000/health | jq .service.version
   ```

2. **Read the release notes** of each version since yours, in
   [CHANGELOG.md](https://github.com/jprupp/haskoin-store/blob/master/CHANGELOG.md). They say when a release
   needs a step of your own: new pod files, a new node, or a database that the new store cannot convert.

After an update, `/health` may say "not ready" for a while: the new store is converting its database. That is
normal; it says ok again when it has finished. If the new store cannot use the old database at all, it stops
with status 78: see [When the store refuses the database](#when-the-store-refuses-the-database).

### Updating the pod

Nothing to do: `podman-auto-update.timer`, which the script turns on, checks once a day for a new image of
Haskoin Store 3, takes it, and rolls a container back to the old image if the new one fails to start
([pod.md](pod.md#updates)). To update now, and to see what changed:

```sh
podman auto-update
curl -s localhost:3000/health | jq .service.version
```

For a pod of the machine, run them with `sudo`. A pod of the [packages](#packages) does not update itself:
`sudo apt update && sudo apt upgrade` (Fedora: `sudo dnf upgrade`) updates the packages and the image together, and
restarts the pods that run, once. Pre-releases are in
[packages.md](packages.md#pre-releases-opt-in). When the release notes say that a release changes
the pod's
files, run the install script again with the same answers. It keeps your data and your drop-ins, and restarts
only what changed.

Going back is automatic when a new store fails to start or refuses the database. To go back by hand, name the
old version's image in a drop-in of the store (`3.0.0` stands for the old version), then reload and restart:

```ini
# ~/.config/containers/systemd/haskoin-btc-store.container.d/pin.conf
# (/etc/containers/systemd/... for a pod of the machine)
[Container]
Image=ghcr.io/jprupp/haskoin-store:3.0.0
```

```sh
systemctl --user daemon-reload
systemctl --user restart haskoin-btc-store
```

Delete the drop-in, reload and restart to follow the releases again.

### Updating with Nix

Build each profile again with the new release's tag, then restart. `v3.0.1` stands for the new tag:

```sh
sudo -i nix build --no-link --profile /nix/var/nix/profiles/haskoin-store \
  github:jprupp/haskoin-store/v3.0.1#haskoin-store
sudo restorecon -R /nix/store  # on Fedora only
sudo systemctl restart haskoin-btc.target
curl -s localhost:3000/health | jq .service.version
```

Do the same for the node (`#bitcoind`, profile `haskoin-bitcoind`) and Valkey (`#valkey`, profile
`haskoin-valkey`) when the release notes say they changed. To go back one version of a profile:

```sh
sudo -i nix profile rollback --profile /nix/var/nix/profiles/haskoin-store
sudo systemctl restart haskoin-btc.target
```

### Updating on NixOS

Put the new release's tag in the `haskoin-store.url` line of `/etc/nixos/flake.nix`, then:

```sh
sudo nix flake update haskoin-store --flake /etc/nixos
sudo nixos-rebuild switch --flake /etc/nixos#haskoin
curl -s localhost:3000/health | jq .service.version
```

The rebuild updates the store, the node and Valkey together, and restarts only what changed. To go back, put the
old tag back and do the same, or go back to the whole previous system with
`sudo nixos-rebuild switch --rollback`.

### Updating from source

Build the new tag and copy it over, then restart. `v3.0.1` stands for the new tag:

```sh
cd haskoin-store
git fetch --tags
git checkout v3.0.1
stack install
sudo install -m 0755 ~/.local/bin/haskoin-store /usr/local/bin/haskoin-store
sudo systemctl restart haskoin-btc.target
curl -s localhost:3000/health | jq .service.version
```

To go back, do the same with the old tag. To update Bitcoin Core, do step 4 of the
[recipe](#from-source-stack-or-cabal) again with the new version (its number is in the address and the file
name), then restart. Valkey comes with the distribution's updates (`sudo apt-get upgrade` or `sudo dnf upgrade`);
restart `haskoin-btc-valkey` after one.

### When the store refuses the database

A new store usually converts the database of an older one by itself. When it cannot, it refuses the database,
changes nothing and stops with status 78; its log says so. The pod then goes back to the old image by itself; on
the other ways the store stays stopped. You can stay on the old version, or let the new store build its database
again from the node's files. That takes as long as the first start, and the API answers "not ready" meanwhile.

To let it rebuild, turn on "replace the old database" once:

- **Pod:** write a drop-in, then update again:

  ```ini
  # ~/.config/containers/systemd/haskoin-btc-store.container.d/replace.conf
  # (/etc/containers/systemd/... for a pod of the machine)
  [Container]
  Environment=REPLACE_OLD_DATABASE=true
  ```

  ```sh
  systemctl --user daemon-reload
  podman auto-update
  systemctl --user restart haskoin-btc-store
  ```

  For a pod of the machine, leave out `--user` and run them with `sudo`.

- **Nix or from source:** `sudo systemctl edit haskoin-btc-store`, add the two lines below, save, and run
  `sudo systemctl restart haskoin-btc-store`:

  ```ini
  [Service]
  Environment=REPLACE_OLD_DATABASE=true
  ```

- **NixOS:** add `services.haskoin-store.networks.btc.replaceOldDatabase = true;` and rebuild.

When `/health` says ok again, take the setting out (delete the drop-in, run `sudo systemctl revert
haskoin-btc-store`, or delete the line, and reload or rebuild). Left in, it would let a later update delete the
database without asking.

## Removing

Removing never deletes the data: it stays in the network's folder until you delete it. See
[Removing the pod](#removing-the-pod), [Removing, with Nix](#removing-with-nix),
[Removing, on NixOS](#removing-on-nixos) and [Removing, from source](#removing-from-source). Packages: `apt remove`
or `dnf remove` keeps the data too; `apt purge` deletes it ([packages.md](packages.md#removing-and-purging)).

## Troubleshooting

- **`/health` answers 503 for hours.** Normal at first: the node downloads the chain, then the store builds its
  database. The answer's `text` says which.
- **The install script says "your user's systemd does not answer".** Log in as that user directly or over SSH,
  not with `su` or `sudo -u`.
- **The script says Podman is too old.** The Quadlet path needs 5.6 or newer: update the distribution, or use
  [Nix](#nix-on-any-linux).
- **The script says "no release is published yet".** The repository of the packages has no release. Run it with
  `--pre-release`, or wait.
- **A pod of your own does not start at boot.** Run `sudo loginctl enable-linger "$USER"`.
- **The store's log says Redis has no `maxmemory`, or the wrong policy.** Add the two lines of
  [configuration.md](configuration.md#redis-the-fleet) to Valkey's settings.
- **The store's log says it cannot read the node's files.** Run the store as the node's user
  ([shared-files.md](shared-files.md#file-permissions)).
- **The store's log says the node lacks ZeroMQ topics.** Add the lines that the log gives to `bitcoin.conf`
  ([node.md](node.md#setting-it-up)).
- **The store stops with status 78.** It found a database of another version: see
  [When the store refuses the database](#when-the-store-refuses-the-database).
- **Nix compiles for hours.** The binary cache is not in `/etc/nix/nix.conf`, or the machine is ARM. A commit of
  `master` without a pre-release image builds the store itself, about an hour, and nothing else.
- **On Fedora, `nix-daemon.socket` fails with "Permission denied", or the units fail with `203/EXEC`.** SELinux
  refuses what has no label in `/nix`. Run the `semanage` lines of step 1 of [Nix, on any Linux](#nix-on-any-linux)
  if you skipped them, then `sudo restorecon -R /nix`.

[monitoring.md](monitoring.md#health) explains each check of `/health`; [pod.md](pod.md#logs-and-health) has
more commands for a pod.
