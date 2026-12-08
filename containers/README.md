# Containers

The recipes of the images of the programs that haskoin-store needs
beside it: a full node, which the store follows, and Valkey, the Redis
where it keeps the data of its fleet. The store starts none of them: run
them yourself, from these files or otherwise, and tell the store where
they are, or let it find them on the machine (the README, "Running").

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
container. The test suite builds and runs these same files.

What is pinned and why, how the layers make a download happen once, and
how to move to a new release of a node: [docs/containers.md](../docs/containers.md).

The image of the store itself, and the description of a Podman pod that
runs the node, Valkey and the store together, will be added beside these
folders; the README's section "Running in a Podman pod" will say how to
use them.
