# Containers

The Podman pod that runs a node, Valkey and the store, built by Nix: a
full node, which the store follows, and Valkey, the Redis where it keeps
the data of its fleet. The store itself starts none of them: run them
from the pod, or in any other way, and the store finds them where it
looks on its machine, or is told where they are (the README, "Running").

The tests have no images here: on Podman they run the programs of the
store's flake (`legacyPackages.SYSTEM.test-programs`: the nodes of
haskoin-core's `nix/` files, Valkey, `openssl`, `curl` and `coreutils`)
in containers of the base image `docker.io/nixos/nix`.

What is pinned and why, and how to move to a new release of a node:
[docs/containers.md](../docs/containers.md).

## The pod

[`pod/`](pod/) installs a Podman pod of the node, Valkey and the store,
which systemd runs, for each network named, always in rootless Podman:
the user's own (`pod/install btc`), or those of the system user
`haskoin-store` with a system unit each (`sudo pod/install --system btc`).
Its image is built by Nix from the repository's flake
([`nix/pod.nix`](../nix/pod.nix), with the files that
[`nix/settings.nix`](../nix/settings.nix) writes), in a container of
Nix. How to use it: the README, "Running in a Podman pod". How it is
made, and what was seen when it ran: [docs/containers.md](../docs/containers.md),
"The pod".

| File | What it is |
| --- | --- |
| [`pod/install`](pod/install) | Builds the image of each network with Nix, writes its units into systemd's folder, and starts each pod; run again, the upgrade (`--help`) |
| [`pod/uninstall`](pod/uninstall) | Stops and removes the pods named and their images; the data only with `--data` (`--help`) |
| [`pod/networks`](pod/networks) | The table of the networks: what differs between their pods, ports first; Nix reads it too |
| [`pod/units/`](pod/units/) | The templates of the units, the same for every network and both ways of installing (a few lines tagged for one way) |
| `pod/common.sh` | What the scripts share, the build with Nix among it |

The installer writes these units for a network, `haskoin-btc` here:

| Unit | What it is for |
| --- | --- |
| `haskoin-btc.pod` | The pod: its ports, the only ones published; for one user its user namespace and pasta, for the machine the service's name, `haskoin-btc` |
| `haskoin-btc-node.container`, `haskoin-btc-node.volume` | The node, and its data folder |
| `haskoin-btc-valkey.container` | Valkey: no volume, on purpose |
| `haskoin-btc-store.container`, `haskoin-btc-store.volume` | The store, and its database |
| `haskoin-btc-.container.d/user.conf` | A system install alone: the ids of the system user `haskoin-store`, as whom the three containers run |

`pod/install --units DIR btc` writes them into a folder and does nothing
else, to read them.
