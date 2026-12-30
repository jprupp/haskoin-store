# Installing Haskoin Store

This page takes you from a Linux machine that you have just installed to Haskoin Store 3 running on it, and
answering `curl -s localhost:3000/health`. Pick a way, then follow its recipe from the top.

A store needs three programs on one machine:

- **a full node**: Bitcoin Core for Bitcoin, Bitcoin Cash Node for Bitcoin Cash. It downloads and checks the
  chain;
- **Valkey**, a small in-memory database (an open-source fork of Redis). The store keeps its shared state there;
- **the store** itself, `haskoin-store`, which reads the node's blocks, builds its own database and serves the
  HTTP API.

Every way installs and starts all three, or uses a node and a Valkey that you already run
([An outside Valkey or node](#an-outside-valkey-or-node)).

**Two sets of names.** The packages of Debian, Ubuntu and Fedora name a network's units `haskoin-store-btc` (the
store) and `haskoin-store-btc-pod`, as package names must start with the program's name. Every other way names them
`haskoin-btc-store`, `haskoin-btc-node` and `haskoin-btc` (the pod, or the target of the services). The installer
prints the names that it used.

## Which way?

| Way | Suits |
| --- | --- |
| [The installer](#the-installer) | Any distribution on x86-64, Fedora CoreOS and openSUSE MicroOS too. One line. |
| [Nix](#nix) | Any distribution, with no containers. One line too. |
| [NixOS](#nixos) | Machines that run NixOS: a few lines of the system's configuration. |
| [From source](#from-source) | Developers: you build the store, a script does the rest. |

[Updating](#updating) and [Removing](#removing) give each way's command in one table.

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

The disk figures are those that the installer checks: the node's files and the store's database, with a third
added for growth. During its first build the store needs more room for a while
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

## The installer

The node, Valkey and the store run as three containers of one **pod** (a group of containers that Podman runs
together), one pod for each network, started by systemd at boot. The installer asks which networks, and which
drive holds the node's block files and which holds the store's database (Enter keeps Podman's own volumes). It
installs Podman if it is missing, and starts the pods. [pod.md](pod.md) has the details.

What it installs depends on the system:

- **Debian 13 and later, Ubuntu 26.04 and later, Fedora 45 and later**: the [packages](#packages-by-hand) (`.deb`
  or `.rpm`), which update with the system. They need Podman 5.4, which these systems have.
- **Other distributions**: Podman's unit files (Quadlet files), which need Podman 5.6 or newer; the pod updates
  when you say ([Updating](#updating)).
- **Fedora CoreOS and openSUSE MicroOS**: the same files, and no package (see their sections below).

### Recipe

1. **Run the installer**, as a user who may use `sudo`, and press Enter at its questions (`btc`, then the
   default place for the data), or type `btcreg` for a first try. To put the node's files and the store's
   database on other drives, pick each from the list, or type its mount point:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-pod | bash
   ```

   Until 3.0.0 is published, Debian, Ubuntu and Fedora stop with "no release is published yet; use
   --pre-release": add it, as `... | bash -s -- --pre-release`. The installer ends with a summary: the store's
   port, and the commands for its health, its log and its removal. On `btcreg` it also gives the command that
   makes the first 101 blocks, which the store waits for.

2. **Check that it runs:**

   ```sh
   curl -s localhost:3000/health
   ```

   Bitcoin's store answers on port 3000, Bitcoin Cash on 3001, `btcreg` on 3004
   ([pod.md](pod.md#the-networks-and-their-ports) has them all). While the node downloads the chain, the answer
   says `degraded` and what the store waits for.

A firewall treats the pod's ports as the machine's own. The node works without incoming connections; to serve the
API to other machines, open its port (Fedora: `sudo firewall-cmd --permanent --add-port=3000/tcp`, then
`sudo firewall-cmd --reload`).

**For you alone (user mode).** `--mode user` runs the pods under your own user, with Podman's files in
`~/.config/containers/systemd/`, on any distribution with Podman 5.6 (not Debian 13, which has 5.4). Log in as that
user directly or over SSH, not with `su` or `sudo -u`: the pods run under that user's own systemd. The installer
turns on **lingering** (your systemd runs with nobody logged in), so the pods start at boot.

### The installer's flags

Run again, the installer updates the files and keeps what each network has, including the drives. With
`--networks` given it asks nothing, and runs with no terminal: `... | bash -s -- --networks btcreg`. Give
`--node-drive` and `--store-drive` then to choose the drives without a terminal.

| Flag | What it does |
| --- | --- |
| `--mode system` or `--mode user` | For the whole machine (default), or for you alone |
| `--networks "btc bch"` | The networks (default `btc`) |
| `--node-drive PATH` | The drive (or folder) of the node's block files (default: Podman's volumes) |
| `--store-drive PATH` | The drive (or folder) of the store's database (default: Podman's volumes) |
| `--rpc-user NAME`, `--no-rpc-user` | A user and password for the node's RPC, or none ([pod.md](pod.md#the-nodes-rpc-from-this-machine)) |
| `--outside`, `--no-outside` | Each network's [outside Valkey or node](#an-outside-valkey-or-node), or the pod's own again |
| `--pre-release` | The packages' pre-releases too ([packages.md](packages.md#pre-releases-opt-in)) |
| `--remove` | Remove the pods; the data stays |
| `--dry-run` | Print what it would write and run; change nothing |
| `--no-prompt` | Ask nothing: a missing answer is an error |
| `--ignore-disk-space` | Go on when the disk looks too small |
| `--help` | The list of flags |

### Packages, by hand

The installer does these steps itself on Debian, Ubuntu and Fedora. To do them by hand, on Debian or Ubuntu:

1. **Add the repository.** One file holds it and its key:

   ```sh
   . /etc/os-release && sudo curl -fsSLo /etc/apt/sources.list.d/haskoin-store.sources \
     "https://packages.haskoin.com/keys/$ID-$VERSION_CODENAME.sources"
   ```

2. **Install the network's package**; it starts the pod, now and at every boot:

   ```sh
   sudo apt update && sudo apt install haskoin-store-btc
   ```

3. **Check:** `curl -s localhost:3000/health`, and the log with `sudo journalctl -f -u haskoin-store-btc`.

On Fedora:

1. **Add the repository:**

   ```sh
   sudo curl -fsSLo /etc/yum.repos.d/haskoin-store.repo https://packages.haskoin.com/keys/haskoin-store.repo
   ```

2. **Install the network's package.** On Fedora a package starts nothing:

   ```sh
   sudo dnf install haskoin-store-btc
   ```

3. **Start the pod, now and at every boot:**

   ```sh
   sudo mkdir -p /etc/containers/systemd/haskoin-store-btc.pod.d
   printf '[Install]\nWantedBy=multi-user.target\n' \
     | sudo tee /etc/containers/systemd/haskoin-store-btc.pod.d/10-boot.conf
   sudo systemctl daemon-reload && sudo systemctl start haskoin-store-btc-pod
   ```

4. **Check:** `curl -s localhost:3000/health`, and the log with `sudo journalctl -f -u haskoin-store-btc`.

Another network is another package (`haskoin-store-bch`, ...). [packages.md](packages.md) has the rest:
pre-releases, upgrading, and the warning about `apt purge`, which deletes the data.

### Fedora CoreOS

Fedora CoreOS is a Fedora made to run containers. Its system is one image that updates itself and reboots into the
update (**Zincati** does it). `/usr` cannot be written. A machine is set up at its first boot by **Ignition**, from
a file written in **Butane**, a readable form of it. Packages are not for CoreOS: the installer never calls `dnf`
or `rpm-ostree` there, and writes the pod's Quadlet files to `/etc/containers/systemd/`.

**At first boot, with a Butane file.** `coreos/haskoin-NET.bu`, one for each network, holds the Quadlet files. It
sets no user, SSH key, disk or update hours: those are yours.

1. **Make the Ignition file**, or merge it into a configuration of your own (`variant: fcos`, `version: 1.6.0`,
   with `ignition: config: merge: - local: haskoin-btc.ign`):

   ```sh
   butane --pretty --strict coreos/haskoin-btc.bu > haskoin-btc.ign
   ```

2. **Boot the machine with it.** It comes up with the pod running.

**On a machine that runs:** [the installer's recipe](#recipe), as user `core`. It takes over a pod that the Butane
file made (the first time, it installs the files again, and says so).

The system reboots for its own updates, and the pod starts again with the machine. To choose the hours of the reboots,
see [Zincati's settings](https://docs.fedoraproject.org/en-US/fedora-coreos/auto-updates/). The pod does not update
itself ([pod.md](pod.md#updates)). Give the machine a large disk for `/var`, where the data lives. Do not run Docker
beside Podman.

### openSUSE MicroOS

MicroOS is openSUSE's system made to run containers: its root is read only, changed only by
`transactional-update`, and it updates itself and reboots (`transactional-update.timer`, `rebootmgr`). A machine is
set up at its first boot by **Combustion**, a shell script. As on CoreOS, the installer writes the pod's Quadlet
files and installs no package.

**At first boot, with Combustion.** `microos/haskoin-NET.combustion`, one for each network, installs Podman if the
image lacks it and writes the Quadlet files. Users and SSH keys are yours to add to it.

1. **Put the script on the first-boot drive:** copy it to `combustion/script` on a drive labelled `combustion`, or
   give it to QEMU or libvirt as `-fw_cfg name=opt/org.opensuse.combustion/script,file=haskoin-btc.combustion`.
2. **Boot the machine.** It comes up with the pod running.

**On a machine that runs:** [the installer's recipe](#recipe). If Podman is missing, it stops and says
`sudo transactional-update pkg install podman passt`, then a reboot.

## An outside Valkey or node

The installer's pod has its own node and Valkey. To use a node or a Valkey that runs on the machine already, set
them up by this recipe, then give them to the installer with `--outside`. The example is a Bitcoin node and a Valkey
of the store's own on the same machine, as systemd services (Fedora; on Debian and Ubuntu the package is
`valkey-server` and the firewall is `ufw`). Take steps 1, 4, 5 and 6 for an outside Valkey alone, steps 2 to 6 for
an outside node alone.

- **Valkey.** The store's keys start with the network's name, so stores of several networks may share one Valkey.
  Stores of one network on one Valkey form a [fleet](fleet.md). A Valkey shared with other programs evicts their
  keys too (`volatile-lru`): give the store its own, unless it is a fleet.
- **The address.** Inside a pod, the machine is `host.containers.internal`. For a pod of the machine (system mode)
  that is `10.88.0.1`, the gateway of Podman's network `10.88.0.0/16`; for a pod of your own (user mode) it is
  `169.254.1.2`, which reaches services on the machine's own address, not on the loopback. Podman makes its
  network only when a container runs, so Valkey and the node's RPC listen on every address (`0.0.0.0`), and the
  firewall keeps them to the pods. ZeroMQ is the exception: the store connects to the address that the node names,
  and takes `0.0.0.0` for its own loopback, so the node publishes on the machine's own address (`192.0.2.10`
  below; `hostname -I` lists yours). The recipe is written for a pod of the machine; with a pod of your own, an
  outside node is not tested.

1. **Valkey.** Install it, and run an instance of the store's own beside the system's: its settings in
   `/etc/haskoin-store/valkey.conf`, its data in `/var/lib/haskoin-store/valkey`, its log in
   the journal, its own unit `haskoin-store-valkey`. Nothing of the system's Valkey
   (`/etc/valkey`, `/var/lib/valkey`, the service `valkey`) is read or changed; the package
   brings the program and the user `valkey`.

   ```sh
   sudo dnf install -y valkey
   sudo systemctl disable --now valkey        # the package's own instance, not used here
   sudo install -d -m 0755 /etc/haskoin-store
   openssl rand -hex 32 | sudo tee /etc/haskoin-store/valkey.secret > /dev/null
   sudo chmod 600 /etc/haskoin-store/valkey.secret
   sudo install -m 0640 -g valkey /dev/null /etc/haskoin-store/valkey.conf
   printf '%s\n' 'bind 0.0.0.0' "requirepass $(sudo cat /etc/haskoin-store/valkey.secret)" 'maxmemory 2gb' \
     'maxmemory-policy volatile-lru' 'save ""' 'appendonly no' 'supervised systemd' \
     'dir /var/lib/haskoin-store/valkey' 'logfile ""' \
     | sudo tee /etc/haskoin-store/valkey.conf > /dev/null
   sudo tee /etc/systemd/system/haskoin-store-valkey.service > /dev/null <<'EOF'
   [Unit]
   Description=haskoin-store: Valkey
   [Service]
   Type=notify
   User=valkey
   ExecStart=/usr/bin/valkey-server /etc/haskoin-store/valkey.conf
   StateDirectory=haskoin-store/valkey
   StateDirectoryMode=0700
   Restart=on-failure
   [Install]
   WantedBy=multi-user.target
   EOF
   sudo systemctl daemon-reload && sudo systemctl enable --now haskoin-store-valkey
   ```

   (On Debian and Ubuntu the package is `valkey-server` and the unit is `valkey-server`.)
   Its log: `sudo journalctl -u haskoin-store-valkey`.

2. **The node**, from Bitcoin Core's release archive (checked as bitcoincore.org says), in `/usr/local/bin`, under
   its own user, with its data in `/srv/haskoin/btc`. Fedora's packaged `bitcoind` (`bitcoin-core-server`) runs
   confined by SELinux and cannot share its files with a container: use the archive. Its `bitcoin.conf` (the
   `rpcauth` line from the archive's `share/rpcauth/rpcauth.py haskoin-store`, which prints the password too):

   ```ini
   server=1
   disablewallet=1
   rpcauth=haskoin-store:SALT$HASH
   rpcbind=0.0.0.0
   rpcallowip=127.0.0.1
   rpcallowip=10.88.0.0/16
   zmqpubhashblock=tcp://192.0.2.10:28332
   zmqpubsequence=tcp://192.0.2.10:28332
   ```

   and a unit that runs `/usr/local/bin/bitcoind -conf=/srv/haskoin/btc/bitcoin.conf -datadir=/srv/haskoin/btc`
   as user `bitcoin`. Bitcoin Cash Node publishes `hashtx` in place of `sequence`
   ([README](../README.md#the-node)).

3. **The blocks folder.** The store's container reads it as user 1001, with no other rights, and the node writes
   its files for itself alone. As root, let user 1001 read the folder and the files the node will write there, and,
   under SELinux, give it the label that containers may read:

   ```sh
   B=/srv/haskoin/btc/blocks
   setfacl -m u:1001:--x /srv/haskoin /srv/haskoin/btc
   setfacl -m u:1001:r-x,d:u::rwx,d:g::---,d:u:1001:r-x,d:m::r-x,d:o::--- "$B"
   find "$B" -maxdepth 1 -type f -print0 | xargs -0 -r setfacl -m u:1001:r--
   setfacl -m u:1001:r-x "$B/index"
   # under SELinux (Fedora) only:
   semanage fcontext -a -t container_ro_file_t "$B(/.*)?" && restorecon -R "$B"
   ```

   In user mode the container's user 1001 is another number on the machine: your first subordinate user ID plus
   1000 (`echo $(( $(grep "^$USER:" /etc/subuid | cut -d: -f2) + 1000 ))`). Write that in place of 1001. On NFS,
   none of this: the export squashes the clients to the node's user ([fleet.md](fleet.md)), and under SELinux
   `setsebool -P virt_use_nfs 1` (not tested).

4. **The firewall.** Valkey and the node's RPC have no guard but their passwords, and ZeroMQ none. Open the ports
   to the pods only, never to the local network. With firewalld (Fedora):

   ```sh
   for p in 6379 8332 28332; do
     r="rule family=ipv4 source address=10.88.0.0/16 port port=$p protocol=tcp accept"
     sudo firewall-cmd --permanent --zone=public --add-rich-rule="$r"
   done
   sudo firewall-cmd --reload
   ```

   With ufw: `sudo ufw allow from 10.88.0.0/16 to any port 6379 proto tcp`, and the same for 8332 and 28332.

5. **The file.** Write `/etc/haskoin-store/btc.env` (user mode: `~/.config/haskoin-store/btc.env`), readable by
   its owner only, with the lines of what is outside (the passwords of steps 1 and 2):

   ```sh
   sudo install -d /etc/haskoin-store
   sudo install -m 600 /dev/null /etc/haskoin-store/btc.env
   sudo tee /etc/haskoin-store/btc.env > /dev/null << 'EOF'
   REDIS_URL=redis://:VALKEY_PASSWORD@host.containers.internal:6379
   NODE_RPC=http://haskoin-store:RPC_PASSWORD@host.containers.internal:8332/
   NODE_BLOCKS=/srv/haskoin/btc/blocks
   EOF
   ```

   `NODE_RPC` and `NODE_BLOCKS` go together. Each network needs its own node, and so its own file.

6. **The installer**, with `--outside`:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-pod \
     | bash -s -- --networks btc --outside
   ```

   It checks the file and that the container may read the blocks, then removes the pod's own Valkey or node and
   gives the store yours. `--no-outside` gives the pod its own again; stop a node of your own on the same
   machine first, since the pod's node takes the same RPC port there. [Nix](#nix) and
   [from source](#from-source) take the same file and `--outside`, with `127.0.0.1` in place of
   `host.containers.internal`, and no firewall step; there the store runs as user `haskoin-store`, which takes the
   place of 1001 in step 3. On NixOS, the module's options `redis`, `node.rpc`, `node.blocks` and
   `environmentFile` take them ([nixos.md](nixos.md)).

## Nix

For a machine with Nix but not NixOS, with no containers. The native installer installs Nix on Fedora, Debian and
Ubuntu from their own packages (on Fedora `nix` and `nix-daemon`, with SELinux left on: the installer labels
`/nix/store` so that systemd may run the services from it). It installs Git too if the machine lacks it, downloads the
node, Valkey and the store built by the flake of [jprupp/haskoin](https://github.com/jprupp/haskoin), and runs them as
systemd services: `haskoin-btc.target` and its units `haskoin-btc-node`, `haskoin-btc-valkey` and `haskoin-btc-store`.
The data is in `/var/lib/haskoin-store/btc`, unless the installer is given other drives
(`--node-drive`, `--store-drive`): it then bind-mounts those folders there. Each network's Valkey keeps its settings in
`/etc/haskoin-store/btc-valkey.conf`, its data in `/var/lib/haskoin-store/btc-valkey`; it logs to the journal
(`journalctl -u haskoin-btc-valkey`). The system's own Valkey, if you install it, is not touched and does not
interfere (it keeps `/etc/valkey` and `/var/lib/valkey`).

1. **On another distribution only, install Nix** with its official installer, then open a new terminal:

   ```sh
   sh <(curl -L https://nixos.org/nix/install) --daemon
   ```

2. **Run the native installer:**

   ```sh
   curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-native \
     | sudo bash -s -- --nix --networks btc
   ```

   Until 3.0.0 is published, add `--version master`; Nix then builds the store itself if that commit has no
   pre-release in the binary cache, which takes about an hour. `--node-drive` and `--store-drive` put the node's
   files and the store's database on other drives. The summary gives the log command and, on
   `btcreg`, the command that makes the first 101 blocks.

3. **Check:** `curl -s localhost:3000/health`, and the log with `sudo journalctl -f -u haskoin-btc-store`.

## NixOS

On NixOS, a module of the flake of [jprupp/haskoin](https://github.com/jprupp/haskoin) makes the node, Valkey and the
store services of the machine. [nixos.md](nixos.md) has every option. Until 3.0.0 is released, leave out
`&ref=refs/tags/haskoin-store-v3.0.0` below: that is `master`. Nix fetches the flake with Git.

1. **Turn on flakes**, if the machine does not use them yet: add this line inside
   `/etc/nixos/configuration.nix`, then run `sudo nixos-rebuild switch`:

   ```nix
   nix.settings.experimental-features = [ "nix-command" "flakes" ];
   ```

2. **Write `/etc/nixos/flake.nix`.** If the machine has none, this is a complete one. It keeps your
   `configuration.nix`, adds the store's flake, turns on the binary cache (the store and nodes ready built) and a
   network (`btcreg` for a first try):

   ```nix
   {
     inputs = {
       nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
       haskoin-store.url = "git+https://github.com/jprupp/haskoin?submodules=1&ref=refs/tags/haskoin-store-v3.0.0";
     };
     outputs = { nixpkgs, haskoin-store, ... }: {
       nixosConfigurations.haskoin = nixpkgs.lib.nixosSystem {
         system = "x86_64-linux";
         modules = [
           ./configuration.nix
           haskoin-store.nixosModules.default
           {
             services.haskoin-store.binaryCache.enable = true;
             services.haskoin-store.networks.btc.enable = true;
           }
         ];
       };
     };
   }
   ```

   If the machine has a flake already, add the input, the module and the block to it. Do not write
   `inputs.haskoin-store.inputs.nixpkgs.follows`: the store keeps its own nixpkgs, to match the cache.

3. **Rebuild.** The cache is in the system's settings only after this rebuild, so give it this once on the command
   line:

   ```sh
   sudo nixos-rebuild switch --flake /etc/nixos#haskoin \
     --option extra-substituters https://packages.haskoin.com/nix \
     --option extra-trusted-public-keys packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=
   ```

4. **Check:** `curl -s localhost:3000/health`, and the log with `sudo journalctl -f -u haskoin-btc-store`. The data
   is in `/var/lib/haskoin-store/btc`.

## From source

For Ubuntu 26.04 or later, or Fedora 45 or later, with Stack (a Haskell build tool) and the system's own
libraries. You build the store; the native installer adds the node from its release archive, Valkey from the
distribution, and the services of [Nix](#nix). Until 3.0.0 is released, leave out `--branch haskoin-store-v3.0.0`
below, and add `--version master` to the native installer. The build takes an hour or more.

1. **Install the system packages**: a C compiler, Git, and the libraries that the build links.

   On Ubuntu:

   ```sh
   sudo apt-get update
   sudo apt-get install -y build-essential curl git netbase xz-utils pkg-config \
     libffi-dev libgmp-dev libncurses-dev libnuma-dev zlib1g-dev libsecp256k1-dev
   ```

   On Fedora:

   ```sh
   sudo dnf install -y gcc gcc-c++ make perl git xz tar pkgconf-pkg-config \
     gmp-devel libffi-devel ncurses-devel numactl-devel zlib-ng-compat-devel libsecp256k1-devel
   ```

2. **Install Stack**, with its official script:

   ```sh
   curl -sSfL https://get.haskellstack.org/ | sh
   ```

3. **Build the store** and copy it to `/usr/local/bin`. It is built from
   [jprupp/haskoin](https://github.com/jprupp/haskoin), which has the store and its libraries as submodules. Stack
   downloads the right GHC (the Haskell compiler) by itself:

   ```sh
   git clone --branch haskoin-store-v3.0.0 --recurse-submodules https://github.com/jprupp/haskoin.git
   cd haskoin
   stack install haskoin-store
   sudo install -m 0755 ~/.local/bin/haskoin-store /usr/local/bin/haskoin-store
   ```

4. **Run the native installer** with your store:

   ```sh
   sudo repos/haskoin-store/scripts/install-native --store /usr/local/bin/haskoin-store --networks btc
   ```

5. **Check:** `curl -s localhost:3000/health`, and the log with `sudo journalctl -f -u haskoin-btc-store`.

Stack is the supported way to build from source, besides Nix, the packages and the Podman pod. Cabal is not
supported: whoever builds with it is on their own. Other layouts take `--node-rpc`, `--node-blocks`,
`--redis-url` and `--net` on the store's command line ([configuration.md](configuration.md)).

## Updating

An update keeps the node's chain and your settings. The store's own database is built again when a release changes
its layout: a pod then deletes the old one without asking, and any other store stops until you choose
([When the store refuses the database](#when-the-store-refuses-the-database)). Before you update, see which version
runs (`curl -s localhost:3000/health | jq .service.version`) and read the release notes of each version since yours in
[CHANGELOG.md](https://github.com/jprupp/haskoin-store/blob/master/CHANGELOG.md): they say when a release needs a
step of your own.

| Way | How |
| --- | --- |
| The installer, packages | `sudo apt update && sudo apt upgrade`, or `sudo dnf upgrade` |
| The installer, elsewhere | `sudo podman auto-update`; a new series: the installer again ([pod.md](pod.md#updates)) |
| Nix | Run the native installer again, as in its recipe |
| NixOS | The new tag in `/etc/nixos/flake.nix`, then the two commands below |
| From source | Build the new tag (step 3), then `sudo repos/haskoin-store/scripts/install-native` |

On NixOS:

```sh
sudo nix flake update haskoin-store --flake /etc/nixos
sudo nixos-rebuild switch --flake /etc/nixos#haskoin
```

When the release notes say that a release changes the pod's files, run the installer again: it keeps your volumes
and drop-ins, and restarts only what changed.

To go back: on NixOS, `sudo nixos-rebuild switch --rollback`; with Nix or from source, run the native installer with
`--version` and the old tag. For a pod of Podman's files,
[pod.md](pod.md#updates) shows how to pin the old image; for the packages, see
[packages.md](packages.md#upgrading-and-going-back). **From 4.0.0 to an earlier version, delete the store's database
first** ([Going back to a version before 4.0.0](#going-back-to-a-version-before-400)).

After an update, `/health` may say "not ready" for a while: the new store is building its database.
That is normal. The database of 4.0.0 is a folder of flat files, where that of 3.0.0 is RocksDB: it is built again
from the node's files, hours on Bitcoin ([CHANGELOG](../CHANGELOG.md)). When a pod gets 4.0.0 depends on how it was
installed:

- **From the packages** (Debian, Ubuntu, Fedora): with the next `apt upgrade` or `dnf upgrade`. To stay on 3.x, hold
  the packages back before that ([packages.md](packages.md#staying-on-a-version)).
- **From Podman's files** (other systems, and `--mode user`): not from `podman auto-update`, which follows the newest
  release of the series 3, but when you run the installer of a release whose files name the new series
  ([pod.md](pod.md#updates)).

### When the store refuses the database

No store converts a database of another version. What it does with one:

- **An older database, with Nix, from source or on NixOS:** the store refuses it, changes nothing and stops with
  status 78; its log says so. It stays stopped until you choose, as below.
- **An older database, in a pod:** the store deletes it and builds a new one from the node's files, without asking,
  since the pod's files set `REPLACE_OLD_DATABASE=true`. The pod does not go back to the old image by itself. To
  stay on the version that you have, hold the packages back ([packages.md](packages.md#staying-on-a-version)) or pin
  the image ([pod.md](pod.md#updates)) before you update.
- **A newer database**, as after going back to an older store: a store of 4.0.0 or later refuses it, whatever the
  setting. Run the newer store again, or delete the database. An earlier store does not refuse the database of 4.0.0:
  see [below](#going-back-to-a-version-before-400).

To let a store with Nix, from source or on NixOS build its database again, turn on "replace the old database" once.
That takes as long as the first start, and the API answers "not ready" meanwhile.

- **Nix or from source:** `sudo systemctl edit haskoin-btc-store`, add the two lines below, save, and run
  `sudo systemctl restart haskoin-btc-store`:

  ```ini
  [Service]
  Environment=REPLACE_OLD_DATABASE=true
  ```

- **NixOS:** add `services.haskoin-store.networks.btc.replaceOldDatabase = true;` and rebuild.

When `/health` says ok again, take the setting out (run `sudo systemctl revert haskoin-btc-store`, or delete the
line and rebuild). Left in, it would let a later update delete the database without asking.

### Going back to a version before 4.0.0

3.0.0 and earlier do not know the database of 4.0.0. They do not refuse it: they find no database of their own, and
build a RocksDB one in the same folder, beside the files of 4.0.0, which stay and take their room (500 to 700 GB for
the new one on Bitcoin). So delete the database of 4.0.0 before the older store starts. The older store builds its
own from the node's files, hours on Bitcoin, and `/health` says "not ready" meanwhile.

- **Nix, from source or NixOS:** stop the store and delete its folder `db`, then go back as above:

  ```sh
  sudo systemctl stop haskoin-btc-store
  sudo rm -rf /var/lib/haskoin-store/btc/.haskoin-store/btc/db
  ```

- **A pod of Podman's files:** stop the pod and delete the store's volume, then pin the old image
  ([pod.md](pod.md#updates)).
- **The packages:** the commands are in [packages.md](packages.md#upgrading-and-going-back).

## Removing

Removing never deletes the data: it stays until you delete it.

| Way | How | The data stays in |
| --- | --- | --- |
| The installer | Its line with `--remove` (below) | Podman volumes; it prints how to delete them |
| Packages | `sudo apt remove haskoin-store-btc`, or `sudo dnf remove haskoin-store-btc` | Podman volumes ([packages.md](packages.md#removing-and-purging)) |
| Nix, from source | The native installer's line with `--remove` (below) | `/var/lib/haskoin-store/btc` |
| NixOS | Delete the network's line and rebuild | `/var/lib/haskoin-store/btc` |

```sh
curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-pod \
  | bash -s -- --remove --networks btc            # add --mode user for a pod of your own
curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-native \
  | sudo bash -s -- --remove --networks btc
```

On Debian, Ubuntu and Fedora the installer's `--remove` removes the packages and never purges them: `apt purge`
deletes the data.

## Troubleshooting

- **`/health` answers 503 for hours.** Normal at first: the node downloads the chain, then the store builds its
  database. The answer's `text` says which.
- **The installer says "your user's systemd does not answer".** In user mode, log in as that user directly or over
  SSH, not with `su` or `sudo -u`.
- **The installer says Podman is too old.** Podman's files need 5.6 or newer: update the distribution, or use
  [Nix](#nix).
- **The installer says "no release is published yet".** Run it with `--pre-release`, or wait.
- **The installer refuses the outside file.** Its message says which line; see
  [An outside Valkey or node](#an-outside-valkey-or-node). A loopback address there is the pod's own, not the
  machine's: write `host.containers.internal`.
- **A pod of your own does not start at boot.** Run `sudo loginctl enable-linger "$USER"`.
- **The store's log says Redis has no `maxmemory`, or the wrong policy.** Add the two lines of
  [configuration.md](configuration.md#redis-the-fleet) to Valkey's settings.
- **The store's log says it cannot read the node's files.** See step 3 of
  [An outside Valkey or node](#an-outside-valkey-or-node), and [shared-files.md](shared-files.md#file-permissions).
- **The store's log says the node lacks ZeroMQ topics.** Add the lines that the log gives to `bitcoin.conf`
  ([node.md](node.md#setting-it-up)).
- **The store stops with status 78.** It found a database of another version: see
  [When the store refuses the database](#when-the-store-refuses-the-database). Or its log says that a file of the
  database is damaged: see [Checking the files of the database](bootstrap.md#checking-the-files-of-the-database).
- **The store stops with status 75 and starts again.** Its node's chain changed by more than the 100 blocks that the
  store keeps. It builds its database again from nothing; the check `preparation` of `/health` says so until it ends.
- **Nix compiles for hours.** The binary cache was not used, or the machine is ARM. A commit of `master` without a
  pre-release in the cache builds the store itself, about an hour, and nothing else.

[monitoring.md](monitoring.md#health) explains each check of `/health`; [pod.md](pod.md#logs-and-health) has
more commands for a pod.
