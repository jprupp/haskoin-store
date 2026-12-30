# Running in a Podman pod

How to run and look after the Podman pod of [installing.md](installing.md#the-installer): its containers, ports, logs,
updates and data, and the few things you may change.

## In short

One pod serves one network (`btc`, `bch`, `btctest4`, `bchtest4`, `btcreg`, `bchreg`): the node, Valkey and the
store, three containers of one image, `ghcr.io/jprupp/haskoin-store:3`, run by systemd from Quadlet files. Each
network has its own volumes and ports, so all six can run at once, for yourself (rootless) or for the whole machine
(with `sudo`). The files of a network are in `quadlet/NET/` of this repository; the script `scripts/install-pod`
installs them ([installing.md](installing.md#the-installer)). They need Podman 5.6 or newer, and pasta (`passt`) for
a pod of a user.

A pod installed from the [packages](packages.md) has other names (`haskoin-store-btc-pod`, `haskoin-store-btc`, ...):
read [packages.md](packages.md#the-packages) for them, and the rest of this page with them.

## Words used here

| Word | What it means here |
| --- | --- |
| **pod** | A group of containers that Podman runs together. They share one network, so each reaches the others on `127.0.0.1`. |
| **Quadlet** | Podman's generator of systemd services from small unit files (`.pod`, `.container`, `.volume`). |
| **rootless** | Podman run by an ordinary user, not by root, with that user's systemd (`systemctl --user`). |
| **drop-in** | A file in `NAME.d/` beside a unit, which adds to or overrides it. Drop-ins are yours: an update never touches them. |
| **cookie** | The password that the node writes in its data folder at each start; the store proves itself to the node with it. |

Below, commands are for a rootless pod. For the whole machine, put `sudo` before `podman` and `systemctl`, and
leave out `--user`; the files are then in `/etc/containers/systemd/` rather than `~/.config/containers/systemd/`.

## What the pod holds

For Bitcoin, the pod `haskoin-btc` (its unit `haskoin-btc-pod`) has three containers:

| Container | What runs in it |
| --- | --- |
| `haskoin-btc-node` | Bitcoin Core (Bitcoin Cash Node in a pod of Bitcoin Cash), as `bitcoind-btc` (`bitcoind-bch`) |
| `haskoin-btc-valkey` | Valkey, the store's Redis |
| `haskoin-btc-store` | haskoin-store |

Each program runs as the user `haskoin` (uid 1001) of the image, which has no shell. Each is given only its
configuration and data folder: the node `-conf=/etc/haskoin/btc/bitcoin.conf -datadir=/home/haskoin/.bitcoin`,
Valkey `/etc/haskoin/valkey.conf`. The store is given its network and `REDIS_URL`, and finds the rest where it looks
on any machine ([the README](../README.md#running)): the node's volume is mounted read only at its
`~/.bitcoin`, cookie included, so no password is written in any file. Valkey and the node's ZeroMQ talk to the store
through Unix sockets in a third volume, `haskoin-btc-sockets`, mounted at `/sockets` in all three containers.

systemd starts the pod at boot and starts again any container that stops. The store starts after the node and
waits for it. It exits with status 78 (`EX_CONFIG`) when it refuses a database, and its unit has
`RestartPreventExitStatus=78`, so systemd does not start it again in a loop
([bootstrap.md](bootstrap.md)). It exits with status 75 (`EX_TEMPFAIL`) after a reorganisation deeper than the 100
blocks that it keeps: systemd starts it again, and it builds its database again from nothing, its `/health` saying so
meanwhile.

## The networks and their ports

| Network | Pod | The node's peers | The node's JSON-RPC (this machine only) | The store's HTTP API |
| --- | --- | --- | --- | --- |
| Bitcoin | `haskoin-btc` | 8333 | 127.0.0.1:8332 | 3000 |
| Bitcoin Cash | `haskoin-bch` | 8433 | 127.0.0.1:8432 | 3001 |
| Bitcoin testnet4 | `haskoin-btctest4` | 48333 | 127.0.0.1:48332 | 3002 |
| Bitcoin Cash testnet4 | `haskoin-bchtest4` | 28333 | 127.0.0.1:28332 | 3003 |
| Bitcoin regtest | `haskoin-btcreg` | 127.0.0.1:18444 | 127.0.0.1:18443 | 127.0.0.1:3004 |
| Bitcoin Cash regtest | `haskoin-bchreg` | 127.0.0.1:18544 | 127.0.0.1:18543 | 127.0.0.1:3005 |

A port without an address is published on every address of the machine: IPv4 and IPv6 for a pod of a user, IPv4 only
for a pod of the machine (Podman's bridge network has no IPv6). Regtest pods publish on `127.0.0.1` only. The table is
[packaging/networks](../packaging/networks). Nothing else is published: Valkey and ZeroMQ are sockets inside the pod.
The node listens for peers on the published port itself, since it tells its peers where to reach it.

A pod of a user reaches the network through pasta, so a firewall (`firewalld`, `ufw`) treats its ports as any port
of the machine: open the peer port, and the store's port to whom you serve. Podman runs pasta only for pods that
are not root's, so a pod of the machine is on Podman's bridge network (`podman`), and its published ports reach the
pod's address there rather than its loopback. The installer writes it that way: it takes the `Network=` line
out of the pod's file, and with `--rpc-user` has the node's RPC listen on the bridge too, open only to the
subnets of Podman's network (`-rpcbind=0.0.0.0 -rpcallowip=…`), the user's password still required. Without
`--rpc-user`, the RPC of a pod of the machine answers only inside the pod (`podman exec`).

On regtest you mine the blocks when you like; a store waits for the first one:

```sh
podman exec haskoin-btcreg-node bitcoin-cli-btc -conf=/etc/haskoin/btcreg/bitcoin.conf \
  -datadir=/home/haskoin/.bitcoin generatetoaddress 101 mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
```

## Logs and health

```sh
systemctl --user status haskoin-btc-pod haskoin-btc-node haskoin-btc-valkey haskoin-btc-store
journalctl --user -f -u haskoin-btc-store        # the store's log; -u haskoin-btc-node for the node
podman ps --pod                                  # the containers, and the node's health
curl -s http://localhost:3000/health | jq        # the store's health checks
podman exec haskoin-btc-node bitcoin-cli-btc -conf=/etc/haskoin/btc/bitcoin.conf \
  -datadir=/home/haskoin/.bitcoin getblockchaininfo
```

The image holds the three programs, their clients (`bitcoin-cli-btc`, `bitcoin-cli-bch`, `valkey-cli`) and
nothing else: `podman exec` runs those, and `podman volume inspect` names the folder of a volume, to read its files.

A pod starts at boot because its unit says so (`WantedBy=default.target`); a rootless one needs lingering
(`loginctl enable-linger`) to start before you log in. `systemctl enable` refuses the services that Quadlet writes.
To keep a pod from starting at boot, write a drop-in with an empty `WantedBy=` and run `daemon-reload`:

```ini
# ~/.config/containers/systemd/haskoin-btc.pod.d/boot.conf
[Install]
WantedBy=
```

## Updates

This section is about the pod of Podman's files. The pod of the packages names no series: `apt upgrade` or
`dnf upgrade` brings it every new release, 4.0.0 too ([packages.md](packages.md#upgrading-and-going-back)).

The pod does not update itself: you choose when the node and the store change. Every container has
`AutoUpdate=registry`, so one command updates it:

```sh
sudo podman auto-update   # no sudo in user mode
```

Podman asks whether `ghcr.io/jprupp/haskoin-store:3` names a newer image, pulls it, and restarts each unit on it.
`3` follows the newest release of the series 3, and never a release of another series: for that, run the installer
of a release whose files name the new series. `sudo podman auto-update --dry-run` shows what it would do. The command
updates the other containers that have the label too: all of the system's, or in user mode all of yours.

To have it done once a day, turn on Podman's timer with `sudo systemctl enable --now podman-auto-update.timer`, or in
user mode `systemctl --user enable --now podman-auto-update.timer`. `disable --now` turns it off.

To stay on one version, pin its image: write the drop-in below for each of the three containers (`-node`, `-valkey`
and `-store`), run `daemon-reload` and restart the pod. A pinned pod is not updated until you delete the drop-ins.

```ini
# ~/.config/containers/systemd/haskoin-btc-store.container.d/version.conf
[Container]
Image=ghcr.io/jprupp/haskoin-store:3.0.0
```

The same goes back to an older version, if its database has the same layout. If not, delete the store's database
before the older store starts. A store of 4.0.0 or later refuses a newer database; an earlier one does not know the
database of 4.0.0 and would build its own beside it, in the same volume
([installing.md](installing.md#going-back-to-a-version-before-400)):

```sh
systemctl --user stop haskoin-btc-pod
podman volume rm haskoin-btc-store
# write the drop-ins, then:
systemctl --user daemon-reload && systemctl --user start haskoin-btc-pod
```

A new image is not rolled back if it fails: watch `/health` after an update. The store of the pod is given
`REPLACE_OLD_DATABASE=true`: a new image whose database layout is newer deletes the older database and builds it
again from the node's files, like a first start ([bootstrap.md](bootstrap.md)), instead of refusing it, and `/health`
says "not ready" meanwhile. A store of 4.0.0 or later still refuses a database newer than itself.

A release that changes the Quadlet files says so in its notes. Then run the installer again, with the same
networks ([installing.md](installing.md#the-installer)): it fetches the files of the image's commit, keeps your
drop-ins and restarts only what changed.

## Your own Valkey or node

The pod's Valkey and node can be left out, for a Valkey or a node that you run yourself, on this machine or another
one ([installing.md, "An outside Valkey or node"](installing.md#an-outside-valkey-or-node)). Their addresses and
passwords go in `/etc/haskoin-store/NET.env` (a pod of your own: `~/.config/haskoin-store/NET.env`), and
`install-pod --outside` does the rest: it deletes the pod's `valkey.container`, or the node's container and volume,
and gives the store the addresses in `podman secret`s, which no unit file shows. For a node it also mounts the
node's blocks folder, read only. `install-pod --no-outside` gives the pod its own again. That Valkey needs
`maxmemory` and `maxmemory-policy volatile-lru` too, or the store does not start.

## The memory of Valkey

The pod's Valkey runs with `maxmemory 2gb` and `maxmemory-policy volatile-lru`. The pool of the mempool comes
first. When Valkey needs room, it evicts trees of the xpub cache, the only keys with an expiry, and the cache takes
all that the pool leaves ([configuration.md](configuration.md#redis-the-fleet) says how to size it). The size is a
ceiling, not a reservation: Valkey uses memory only for what it holds. To change it, a drop-in repeats the unit's
`Exec=` and adds the option, as for the node:

```ini
# ~/.config/containers/systemd/haskoin-btc-valkey.container.d/memory.conf
[Container]
Exec=valkey-server /etc/haskoin/valkey.conf --maxmemory 8gb
```

Then `systemctl --user daemon-reload` and `systemctl --user restart haskoin-btc-valkey`. Leave room on the machine
above it: the process takes somewhat more than its data.

## A Unix socket

The store can serve its API on a Unix socket rather than on a port: one drop-in sets the store's `SOCKET` and a
folder that systemd makes for the service, another publishes only the node's ports:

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

The empty `PublishPort=` clears the pod's list of ports, so the second file publishes the node's two ports again
and no longer the store's (on another network, its two lines of the `.pod` file). The `z` gives the folder the
SELinux label of a container's files. After `daemon-reload` and a restart of the pod, the socket is
`/run/user/$(id -u)/haskoin-btc/api.sock` (`/run/haskoin-btc/api.sock` for the whole machine), owned by uid 1001
of the pod:

```sh
curl --unix-socket "/run/user/$(id -u)/haskoin-btc/api.sock" http://localhost/health
```

## What the pod's node has on, and off

The node has on what the store needs, and what a plain full node has, and nothing more. The options are in
`/etc/haskoin/NET/bitcoin.conf` in the image, which Nix writes from
[nix/store/settings.nix](https://github.com/jprupp/haskoin/blob/master/nix/store/settings.nix); each is named even
where the node's default is the same, so that a new default of a new node changes nothing. To read the file of a
running pod:

```sh
podman cp haskoin-btc-node:/etc/haskoin/btc/bitcoin.conf - | tar -xO
```

- **On, for the store:** the RPC, behind its cookie, on the pod's loopback; the ZeroMQ messages that the store
  reads (Bitcoin Core: `hashblock`, `sequence`; Bitcoin Cash Node: `hashblock`, `hashtx`, `hashds`), on a Unix
  socket; the index of coin statistics (`coinstatsindex`), for the bootstrap; the whole chain, with its block and
  undo files (no pruning); on Bitcoin Cash Node, its proofs of double spends (`doublespendproof`).
- **On, as any full node:** peers on the published port, in and out, with the node's usual seeds and numbers of
  connections; the mempool; relaying transactions and blocks, and serving blocks.
- **Off:** the wallet; the REST interface; Tor, I2P and CJDNS; the mapping of the port on your router (NAT-PMP,
  PCP, UPnP), which would open a port of your network without asking; the indexes that the store does not read;
  Bloom filters and block filters served to peers, which only light wallets ask for.

The node reads that file alone. An option of your own goes on the node's command line, in a drop-in that repeats
the unit's `Exec=` and adds it ([below](#the-nodes-rpc-from-this-machine)).

## The node's RPC, from this machine

The simplest is the node's own client, in its container, as in [Logs and health](#logs-and-health). A script of
yours can call the published port with the cookie: it is `.cookie` in the folder of the volume `haskoin-btc-node`
(`regtest/.cookie` and the like on a test network):

```sh
data=$(podman volume inspect haskoin-btc-node --format '{{.Mountpoint}}')
podman unshare cat "$data/.cookie"    # for the whole machine: sudo cat
```

To call it with a user and a password of your own, give the node an `rpcauth` option, made by `rpcauth.py` of
Bitcoin Core's source (`share/rpcauth/`):

```ini
# ~/.config/containers/systemd/haskoin-btc-node.container.d/rpcauth.conf
[Container]
Exec=bitcoind-btc -conf=/etc/haskoin/btc/bitcoin.conf -datadir=/home/haskoin/.bitcoin -rpcauth=alice:…
```

Then `systemctl --user daemon-reload` and `systemctl --user restart haskoin-btc-node`. The store goes on using the
cookie, which the node still writes. `scripts/install-pod --rpc-user NAME` writes this drop-in, with a new password
in `~/.config/haskoin-store/NET-node-rpc.secret`. The drop-in repeats the unit's `Exec=` line: after an update that
changes that line in the files, the drop-in keeps the old one until the script runs again.

## Where the data is

| Volume | What it holds | If you delete it |
| --- | --- | --- |
| `haskoin-btc-node` | The node's data folder: block and undo files, block index, coins, index of coin statistics, cookie | The node downloads and checks the whole chain again, and the store's database must be built again too |
| `haskoin-btc-store` | The store's database (a folder of flat files), and a bootstrap's temporary files while one runs | The store builds its database again from the node's files: hours on Bitcoin, about an hour on Bitcoin Cash |
| `haskoin-btc-sockets` | The sockets of Valkey and ZeroMQ | Nothing: they are made again at each start |

`podman quadlet rm` and an update keep the volumes; `podman volume rm` deletes them.

The installer can put the node's volume and the store's volume on chosen drives (`--node-drive`,
`--store-drive`): each is then a bind mount of a folder `haskoin-store/NET/node` or `.../store` on that drive,
written as a drop-in of the volume. Under SELinux the installer labels those folders `container_file_t`, so the
containers may write them. `podman volume inspect` still names the folder.

Valkey keeps nothing on disk, on purpose. It holds the tip of the store's fleet, the mirror of the node's mempool
and the cache of extended public keys, and a store rebuilds all of it when Valkey starts empty. A Valkey restored
from an older snapshot would be worse than an empty one: the store could answer from behind what it already showed
([one-fleet.md](one-fleet.md)).
