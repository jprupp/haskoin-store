# Containers

The recipes of the images of the programs that haskoin-store needs beside
it, for its tests: a full node, which the store follows, and Valkey, the
Redis where it keeps the data of its fleet; and the Podman pod that runs
a node, Valkey and the store, built by Nix. The store itself starts none
of them: run them from the pod, from these files otherwise, or in any
other way, and the store finds them where it looks on its machine, or is
told where they are (the README, "Running").

| Folder | Image | What it runs |
| --- | --- | --- |
| [`bitcoin-core/`](bitcoin-core/Containerfile) | Bitcoin Core | `bitcoind` of the official release, for Bitcoin |
| [`bitcoin-cash-node/`](bitcoin-cash-node/Containerfile) | Bitcoin Cash Node | `bitcoind` of the official release, for Bitcoin Cash |
| [`valkey/`](valkey/Containerfile) | Valkey | `valkey-server` of Ubuntu's package |

Each folder is the whole context of its build, so Podman builds an image
from the folder alone:

```sh
podman build --tag haskoin-store-bitcoin-core containers/bitcoin-core
podman build --tag haskoin-store-bitcoin-cash-node containers/bitcoin-cash-node
podman build --tag haskoin-store-valkey containers/valkey
```

Every image starts from Ubuntu 26.04, named by its digest, with packages
from a dated snapshot of the Ubuntu archive. A node's image downloads the
release archive of the node and refuses it unless its SHA-256 is the one
pinned at the top of its Containerfile. No program runs as root of its
container. The test suite builds and runs these images; the pod does not
use them.

What is pinned and why, how the layers make a download happen once, and
how to move to a new release of a node: [docs/containers.md](../docs/containers.md).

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
