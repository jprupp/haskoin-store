# Containers

For anyone who installs, builds or packages the pod. The Podman pod that runs a node, Valkey and the store, built by
Nix: a full node, which the store follows, and Valkey, the Redis where it keeps the data of its fleet. The store
itself starts none of them: run them from the pod, or in any other way, and the store finds them where it looks on
its machine, or is told where they are (the README, "Running").

The tests have no images here: on Podman they run the programs of the store's flake
(`legacyPackages.SYSTEM.test-programs`) in containers of the base image `docker.io/nixos/nix`.

## The pod

[`pod/`](pod/) installs a Podman pod of the node, Valkey and the store, which systemd runs, for each network named:
in the user's own rootless Podman (`pod/install btc`), or, for the whole machine, in root's Podman with the programs
running as the system user `haskoin-store` (`sudo pod/install --system btc`). Its image is pulled from ghcr.io or
built by Nix from the repository's flake ([`nix/pod.nix`](../nix/pod.nix), with the files that
[`nix/settings.nix`](../nix/settings.nix) writes). How to use it: [docs/installing.md](../docs/installing.md). How
it is made, what is pinned and which Redis the store uses: [docs/containers.md](../docs/containers.md).

| File | What it is |
| --- | --- |
| [`pod/install`](pod/install) | Gets the image of each network (pulled, or built with Nix), writes its units into systemd's folder, and starts each pod; run again, the upgrade (`--help`) |
| [`pod/uninstall`](pod/uninstall) | Stops and removes the pods named and their images; the data only with `--data` (`--help`) |
| [`pod/setup`](pod/setup) | The one-command installer, published as `install.sh` |
| [`pod/archive`](pod/archive) | Writes the image of a network as a file, for the pod packages |
| `pod/images` | The pod images on ghcr.io (release, digest, content ID); written by `scripts/publish-images pod` at a release |
| [`pod/networks`](pod/networks) | The table of the networks: what differs between their pods, ports first; Nix reads it too |
| [`pod/units/`](pod/units/) | The templates of the units, the same for every network and both ways of installing (a few lines tagged for one way) |
| [`pod/nix-cache`](pod/nix-cache) | The address and the public key of the binary cache |
| [`pod/database`](pod/database) | The versions of the database that the release writes and opens |
| [`pod/common.sh`](pod/common.sh) | What the scripts share, the build with Nix among it |

For a network, `btc` here, the installer writes the unit files `haskoin-btc.pod`, `haskoin-btc-node.container` and
`.volume`, `haskoin-btc-valkey.container` (no volume, on purpose), `haskoin-btc-store.container` and `.volume`, and,
for a system install alone, the drop-in `haskoin-btc-.container.d/user.conf` with the ids of `haskoin-store`
([docs/containers.md](../docs/containers.md), "The units"). `pod/install --units DIR btc` writes them into a folder
and does nothing else, to read them.
