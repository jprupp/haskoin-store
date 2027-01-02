# haskoin-store on NixOS

On NixOS, haskoin-store needs no pod. A module of the flake of
[jprupp/haskoin](https://github.com/jprupp/haskoin), which builds every package of the project, runs the store, its
node and Valkey as ordinary services of the machine's systemd, each network with its own, from a
few lines of the system's configuration.

## In short

1. The flake's **NixOS module**, `nixosModules.default`, runs the store, its node and Valkey as services: with
   `services.haskoin-store.networks.btc.enable = true;` in the configuration, `nixos-rebuild switch` builds them and
   starts
   them, at boot too. Each network has three units and a target that starts and stops them
   (`haskoin-btc-node`, `haskoin-btc-valkey`, `haskoin-btc-store`, `haskoin-btc.target`), all running as the
   system user `haskoin-store`, with their data in `/var/lib/haskoin-store/btc`.
   The layouts are those of the pod:
   all three here, or a Redis or Valkey elsewhere (`redis`), or the store alone (`node.rpc`, `node.blocks`).
2. The flake's check `nixos-module-eval` evaluates the module with all six networks enabled;
   `scripts/release-tests nixos-native` boots it in a NixOS 26.11 qcow2 virtual machine image built by Nix.
3. The module is the NixOS way. On other systems, use the Podman pod or build with Stack
   ([installing.md](installing.md)).

## Words used here

- **NixOS module**: a file of options and of what they set, which a NixOS configuration imports. Each service of
  NixOS is one.
- **Rebuild**: `nixos-rebuild switch`, which builds the new system in the Nix store, then switches the running
  machine to it: it starts, stops and restarts the units that changed.
- **A target**: a unit of systemd that runs nothing itself and groups others: `haskoin-btc.target` starts, stops and
  restarts the units of the network `btc` together.

## The lines

In a configuration that is a flake (`/etc/nixos/flake.nix`), the flake is an input, by the tag of the store's release
([nix.md](nix.md#naming-the-flake)), and its module is imported:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    haskoin-store.url = "git+https://github.com/jprupp/haskoin?submodules=1&ref=refs/tags/haskoin-store-v3.0.0";
  };
  outputs = { nixpkgs, haskoin-store, ... }: {
    nixosConfigurations.mymachine = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";   # or "aarch64-linux", untested (below)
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

Then `sudo nixos-rebuild switch`. Several networks are several lines: `networks.bch.enable = true;` beside it; each has
its
own ports, folders and units, so all six can run at once. The store's flake keeps its own nixpkgs: the programs are
built with the nixpkgs that the store's release pins, not the system's, so they are those of the binary cache. Do
not write `inputs.nixpkgs.follows` for it.

The commands, once the rebuild is done:

```sh
sudo systemctl status haskoin-btc.target         # the network; restart, stop and start too
sudo journalctl -f -u haskoin-btc-store          # the store's log; haskoin-btc-node for the node
sudo -u haskoin-store bitcoin-cli -datadir=/var/lib/haskoin-store/btc/.bitcoin getblockchaininfo
curl -s http://localhost:3000/health | jq
```

`bitcoin-cli` is that of the node's package, which the module does not put on the PATH: `environment.systemPackages
= [ haskoin-store.packages.x86_64-linux.bitcoind ];` does.

## The options

A network that is listed in `services.haskoin-store.networks` runs only when `enable` is true (a
network listed as `btc = { };` starts nothing). Each takes these:

| Option | Default | What it does |
| --- | --- | --- |
| `enable` | `false` | Run this network: its node, Valkey and store |
| `port` | the network's port of `packaging/networks` | The port where the store serves its API |
| `socket` | `false` | Serve the API on the Unix socket `/run/haskoin-NETWORK/api.sock` instead of a port |
| `redis` | `null` | The address of a Redis or Valkey elsewhere (`REDIS_URL`); no Valkey runs here |
| `valkey.enable` | `redis == null` | Run this network's Valkey here, on a Unix socket |
| `valkey.maxmemory` | `"2gb"` | Its memory limit ([configuration.md](configuration.md#redis-the-fleet)) |
| `node.enable` | `node.rpc == null` | Run this network's node here |
| `node.package` | the flake's Bitcoin Core or Bitcoin Cash Node | The node, of the network's chain |
| `node.settings` | `{ }` | More lines of the node's `bitcoin.conf`, such as `{ dbcache = 4000; }` |
| `node.rpc` | `null` | The JSON-RPC URL of a node elsewhere (`NODE_RPC`); no node runs here |
| `node.blocks` | `null` | That node's blocks folder, as this machine sees it (`NODE_BLOCKS`) |
| `environment` | `{ }` | More of the store's variables ([configuration.md](configuration.md)) |
| `environmentFile` | `null` | A file of `NAME=value` lines read last, kept out of the Nix store |
| `replaceOldDatabase` | `false` | The store may rebuild an older database ([installing.md](installing.md#when-the-store-refuses-the-database)) |

And for all networks:

| Option | Default | What it does |
| --- | --- | --- |
| `package` | the flake's store | The store |
| `valkeyPackage` | `pkgs.valkey` of the machine's nixpkgs | The Valkey of the networks that run one |
| `openFirewall` | `false` | Open the peer port of the node and the HTTP port of the store of btc, bch, btctest4 and bchtest4 |
| `binaryCache.enable` | `false` | Add the project's binary cache to the machine's Nix (below, "The binary cache") |

`openFirewall` never opens the node's RPC port, and nothing of the regtest networks, which listen on `127.0.0.1`
alone. With `socket = true` the store has no HTTP port to open.

Everything in the configuration ends up in the Nix store, which every user of the machine can read. A URL with a
password, of a Redis or of a node elsewhere, goes in `environmentFile` (as `REDIS_URL=...` or `NODE_RPC=...`), with
`valkey.enable = false;` or `node.enable = false;` in place of the option.

## The three layouts

The layouts are those of the pod: all three here, the
node and the store here with a Redis or Valkey elsewhere, or the store alone with its node elsewhere. In the module:

```nix
services.haskoin-store.networks = {
  btc.enable = true;                           # 1. all three here
  bch = { enable = true; redis = "redis://10.0.0.5:6379"; };   # 2. a Valkey or Redis elsewhere
  btctest4 = {                                 # 3. the store alone; its node on another machine
    enable = true;
    redis = "redis://10.0.0.5:6379";           # or leave it out for a Valkey here
    node.enable = false;
    node.blocks = "/mnt/node/testnet4/blocks";
    environmentFile = "/run/secrets/haskoin-btctest4.env";   # NODE_RPC=http://user:password@10.0.0.2:48332/
  };
};
```

In the third, the blocks folder must be readable here by the user `haskoin-store` (a network file system, read
only); [fleet.md](fleet.md), "2. Several stores sharing one node", says how.

## What the rebuild makes

For each network, say `btc`:

| | What | Where |
| --- | --- | --- |
| The user | `haskoin-store`, a system user, its group of the same name | home `/var/lib/haskoin-store` |
| The node | `haskoin-btc-node.service`, `bitcoind -datadir=...` | its data in `/var/lib/haskoin-store/btc/.bitcoin`; RPC on `127.0.0.1` at the network's RPC port (8332, 8432, 48332, 28332, 18443, 18543), so that networks do not meet; ZeroMQ on `/run/haskoin-btc-node/zmq.sock` |
| Valkey | `haskoin-btc-valkey.service` | the socket `/run/haskoin-btc-valkey/valkey.sock`, no port |
| The store | `haskoin-btc-store.service` | its database in `/var/lib/haskoin-store/btc/.haskoin-store`; the API on the network's port |
| The target | `haskoin-btc.target`, started at boot | |

Valkey keeps its data in `/var/lib/haskoin-store/btc-valkey` and logs to the journal,
never in the system Valkey's folders.

The node's settings are those of the pod's (`nix/store/settings.nix` of the flake), with the socket and the ports
above. The store finds its node as `bitcoin-cli` does: its home is `/var/lib/haskoin-store/btc`, so it reads
`.bitcoin/bitcoin.conf` and the node's cookie there, and asks the node where its ZeroMQ messages are. A rebuild that
changes the node's settings restarts the node; one that changes the store restarts the store alone.

The units are written by `nix/store/nixos-native.nix` of the flake. Their names are those of the pod's units: do not
run the pod and these services for one network on one machine.

## Removing it, and the data

Remove the network's lines and rebuild: its services stop and go. The data stays in
`/var/lib/haskoin-store/NETWORK`; put the lines back and the services go on from it. NixOS keeps the user
`haskoin-store` while any network is left. To delete the data:

```sh
sudo rm -rf /var/lib/haskoin-store/btc
```

## The binary cache

Without the project's binary cache, a build compiles what `cache.nixos.org` lacks: the store, its Haskell libraries
and the nodes. What the cache holds, for which commits, and how Nix trusts it are in [nix.md](nix.md), "The binary
cache". On NixOS one
line adds it:

```nix
services.haskoin-store.binaryCache.enable = true;
```

It adds the address and the public key of the cache to `nix.settings.substituters` and
`nix.settings.trusted-public-keys`, and sets `nix.settings.fallback` (a default the machine can override), so
that a cache that cannot be reached means a longer build, not a failed one; `cache.nixos.org` stays.
Off, the default, the module does not touch the
machine's Nix settings. Nix reads its settings at the start of a build, so the cache serves the rebuilds after the
one that adds it: turn it on in one rebuild, and enable the networks in the next. A `nixConfig` in a flake does not
reach a system's rebuild ([nix.md](nix.md), "The binary cache for development"). The module exists for
`aarch64-linux` too, untested, and the cache holds x86-64 only ([nix.md](nix.md), "Processors").
