# Running in a Podman pod

How to run and look after the Podman pod of [installing.md](installing.md): its containers, ports, logs and data,
and the few things you may change. The pod comes from Quadlet files (coming in this release): per network, the files
in `quadlet/NET/` (`.pod`, the `node`, `valkey` and `store` `.container` files, and `.volume` files), shipped as the
release tarball `haskoin-store-quadlet-NET.tar.gz` and installed with `podman quadlet install`.

## In short

The simplest way to run a store is a pod that holds all it needs: the node, Valkey and the store, run by systemd
through Podman. One pod serves one network (`btc`, `bch`, `btctest4`, `bchtest4`, `btcreg`, `bchreg`), with its own
volumes and ports, so all six can run at once. The pod needs Podman 5.6 or newer. When the store loses its node or
its Redis, it stops, and systemd starts it again. The store exits with status 78 (`EX_CONFIG`) when it refuses a
database, and its unit has `RestartPreventExitStatus=78`, so systemd does not start it again in a loop.

## Words used here

| Word | What it means here |
| --- | --- |
| **pod** | A group of containers that Podman runs together. They share one network, so each reaches the others on `127.0.0.1`. |
| **Quadlet** | Podman's generator of systemd services from small unit files (`.pod`, `.container`, `.volume`). |
| **rootless** | Podman run by an ordinary user, not by root, with that user's systemd (`systemctl --user`). |
| **drop-in** | A file in `NAME.d/` beside a unit, which adds to or overrides it. Drop-ins are yours: an upgrade never touches them. |
| **cookie** | The password that the node writes in its data folder at each start; the store proves itself to the node with it. |

## What the pod holds

For Bitcoin, the pod `haskoin-btc` has three containers:

| Container | What runs in it |
| --- | --- |
| `haskoin-btc-node` | Bitcoin Core (Bitcoin Cash Node in a pod of Bitcoin Cash) |
| `haskoin-btc-valkey` | Valkey, the store's Redis |
| `haskoin-btc-store` | haskoin-store |

All three run one image, `ghcr.io/jprupp/haskoin-store:3`. `podman-auto-update.timer` updates it. The Quadlet files
(coming in this release) turn the pod into systemd services: systemd starts the pod at boot and restarts any container
that stops.

Each program is given only the path of its configuration file and data folder: the node
`-conf=/etc/haskoin/bitcoin.conf -datadir=/data`, Valkey `/etc/haskoin/valkey.conf`. The store is given only its
network, and looks where it looks on any machine ([the README](../README.md#running)): the node's data folder is
mounted, read only, at the store's `~/.bitcoin`, and Valkey answers on port 6379 of the pod. The store proves itself
to the node with the node's cookie, so no password is written in any file.

## The networks and their ports

Each network is a pod of its own, with its own volumes and ports
on the machine, so that all six can run at once:

| Network | Pod | The node's peers | The node's JSON-RPC (this machine only) | The store's HTTP API |
| --- | --- | --- | --- | --- |
| Bitcoin | `haskoin-btc` | 8333 | 127.0.0.1:8332 | 3000 |
| Bitcoin Cash | `haskoin-bch` | 8433 | 127.0.0.1:8432 | 3001 |
| Bitcoin testnet4 | `haskoin-btctest4` | 48333 | 127.0.0.1:48332 | 3002 |
| Bitcoin Cash testnet4 | `haskoin-bchtest4` | 28333 | 127.0.0.1:28332 | 3003 |
| Bitcoin regtest | `haskoin-btcreg` | 127.0.0.1:18444 | 127.0.0.1:18443 | 127.0.0.1:3004 |
| Bitcoin Cash regtest | `haskoin-bchreg` | 127.0.0.1:18544 | 127.0.0.1:18543 | 127.0.0.1:3005 |

A port without an address is published on every interface. Regtest pods
publish all three ports on `127.0.0.1` only. The names are the store's own
names of the networks (`--net`); the table is
[nix/networks](../nix/networks). Nothing else is
published: Valkey and the node's ZeroMQ are reached from inside the pod
only. A node whose peer port differs from its network's default listens on
that port itself (`port=` in its file), since it tells its peers where to
reach it.

On regtest you mine the blocks when you like; a store waits for the
first one:

```sh
podman exec haskoin-btcreg-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data \
  generatetoaddress 101 mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
```

**A firewall.** The node's RPC is never reached from another machine. The peer port and the store's port are reached
from everywhere unless something stops them. A rootless pod holds its ports through pasta, so a firewall treats them
as any port of the machine. A pod of the whole machine goes through Podman's network helper, netavark, and the firewall
sees forwarded traffic: on Fedora the pods' network is in the zone `trusted`, so the ports are open to everyone and
`firewall-cmd --add-port` changes nothing, and with `ufw` on Ubuntu `ufw allow PORT/tcp` does nothing for the pods.
To keep the store to this machine, publish it on `127.0.0.1` in a drop-in of the pod (as in
[A Unix socket](#a-unix-socket)).

## Logs and health

For a pod of your own (rootless; for the whole machine, use `sudo` and leave out `--user`):

```sh
systemctl --user status haskoin-btc-pod haskoin-btc-node haskoin-btc-valkey haskoin-btc-store
journalctl --user -f -u haskoin-btc-store        # the store's log; -u haskoin-btc-node for the node
podman ps --pod                                  # the containers, and the node's health
curl -s http://localhost:3000/health | jq        # the store's health checks
curl -s http://localhost:3000/block/best | jq
podman exec haskoin-btc-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data getblockchaininfo
```

The image has no shell and no tools beside the three programs and their clients (`bitcoin-cli`, `valkey-cli`):
`podman exec` runs those, and `podman volume inspect` names the folder of a volume, to read its files there.

A pod starts at boot because its unit says so (`WantedBy=` in `[Install]`). `systemctl enable` and `disable` refuse
the services that Quadlet writes ("transient or generated"). To keep a pod from starting at boot, write a drop-in
with an empty `WantedBy=` and run `daemon-reload`:

```ini
# ~/.config/containers/systemd/haskoin-btc.pod.d/boot.conf
[Install]
WantedBy=
```

Remove the file and `daemon-reload` to have it start at boot again.

## Your own Valkey or Redis

Valkey is the one part of the pod that can be left out: no other unit requires it. A fleet with an outside Valkey
or Redis deletes the pod's `valkey.container` and adds a drop-in `store.container.d/redis.conf` that sets the Redis
URL ([fleet.md](fleet.md)):

```ini
# store.container.d/redis.conf
[Container]
Environment=REDIS_URL=redis://redis.example.com:6379
```

A Valkey or Redis on this same machine, which listens on its loopback only, is not reachable from the pod by itself:
the pod's `127.0.0.1` is its own.

## A Unix socket

The store can serve its API on a Unix socket rather than on a port: one
drop-in sets the store's `--socket` option and a folder that systemd makes
for the service, another publishes only the node's ports:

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

The empty `PublishPort=` clears the pod's list of ports, so the second file
publishes the node's two ports again and no longer the store's. On another
network, list that network's two ports (the table above, with the node's
own RPC port inside the pod, as in its `.pod` unit). The `z` gives the
folder the SELinux label of a container's files; without it, SELinux (on
Fedora, say) keeps the store from making the socket. After `daemon-reload`
and a restart of the pod, the socket is `/run/user/$(id -u)/haskoin-btc/api.sock`,
owned by you:

```sh
curl --unix-socket "/run/user/$(id -u)/haskoin-btc/api.sock" http://localhost/health
```

The NixOS module's `socket` option does the same. A proxy that runs as another user is better served by the
store's port on `127.0.0.1`.

## What the pod's node has on, and off

The node in the pod has on what the store needs, and what a plain full node
has, and nothing more. The options are in `/etc/haskoin/bitcoin.conf` in
the image, which Nix writes from [nix/settings.nix](../nix/settings.nix);
each is named even where the node's default is the same, so that a new
default of a new node changes nothing. To read the file of a running pod:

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

The node reads that file alone: a `bitcoin.conf` in its data folder would
stop Bitcoin Core. An option of your own goes on the node's command line,
in a drop-in, after the two that the unit gives
(see [The node's RPC](#the-nodes-rpc-from-this-machine)).

## The node's RPC, from this machine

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

Then `systemctl --user daemon-reload` and `systemctl --user restart haskoin-btc-node.service`. The store goes on
using the cookie, which the node still writes. Bitcoin Cash Node takes the same option.

## Where the data is

| Volume | What it holds | If you delete it |
| --- | --- | --- |
| `haskoin-btc-node` | The node's data folder: its block and undo files, the index of its blocks, its coins, its index of coin statistics, its cookie | The node downloads and checks the whole chain again, and the store's database, which names places in those files, must be built again too |
| `haskoin-btc-store` | The store's database (RocksDB), and the temporary files of a bootstrap while one runs | The store builds its database again from the node's files: hours on Bitcoin, about an hour on Bitcoin Cash |

Each network has its two volumes, named after its pod. They are folders under Podman's storage folder
(`podman volume inspect` names it), owned by the user whose pod it is.

Valkey has no volume, on purpose. It holds the tip of the store's fleet, the
mirror of the node's mempool and the cache of extended public keys, and a
store rebuilds all of it when Valkey starts empty: the tip from its
database, the mempool from the node, the cache as requests ask. A Valkey
restored from a snapshot of an older state would be worse than an empty
one: the store could answer from behind what it already showed
([one-fleet.md](one-fleet.md)).
