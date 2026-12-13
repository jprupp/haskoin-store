# Running in a Podman pod

How to run and look after the pod that [installing.md](installing.md)
installs: its containers, its ports, its logs, its data, and the few things
you may change. How the images and the units are made is in
[containers.md](containers.md).

## In short

The simplest way to run a store is a pod that holds all it needs: the node,
Valkey and the store, run by systemd. One pod serves one network, with its
own image, volumes and ports, so all six networks can run at once. You may
install it for yourself (rootless Podman) or for the whole machine
(`--system`). The store is meant to be run that way: when it loses its node
or its Redis, it stops, and systemd starts it again.

## Words used here

| Word | What it means here |
| --- | --- |
| **pod** | A group of containers that Podman runs together. They share one network, so each reaches the others on `127.0.0.1`. |
| **Quadlet** | Podman's generator of systemd services from small unit files (`.pod`, `.container`, `.volume`). |
| **rootless** | Podman run by an ordinary user, not by root, with that user's systemd (`systemctl --user`). |
| **pasta** | The network of a rootless pod: a program of yours that copies the traffic between the machine and the pod. |
| **bridge** | The network of a pod for the whole machine: a virtual network inside the kernel. |
| **drop-in** | A file in `NAME.d/` beside a unit, which adds to or overrides it. Drop-ins are yours: an install never touches them. |
| **cookie** | The password that the node writes in its data folder at each start; the store proves itself to the node with it. |

## What the pod holds

The one command of the README installs a pod for each network that you
name: from a pod package on Debian, Ubuntu and Fedora, built on the machine
by `containers/pod/install` elsewhere ([installing.md](installing.md)). For
Bitcoin, the pod `haskoin-btc` has three containers:

| Container | What runs in it |
| --- | --- |
| `haskoin-btc-node` | Bitcoin Core (Bitcoin Cash Node in a pod of Bitcoin Cash) |
| `haskoin-btc-valkey` | Valkey, the store's Redis |
| `haskoin-btc-store` | haskoin-store |

All three run one image, `localhost/haskoin-pod-btc`, which holds the store,
Valkey and the node and nothing else: no Linux distribution, no shell, no
package manager. The pod package holds it; the installer pulls it from
ghcr.io, or builds it with Nix ([containers.md](containers.md)).

The installer writes **Quadlet units**, which Podman turns into systemd
services. From then on systemd starts the pod at boot, and starts again any
container that stops. Nothing is fetched or built at boot, and nothing that
is installed refers to the checkout, so you may delete it. The package
manager upgrades a pod package; a pod built on the machine is upgraded by
the one command again ([Upgrading](installing.md#upgrading)).

![The pod: its containers, its volumes, its ports, and who talks to whom](figures/pod.svg)

Each program is given only the path of its configuration file and its
data folder: the node `-conf=/etc/haskoin/bitcoin.conf -datadir=/data`,
Valkey `/etc/haskoin/valkey.conf`. The store is given no setting but its
network, which the image names. It looks where it looks on any machine
([the README](../README.md#running)), and the pod puts things there: the node's data
folder is mounted, read only, at the store's `~/.bitcoin`, where
`bitcoin-cli` would look, and Valkey answers on port 6379 of the pod.
The store proves itself to the node with the node's cookie, the password
that the node writes in its data folder at each start, so no password is
written in any file. Every program runs as an ordinary user of its
container, on a read-only filesystem, with no privileges.

There are two ways to install the pods, each the one that Podman
documents for its case, from the same templates of units:

| | For yourself | For the whole machine (`--system`) |
| --- | --- | --- |
| Whose pods | yours: your **rootless Podman** (Podman run by you, not root) and your systemd (`systemctl --user`) | the machine's: root's Podman, and the machine's systemd, as Podman documents for system services |
| Commands | `systemctl --user ... haskoin-btc-pod` | `sudo systemctl ... haskoin-btc`, as for any service |
| The node, Valkey and the store run as | you | the system user `haskoin-store`, which the installer makes (no login, no home) |
| What runs as root | nothing | the installer and the uninstaller; Podman's own processes (Podman, `conmon`, which watches each container, the network helpers); not the programs of the containers |
| Network | pasta, a program of yours that carries the traffic | Podman's bridge, a virtual network of the kernel |
| Units in | `~/.config/containers/systemd/` | `/etc/containers/systemd/` (`/usr/share/containers/systemd/` for a [pod package](installing.md#the-pod-package-debian-ubuntu-fedora)) |
| Data and images in | `~/.local/share/containers/storage/` | `/var/lib/containers/storage/` |
| Starts at boot | when lingering is on (below) | yes, as the installer leaves it |

**What differs in security.** For yourself, nothing of the pod runs as
root: a program that broke out of its container would be you, an
ordinary account. For the whole machine, Podman itself runs as root, as
for any container of root, but the node, Valkey and the store do not:
they run as `haskoin-store`, with no privileges, so a program that broke
out would be that account, unless it also broke Podman or the kernel.
The second is the usual shape of a system service in containers; the
first gives away a little less ([For the whole
machine](#for-the-whole-machine-what-differs)).

## Native or pod?

You may run the store without a pod, compiled on your machine beside your
own node and Redis ([On the host](installing.md#on-the-host-ubuntu-2604-or-fedora-45)).
A pod is easier to install and to remove, keeps each program in its own
container, and needs nothing on the machine but Podman. Its cost is its
network: a rootless pod is reached through pasta, a pod of the machine
through the bridge. Measure your own load with `scripts/bench-web.sh` before
you choose: pasta spends CPU time of its own, most on large answers (clients
that send `Accept-Encoding: zstd` cost it less), and a busy machine is better
served by the machine's pod or a native store.

## The networks and their ports

Each network is a pod of its own, with its own image, volumes and ports
on the machine, so that all six can run at once:

| Network | Pod | The node's peers | The node's JSON-RPC (this machine only) | The store's HTTP API |
| --- | --- | --- | --- | --- |
| Bitcoin | `haskoin-btc` | 8333 | 127.0.0.1:8332 | 3000 |
| Bitcoin Cash | `haskoin-bch` | 8433 | 127.0.0.1:8432 | 3001 |
| Bitcoin testnet4 | `haskoin-btctest4` | 48333 | 127.0.0.1:48332 | 3002 |
| Bitcoin Cash testnet4 | `haskoin-bchtest4` | 28333 | 127.0.0.1:28332 | 3003 |
| Bitcoin regtest | `haskoin-btcreg` | 127.0.0.1:18444 | 127.0.0.1:18443 | 127.0.0.1:3004 |
| Bitcoin Cash regtest | `haskoin-bchreg` | 127.0.0.1:18544 | 127.0.0.1:18543 | 127.0.0.1:3005 |

A port without an address is published on every interface. Regtest is a
chain of your machine alone, so its pods publish all three ports on
`127.0.0.1` only. The names are the store's own names of the networks
(`--net`). The table of the installer, which Nix reads too for the
node's file, is [containers/pod/networks](../containers/pod/networks).
Nothing else is published: Valkey and the node's ZeroMQ are reached from
inside the pod only. A node whose peer port differs from its network's
default listens on that port itself (`port=` in its file), since it
tells its peers where to reach it.

On regtest you mine the blocks when you like; a store waits for the
first one:

```sh
podman exec haskoin-btcreg-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data \
  generatetoaddress 101 mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
```

**A firewall.** The node's RPC is never reached from another machine,
firewall or not. The peer port and the store's port are reached from
everywhere unless something stops them, and what can differs between the
two ways:

- **For yourself**, the ports are held by pasta, a program of yours on
  the machine, so a firewall treats them as any port of the machine:
  with `ufw`, `sudo ufw allow 8333/tcp` lets peers in.
- **For the whole machine**, no program of the machine listens on them:
  Podman's network helper, netavark, forwards each published port to the
  pod, and the machine's firewall sees forwarded traffic, not a port of
  the machine. On **Fedora**, firewalld lets it through: netavark puts the
  pods' network in the zone `trusted`, so the ports are open to everyone
  whatever zone you set, and `firewall-cmd --add-port` changes nothing. To
  keep the store to this machine, publish it on `127.0.0.1` in a drop-in
  of the pod (as in [A Unix socket](#a-unix-socket); regtest does so). On
  **Ubuntu** with `ufw` on, `ufw allow PORT/tcp` does nothing for the
  pods, and the node could not reach its peers either: so the installer
  adds the rules itself when `ufw` is on, each with a comment that starts
  with `haskoin-store-pod`, tells you in one line, and the uninstaller
  removes them. If you turn `ufw` on later, run the installer again, or
  give the rules yourself (containers.md, "The firewall of a system
  install").

## Logs and health

For yourself:

```sh
systemctl --user status haskoin-btc-pod haskoin-btc-node haskoin-btc-valkey haskoin-btc-store
journalctl --user -f -u haskoin-btc-store        # the store's log; -u haskoin-btc-node for the node
podman ps --pod                                  # the containers, and the node's health
curl -s http://localhost:3000/health | jq        # the store's checks (Health)
curl -s http://localhost:3000/block/best | jq
podman exec haskoin-btc-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data getblockchaininfo
```

For the whole machine, the pod and each of its containers are services
of the machine's systemd, and Podman is root's:

```sh
sudo systemctl status haskoin-btc haskoin-btc-node haskoin-btc-valkey haskoin-btc-store
sudo systemctl restart haskoin-btc               # the whole pod; stop and start alone too
sudo journalctl -f -u haskoin-btc-store          # the store's log; -u haskoin-btc-node for the node
sudo podman ps --pod
sudo podman exec haskoin-btc-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data getblockchaininfo
```

The image has no shell and no tools beside the three programs and their
clients (`bitcoin-cli`, `valkey-cli`): `podman exec` runs those, and
`podman volume inspect` names the folder of a volume on the machine, to
read its files there.

A pod starts at boot because its unit says so (`WantedBy=` in
`[Install]`). `systemctl enable` and `disable` refuse the services that
Quadlet, Podman's generator of units, writes ("transient or
generated"). To keep a pod from starting at boot, write a drop-in with
an empty `WantedBy=` (below), and `daemon-reload`:

```ini
# ~/.config/containers/systemd/haskoin-btc.pod.d/boot.conf
# (for the whole machine: /etc/containers/systemd/haskoin-btc.pod.d/boot.conf)
[Install]
WantedBy=
```

Remove the file and `daemon-reload` to have it start at boot again.

## For the whole machine: what differs

The units are written from the same templates in both ways; a few
lines differ. This is the way that Podman's manual,
`podman-systemd.unit(5)`, gives for services of the machine: units of
root in `/etc/containers/systemd/`, run by the machine's systemd, and
nothing between them and systemd.

- **Whose pods.** Root's Podman runs them; the programs inside run as
  the system user `haskoin-store`, whose ids the installer gives every
  container (Quadlet's `User=` and `Group=`, in the drop-in
  `/etc/containers/systemd/haskoin-btc-.container.d/user.conf`). There is
  no user namespace: the ids inside are those of the machine, so `ps`
  shows `haskoin-store`, and the files of the volumes are its own
  (Podman gives a volume to that user as it mounts it, the `U` of the
  units). No sub-ids and no lingering are needed.
- **The service.** `haskoin-btc.service` is the pod's own service, which
  Podman writes from `haskoin-btc.pod` (its `ServiceName=`); each
  container is a service of its own, `haskoin-btc-node` and the others,
  which stops with the pod. Stopping the pod waits for the node, which
  may take up to ten minutes to write its data. A container that stops
  is started again by its service five seconds later.
- **What runs as root:** the installer and the uninstaller, which you
  run with `sudo`, and Podman's own processes: Podman as it starts the
  pod, `conmon`, which watches each container, `catatonit`, the pod's
  first process, and the network helpers. The node, Valkey and the
  store run as `haskoin-store`. The image is built in your own rootless
  Podman, not root's, so that Nix's builder, which needs loosened
  settings of its container, never runs as root.
- **The network.** The pods are on a bridge of their own, `haskoin-store`
  (10.89.88.0/24; the unit `haskoin-store.network`), not pasta. The node's
  RPC, published on `127.0.0.1`, arrives from the bridge's gateway, which
  the node lets in (`-rpcallowip=10.89.88.1`); the cookie is still needed.
- **The logs.** In the machine's journal, by service: `sudo journalctl
  -u haskoin-btc-store`.

## Your own Valkey or Redis

Valkey is the one part of the pod that can be left out: no other unit
requires it, and the same image serves with it or without it, so the
change needs no build. The installer does it, as the layout of the pod
([docs/installing.md](installing.md#the-three-layouts-of-a-pod)):

```sh
containers/pod/install --redis redis://redis.example.com:6379 btc
# with a password: one line in a file that only you read, never in the URL
containers/pod/install --redis redis://redis.example.com:6379 --redis-auth ~/redis.pw btc
```

The pod's Valkey then never starts, and the store gets the address from
a file beside the units that only you (or root) can read. The pod keeps
this layout at every upgrade; `--full` brings Valkey back. `install.sh`
takes the same options, and asks on a terminal.

A Valkey or Redis on this same machine, which listens on its loopback
only as distributions install it, is not reachable from the pod by
itself: the pod's `127.0.0.1` is its own. Forward the pod's port 6379 to
it, in a drop-in of the pod, and name it `--redis redis://127.0.0.1:6379`:

```ini
# ~/.config/containers/systemd/haskoin-btc.pod.d/redis.conf
[Pod]
Network=
Network=pasta:--host-lo-to-ns-lo,-T,6379
```

pasta is the network of rootless Podman, and `-T 6379` makes it forward
port 6379 of the pod's loopback to the same port of the machine's. The
empty `Network=` clears the pod's own line, so the second line repeats
its option (`--host-lo-to-ns-lo`, which lets the published JSON-RPC port
reach the node). For a Redis on another port of the machine,
`-T,6379:6380` forwards the pod's 6379 to the machine's 6380. For the
whole machine there is no pasta: the pod reaches the machine at the
bridge's gateway, `10.89.88.1`, where the Redis must listen too:
`--redis redis://10.89.88.1:6379`. A Valkey bound there needs
`net.ipv4.ip_nonlocal_bind=1` (a file in `/etc/sysctl.d`): the bridge
exists only while a pod runs, so without it Valkey fails at boot, when it
starts before the pods.

Drop-ins are yours: a new install never touches them, and the
uninstaller removes them only with `--data`. The installer's own,
`layout.conf` and `secrets.env`, are the exception: they hold the
layout, and go with the pod.

## A Unix socket

The store can serve its API on a Unix socket in a folder of the machine
rather than on a port: two drop-ins, one for the store's `--socket`
option (Unix sockets of the API) and a folder that systemd makes
for the service, one to publish only the node's ports:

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

The empty `PublishPort=` clears the pod's list of ports, so the second
file publishes the node's two ports again and no longer the store's. On
another network, list that network's two ports (the table above, with
the node's own RPC port inside the pod, as in its `.pod` unit). The `z`
of the volume gives the folder the SELinux label of a container's
files, without which a machine where SELinux is on, such as Fedora,
keeps the store from making the socket. After `daemon-reload` and a
restart of the pod, the socket is
`/run/user/$(id -u)/haskoin-btc/api.sock`, owned by you:

```sh
curl --unix-socket "/run/user/$(id -u)/haskoin-btc/api.sock" http://localhost/health
```

For the whole machine the drop-ins go in `/etc/containers/systemd/`,
the volume's line ends in `:z,U` (so that the folder, which systemd makes
for root, is given to `haskoin-store`), and the socket is
`/run/haskoin-btc/api.sock`, owned by `haskoin-store`: `sudo curl
--unix-socket /run/haskoin-btc/api.sock http://localhost/health`. The
NixOS module's `socket` option does the same. A proxy that runs as
another user is better served by the store's port on `127.0.0.1`.

## What the pod's node has on, and off

The node in the pod has on what the store needs, and what a plain full
node of the network has, and nothing more. Each option is in its
configuration file, `/etc/haskoin/bitcoin.conf` in the image, which Nix
writes from [nix/settings.nix](../nix/settings.nix). Each is named even
where the node's default is the same, so that a new default of a new
node changes nothing. To read the file of a running pod:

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

The node reads that file alone: a `bitcoin.conf` in its data folder
would stop Bitcoin Core, which refuses a file there that it is told to
ignore. An option of your own goes on the node's command line, in a
drop-in, after the two that the unit gives (below).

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

then `systemctl --user daemon-reload` and `systemctl --user restart
haskoin-btc-node.service`. The store goes on using the cookie, which
the node still writes. Bitcoin Cash Node takes the same option.

## Where the data is

| Volume | What it holds | If you delete it |
| --- | --- | --- |
| `haskoin-btc-node` | The node's data folder: its block and undo files, the index of its blocks, its coins, its index of coin statistics, its cookie | The node downloads and checks the whole chain again, and the store's database, which names places in those files, must be built again too |
| `haskoin-btc-store` | The store's database (RocksDB), and the temporary files of a bootstrap while one runs | The store builds its database again from the node's files: hours on Bitcoin, about one on Bitcoin Cash |
| `haskoin-nix` | Only where the image was built (not pulled): Nix's store, every package that the builds downloaded or compiled, of every release installed, for the next build | The next build compiles everything again |

Each network has its two volumes, named after its pod; `haskoin-nix`,
if there is one, serves them all (it is the volume of `nix/run` too, for those who work
on the store). They are folders under the folder of the first table
(`podman volume inspect` names it), owned by you in your pods, and by
`haskoin-store` in the machine's: the programs run as the user whose pod
it is. For the whole machine, `haskoin-nix` is the volume of the person
who ran the install, in that person's own Podman.

`haskoin-nix` grows by a store and its libraries with each release that
you install (about 1 GB when the libraries change), and is never
cleaned by itself. Nix's garbage collector, run in its container,
removes what the installed images do not need (the installer keeps a
link to each in `/nix/var/haskoin-pod/`), at the cost of a longer next
build:

```sh
podman run --rm -v haskoin-nix:/nix docker.io/nixos/nix nix-collect-garbage
```

Valkey has no volume, on purpose. It holds the tip of the store's fleet,
the mirror of the node's mempool and the cache of extended public keys,
and a store rebuilds all of it when Valkey starts empty: the tip from
its database, the mempool from the node, the cache as requests ask. A
Valkey that came back from a snapshot of an older state would be worse
than an empty one: it could make the store answer from behind what it
already showed ([one-fleet.md](one-fleet.md)).

## Checking the image

The published images are only as good as the way to check them, and
anyone can. Nix builds the same image bit for bit on any machine (every
file dated 1970, every package at a fixed path, the layers in a fixed
order), so the source of a release gives back the image that ghcr.io
serves.

What you run: the digest of the installed image is the one that the
release's table `containers/pod/images` names (here btc; the table also
lists the other networks):

```sh
podman image inspect --format '{{.Digest}}' localhost/haskoin-pod-btc:latest
```

That the image is the source's: build it from the release's tag and
compare its *content ID*, the SHA-256 of its configuration, which names
the SHA-256 of every layer, with the published one's (the last column
of the table). Both commands must print the same:

```sh
v=3.0.0 net=btc
ref=$(curl -sf "https://raw.githubusercontent.com/jprupp/haskoin-store/v$v/containers/pod/images" \
  | awk -v n="$net" '$1 == n { print $3 }')
"$(nix build --no-link --print-out-paths "github:jprupp/haskoin-store/v$v#pod-$net")" > pod.tar
skopeo inspect --config docker-archive:pod.tar | jq -S -c . | sha256sum
skopeo inspect --config "docker://$ref" | jq -S -c . | sha256sum
```

The image's own ID won't do: the push to ghcr.io writes the same
configuration with other bytes. Nix compiles the store and the node
from source, most of an hour, so the check trusts no build of ours;
with the project's binary cache added to Nix's settings
([The binary cache](installing.md#the-binary-cache)) it takes
minutes.
