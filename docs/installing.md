# Installing Haskoin Store

Three ways to run Haskoin Store, and no others:

| Way | Who sets up the services |
| --- | --- |
| [Podman](#podman) | Quadlet files of a pod, one for each network |
| [NixOS](#nixos) | the module of this repository's flake |
| [Stack or Cabal](#stack-or-cabal) | you |

A store needs three programs on one machine: a full node (Bitcoin Core or Bitcoin Cash Node), Valkey (or
Redis) and the store itself. The first two ways bring all three.

## Podman

The node, Valkey and the store as three containers of one pod for each network, started by systemd from Quadlet
files. It needs an x86-64 machine, Podman 5.6 or newer and pasta (Ubuntu 26.04:
`sudo apt-get install podman passt uidmap`; Fedora: `sudo dnf install podman passt`). One line installs it:

```sh
curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-pod | bash
```

The script asks four questions; a flag answers each, and with flags it runs with no terminal, as in
`... | bash -s -- --mode user --networks btcreg`:

| Question | Flag | Enter gives |
| --- | --- | --- |
| For the whole machine, or for you alone? | `--mode system` or `--mode user` | `user` |
| Which networks? (shows each one's disk need) | `--networks "btc bch"` | `btc` |
| A user and password for the node's RPC, from this machine? | `--rpc-user NAME`, `--no-rpc-user` | no |
| An outside Valkey or Redis that a fleet shares? | `--redis-host HOST`, `--redis-port`, `--redis-password-file` | no |

Run as root, it installs for the whole machine without asking; in system mode otherwise it runs each step that
needs root through `sudo`. Run again, it updates the files, and Enter keeps what each network has. The other
flags are `--pod-valkey` (back to the pod's own Valkey), `--no-prompt`, `--dry-run` (shows each command and file,
and changes nothing), `--remove`, `--ignore-disk-space` and `--help`.

What it does, for each network NET: it checks the machine (x86-64, Podman, pasta, disk space), pulls the image,
fetches the seven Quadlet files of the image's own commit and installs them with `podman quadlet install`, then
starts the pod, turns on `podman-auto-update.timer`, and for yourself turns on lingering. It writes, besides the
Quadlet files (in `~/.config/containers/systemd/` for you, `/etc/containers/systemd/` for the machine):

- with an RPC user, the drop-in `haskoin-NET-node.container.d/rpcauth.conf` and the password in
  `~/.config/haskoin-store/NET-node-rpc.secret` or `/etc/haskoin-store/NET-node-rpc.secret` (only its owner reads
  it; the password is never shown);
- with an outside Valkey or Redis, the Podman secret `haskoin-NET-redis` and the drop-in
  `haskoin-NET-store.container.d/redis.conf` ([fleet.md](fleet.md)), and no Valkey container.

`--remove` takes these away again, and keeps the volumes, and so the data: it prints the `podman volume rm` line.

### By hand

The same pod with no script, for yourself (rootless), on Bitcoin:

```sh
curl -sL https://github.com/jprupp/haskoin-store/releases/latest/download/haskoin-store-quadlet-btc.tar.gz | tar -xz
podman quadlet install --application haskoin-btc haskoin-store-quadlet-btc
systemctl --user start haskoin-btc-pod
systemctl --user enable --now podman-auto-update.timer
sudo loginctl enable-linger "$USER"     # start at boot, with nobody logged in
```

Podman older than 6 has no `--application`: leave it out. Podman older than 5.6 has no `podman quadlet`: copy the
files of the folder to `~/.config/containers/systemd/` and run `systemctl --user daemon-reload` (not tested).

The first start pulls the image, `ghcr.io/jprupp/haskoin-store:3`. Then `curl -s localhost:3000/health` says how
the store is. The other networks are `bch`, `btctest4`, `bchtest4`, `btcreg` and `bchreg`: put the name in place
of `btc`; all six can run at once ([pod.md](pod.md#the-networks-and-their-ports) has their ports).

For the whole machine, the same commands with `sudo` before `podman` and `systemctl`, without `--user`, and no
lingering. The files then go to `/etc/containers/systemd/`.

`podman-auto-update.timer` keeps the image up to date, and rolls a container back when the new image fails to
start ([pod.md](pod.md#updates)). To remove a pod, stop it and remove its files; the volumes, and so the data,
stay until `podman volume rm` (`--force` because the volume units stay active after the pod stops):

```sh
systemctl --user stop haskoin-btc-pod
podman quadlet rm --force --recursive haskoin-btc
```

Podman older than 6 takes the files instead: `podman quadlet rm --force haskoin-btc.pod haskoin-btc-node.container` and
so on for each file of the folder.

[pod.md](pod.md) has the rest: logs, data, drop-ins, the node's RPC. [fleet.md](fleet.md) runs several stores on
one Valkey.

## NixOS

The store, its node and Valkey are services of the machine, from the module of the flake. Enabling the network
`btc` (`services.haskoin-store.networks.btc.enable = true;`) gives the units `haskoin-btc-node`,
`haskoin-btc-valkey` and `haskoin-btc-store`, grouped by `haskoin-btc.target`, run as the user `haskoin-store`,
with their data in `/var/lib/haskoin-store/btc`. The module and its options are in [nixos.md](nixos.md).
`sudo nixos-rebuild switch` builds and starts the services;
an upgrade is `nix flake update haskoin-store` and a rebuild.

## Stack or Cabal

We configure nothing here. Build the store with Stack or Cabal ([development.md](development.md)), then set up
what it needs, as the system you run it on does. The store needs:

**Valkey** (or Redis), either private to one store, or shared by a fleet of stores. What the store keeps in it
and how a fleet uses it are in [configuration.md](configuration.md) ("Redis: the fleet") and
[one-fleet.md](one-fleet.md).

**A full node**, Bitcoin Core or Bitcoin Cash Node, with:

- **JSON-RPC** on, which the store calls with the node's cookie or with `--node-rpc`.
- **ZeroMQ** publishing the topics the store hears: `hashblock` on both nodes, `sequence` on Bitcoin Core,
  `hashtx` and `hashds` on Bitcoin Cash Node. The store refuses a node that lacks one, and says which lines
  to add ([node.md](node.md), "Setting it up").
- **Read-only access to its block files** for the store, on the same machine or through a shared folder:
  the store reads each block from them and does not start without them ([shared-files.md](shared-files.md)).
- **`coinstatsindex=1`**, which the store's bootstrap checks its coins against ([bootstrap.md](bootstrap.md)).
- **No pruning**, since the store reads every block.
- **No wallet** (`disablewallet=1`): the store needs none.

One node may serve several stores ([fleet.md](fleet.md)).

## Upgrading and removing

Each way has its own: a new image for Podman, a rebuild for NixOS, a new build for Stack or Cabal. A store
that finds a database of a version it does not open refuses it, exits with status 78 and changes nothing;
`--replace-old-database` builds it again ([bootstrap.md](bootstrap.md)). Removing the services keeps the data.
