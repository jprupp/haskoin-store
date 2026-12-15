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

The node, Valkey and the store as three containers of one pod for each network, started by systemd from
Quadlet files, by `podman quadlet install`. The files and the image on ghcr.io come in this release; this
section will have the commands. What is true of the pod itself is in [pod.md](pod.md).

## NixOS

The store, its node and Valkey are services of the machine, from the module of the flake. Enabling the network `btc`
(`services.haskoin-store.networks.btc.enable = true;`) gives the units
`haskoin-btc-node`, `haskoin-btc-valkey` and `haskoin-btc-store`, grouped by `haskoin-btc.target`, run as the user `haskoin-store`, with
their data in `/var/lib/haskoin-store/btc`. The module and its options are in [nixos.md](nixos.md). `sudo nixos-rebuild switch` builds and starts the services;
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
