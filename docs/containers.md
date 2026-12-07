# The store's own node and Valkey

How a store runs its own full node and its own Valkey, each in a
container that only lives while the store does, and when it does so at
all. The code is `Haskoin.Store.Container` and its modules, and the start
of the store that uses them, `Haskoin.Store.Start`; the tests are
`Haskoin.Store.ContainerSpec`, `Haskoin.Store.Container.RedisChoiceSpec`
and `Haskoin.Store.StartSpec`.

## In short

A store needs a full node to follow, and a Redis to keep its pool in.
Most users want neither to be their problem. So when the user gives
neither, the store starts each itself, with rootless Podman
([When Podman is needed](#when-podman-is-needed)):

1. It builds the image of the node from a recipe that it carries. The
   node is the official release of Bitcoin Core or Bitcoin Cash Node, and
   the build refuses any archive whose SHA-256 is not the one that this
   release of the store pins.
2. It starts the node with its data directory on the host. The node's
   block files are the store's: there is no second copy.
3. It talks to the node through two Unix sockets: JSON-RPC and ZeroMQ.
4. The node is a normal node of the network: it takes peers on its
   peer-to-peer port, and connects to others. Given the user's peers, it
   connects to them only, and takes none
   ([Peers](#peers-the-users-own-nodes-only)).
5. It starts Valkey the same way, on a third Unix socket.
6. No program runs as root of its container, and none can become root
   there: the node runs as the store's own user, Valkey as a user of its
   own, both with no privilege at all.
7. When the store stops, or dies, both containers stop cleanly by
   themselves.

Only then does the store need rootless Podman, and a range of subordinate
ids for its user: see [Installation](#installation).

## When Podman is needed

Only when the store starts a container, and it starts one only for what
the user did not give:

- **Its own node**, when the user gives no node (`--node-rpc`) and none
  runs where `bitcoin-cli` with no argument would find it, or with
  `--own-node`. The decision is `Haskoin.Store.Resolve`, tested whole
  without Podman; the README, "Running", has the rule. The network is
  `--net`, or else the default, the largest network, which today is
  Bitcoin.
- **Its own Valkey**, when the user sets no Redis and none runs on the
  default port ([Which Redis](#which-redis-the-users-the-machines-or-its-own)).

Nothing in this library touches Podman before that: not loading a
module, not reading options, not the choice of a Redis. Starting a node
or a Valkey checks Podman first (`checkPodman`, the first step of
`startNode` and `startValkey`), and every refusal of that check ends by
saying what the user can do instead of setting up Podman: run a bitcoind
of the user's own with ZeroMQ, and a Redis on the default port or one set
by its address.

## Which Redis: the user's, the machine's, or its own

`chooseRedis` (`Haskoin.Store.Container.RedisChoice`) decides, and does
nothing else: no Podman, no write, only a probe of the default port. In
order:

1. **A Redis that the user set** is used as set, and not probed: the store
   connects to it, and makes no container.
2. **A Redis on the default port**: something accepts a connection on
   `127.0.0.1:6379`, or, when that is refused, on `[::1]:6379`. It is
   asked `PING`, and used if it answers `+PONG` (tested on both
   addresses, with Valkey).
3. **Nothing there**: both connections refused (or the machine has no
   `::1`). The store runs its own Valkey (tested).

Anything else on the default port is an error that says what to do,
never a quiet fall-back to the store's own Valkey:

| What the default port does | Error | Tested with |
| --- | --- | --- |
| answers, and not as Redis | `DefaultNotRedis`, with its first line | a server that sends an SSH banner |
| demands a password | `DefaultNeedsCredentials`: set the address with them | Valkey with `requirepass` |
| answers `PING` with another error | `DefaultRefusedPing` | not tested |
| accepts and says nothing for 5 s | `DefaultSilent` | a server that never answers |
| fails otherwise than refused | `DefaultUnreachable` | not tested |

The wait of 5 seconds is Redis's and Valkey's own `busy-reply-threshold`
(formerly `lua-time-limit`): after it, even a server that runs a long
script answers its other clients, with `BUSY`.

Unix sockets are not looked at. A distribution's Redis or Valkey may
listen on one (`/run/redis/redis-server.sock`, `/run/valkey/valkey.sock`)
and on no port: set it as the store's Redis to use it.

### Sharing a Redis with other programs

Finding a Redis on the default port means that the store may share it.
What the store's code does there (read, not tested against a shared
server):

- Every key and its two pub/sub channels (`fleet:built` and
  `fleet:cleared`) are under the prefix `hs3:NETWORK:` (`cachePrefix`),
  and nothing writes outside it.
- Nothing calls `FLUSHDB`, `FLUSHALL`, `SCAN`, `CONFIG` or the commands of
  persistence. It uses database 0 unless the address names another.
- Nothing walks the keyspace. The emptying of the pool and of the cache
  (the `!WIPE` step of `atomic.lua`) deletes the keys of an index that
  the same script keeps, one set for `pool:` and one for `fx:`, under
  `hs3:NETWORK:areas:` (`docs/concurrency.md`, "The index of an area").
  What it costs depends on the store's keys, and not on what else the
  database holds.
- The store does not set the eviction policy. It refuses a server whose
  policy may evict keys with no expiry (`allkeys-*`), whatever its
  `maxmemory` now, since the store's keys have none (`evictionProblem` of
  `Haskoin.Store.Startup`, read from `INFO memory`).

Its own Valkey has none of these concerns: it never evicts and serves the
store alone.

## Words used here

| Word | What it means here |
| --- | --- |
| **container** | A program run by Podman in a filesystem of its own, from an image. |
| **image** | The filesystem that a container starts from, built from a **recipe** (a Containerfile). |
| **rootless** | Podman run by an ordinary user, not by root. |
| **subordinate ids** | Ids that the system gives a user for its containers (`/etc/subuid`, `/etc/subgid`). |
| **owner** | The store that started a container. A container never runs without its owner. |
| **owner socket** | A Unix socket on which the owner listens, and to which the container stays connected. |
| **run directory** | The directory of the sockets and lock files: `run/` below. |
| **data directory** | The node's own directory: its blocks, its chain state, its mempool file. |
| **pin** | A value that a release of the store fixes for good: the node's version and the SHA-256 of its archive. |

## What is pinned, and what is trusted

| What | How it is fixed | Who vouches for it |
| --- | --- | --- |
| The node's binary | SHA-256 of the release archive, per node and architecture | Us (below) |
| The base image | Ubuntu 26.04, by the digest of its multi-architecture index | The digest itself |
| Ubuntu's packages | The Ubuntu archive at a fixed snapshot date | Ubuntu's signatures, checked by apt |

The node's binary is the only thing that the store pins by its own hash:
the hash was checked against the signed checksums of the release when it
was pinned. The base is fixed by its digest: a registry serves those
bytes or nothing. The packages are fixed by a date and vouched for by
Ubuntu.
The store does not check a signature and does not build from source: the
owner chose a hash checked once, by hand, against the signatures of the
release's builders, over a check of signatures at every build. A release
of the store can only ever run the bytes it was released with.

The base is named by digest, not by the tag `26.04`. A rebuild months
later gives the same base, even after Ubuntu has published newer images
under that tag. The price: security fixes of the base come only with a
new release of the store.

What the node needs beside its binary comes from Ubuntu's own packages:
`ca-certificates` for the archive's HTTPS, `curl` for the download (in a
stage that is not part of the image), `sha256sum` (in the base) for the
check, `socat` for the RPC socket, `libatomic1` for Bitcoin Cash Node's
daemon, and `valkey-server` for Valkey.
Nothing comes from a third-party repository, and nothing is built from
source.

Where the archives come from:

- **Bitcoin Core**: `https://bitcoincore.org/bin/bitcoin-core-32.1/`, the
  project's own site, by a versioned URL.
- **Bitcoin Cash Node**: the project's own site has no versioned folder
  for 29.2.0 (`download.bitcoincashnode.org/releases/` stops at 29.1.0;
  29.2.0 is only under `latest/`, which moves with the next release). So
  the recipe uses the versioned URL that the project's download page links
  to, on its GitHub releases. The pinned hash guards either.

## The images

There are three: `haskoin-store-bitcoin-core`, `haskoin-store-bitcoin-cash-node`
and `haskoin-store-valkey`. Each is tagged by a hash of its recipe, as in
`localhost/haskoin-store-bitcoin-core:3f2a…`. A new recipe is a new tag,
so a store never runs an image built from another recipe, and two
releases of the store on one machine each find their own.

All three start with the same steps: Ubuntu, its certificates, and
`socat`. Podman keeps every step it builds, and reuses it when the step
and those before it are the same, so these are fetched once for all
three. After them, each image adds only what it runs: the node's binaries
in a node image, `valkey-server` in Valkey's. A node image has no
`valkey-server` and no `curl`, and Valkey's has no node (tested in
`ContainerSpec`). A base shared with the store's test image, with `curl`
and `valkey-server` in it, was rejected: it would save one step of apt on
a developer's machine, and put a Valkey in every node.

A node's image has three stages:

1. **Fetch.** Install `curl`, and download the archive. This step does
   not name the hash.
2. **Check.** Compare the archive's SHA-256 with the pin. A mismatch stops
   the build with a line that names both hashes; the store reports it as
   `ReleaseHashMismatch`. Then unpack it.
3. **Final.** The base, with the libraries that the daemon loads and the
   base lacks (`nodeLibraries`: `libatomic1` for Bitcoin Cash Node, none
   for Bitcoin Core, checked with `ldd`), and what was unpacked copied in.
   The archive and `curl` are in no layer of the image. `ContainerSpec`
   checks that `ldd` finds every library of the daemon in the image, so
   that a library that only another package brought in cannot go
   missing unseen.

Because the fetch does not name the hash, a recipe that differs only in
its hash finds the download in Podman's cache. The test of a wrong hash
uses this: it downloads nothing.

Valkey's image is the base with `valkey-server` and the entry point. Ubuntu's `valkey-server`
package is used rather than the Valkey project's image, for two reasons:
the base has `socat`, which the entry point needs and the upstream image
does not, and one base to pin and to trust is less than two.

### What a build needs

The network:

- `docker.io`, for the base;
- `archive.ubuntu.com` and `snapshot.ubuntu.com`, for the packages;
- `bitcoincore.org` or `github.com`, for the node.

Without them, `podman build` fails, and the store reports
`ImageBuildFailed` with the last lines that it printed. The snapshot
service sometimes answers 503: apt tries each file again eight times, and
a build that still fails can be run again, from the step that failed.
Each build writes its context in a folder of its own under the store's
work directory, removed afterwards, so two stores, or two tests, can
build the same image at once (tested: six copies of the container spec
at once).

## The node's container

### Files: the store reads the node's blocks directly

The node's data directory is a directory of the host, mounted in the
container at `/data`. Both nodes write their block files `0600` in a
folder `0700`, so only the owner reads them. So the node runs, inside its
container, as the store's own user and group (`--userns=keep-id`): every
file that it writes belongs to the store's user on the host, and the
store reads `blocks/` with no copy and no change of owner (tested: the
owner of `blk00000.dat` is the user who ran the test, who reads it).

The options that this takes:

- **`--userns=keep-id`.** The store's user id is the same inside the
  container and outside, and the container's root is the first id of the
  user's subordinate range. No process of the container runs as that root
  (see [Users and protections](#users-and-protections)).
- **`--security-opt label=disable`.** With SELinux enforcing, a container
  may only read files labelled for containers. Relabelling (`:Z`) would
  rewrite the label of every file of a data directory of hundreds of
  gigabytes, and would take them away from the store's other readers. So
  SELinux separation is turned off for these two containers. It also lets
  the container connect to the owner socket that the store made. (Tested
  on Fedora with SELinux enforcing: without it, the container cannot
  write to a mounted directory.)

Bitcoin Core obfuscates its block files with the key in `blocks/xor.dat`;
Bitcoin Cash Node does not. The store reads both.

### Sockets: no port of the machine for the store

Everything meets in the run directory, which only the store's user can
enter (`0700`). The node's container mounts it at `/run/haskoin`.
Valkey's container mounts only its folder `valkey/`, open to all
(`0777`), at the same place:

| Socket | Who makes it | What it is |
| --- | --- | --- |
| `zmq.sock` | the node | ZeroMQ, published by the node itself |
| `rpc.sock` | `socat` in the container | JSON-RPC, joined to the RPC port on the container's 127.0.0.1 |
| `node-owner.sock` | the store | the owner socket of the node |
| `valkey/valkey.sock` | Valkey | Valkey's only way in, `0666`: it listens on no port |
| `valkey/valkey-owner.sock` | the store | the owner socket of Valkey |

An owner socket is `0666`, so that Valkey, which runs as another id than
the store's, can connect to it. The folders above keep every other user
of the machine away from the sockets.

The node is given the address of `zmq.sock` as each node reads it.
Bitcoin Core takes `unix:PATH`, and refuses to start on `ipc://PATH`,
which it reads as a host and a port (`init.cpp`, the check of ports).
Bitcoin Cash Node takes `ipc://PATH`, as libzmq names it. Neither node
serves JSON-RPC on a Unix socket, hence `socat`.

`socat` was chosen as the relay because it is the smallest thing that
does it: one Ubuntu package, one command line, a process per connection.
It listens with room for 64 connections that it has not taken yet
(`backlog=64`, the node's own `-rpcworkqueue`): with its default of five,
the store's calls at once, a fetch of the mirror in four parts among
them, fill it, and the store's client, whose sockets do not wait, fails
to connect.
The alternatives were a relay written for the store (in Perl, which the
base has), or the RPC published on a TCP port of the host, which every
local user could then reach.

A Unix socket path has at most 107 bytes on Linux. A run directory whose
sockets would be longer is refused (`SocketPathTooLong`).

### What the node is given

| Argument | Why |
| --- | --- |
| `-datadir=/data` | the mounted data directory |
| `-conf=/dev/null` | no `bitcoin.conf`: the node runs with what the store gives it |
| `-server=1`, `-printtoconsole=1` | the RPC, and the log on the output that the store reads |
| `-disablewallet=1` | no wallet: its RPC methods do not exist (tested: `getwalletinfo` answers -32601) |
| `-prune=0` | the store reads every block file |
| `-coinstatsindex=1` | the count of the coins at a height of the past, which a bootstrap checks its own against ([bootstrap.md](bootstrap.md)) |
| `-rpcauth=haskoin-store:SALT$HMAC` | the store's credentials, made at each start |
| `-zmqpubhashblock`, `-zmqpubhashtx` | on `zmq.sock` |
| `-zmqpubsequence`, on Bitcoin Core | Bitcoin Cash Node has no `sequence` topic |
| `-zmqpubhashds`, on Bitcoin Cash Node | its double-spend proofs, which the keeper reads |
| the chain's flag, port and RPC port | `-regtest`, `-testnet`, `-testnet4` or none |

### Credentials

At each start, the store makes a password of 32 random bytes from the
kernel, and keeps it in memory. The node is given only its salted HMAC,
as Bitcoin Core's `share/rpcauth/rpcauth.py` makes it. What `podman
inspect` or the node's log shows is that HMAC, never the password. The
node still writes its own cookie file in its data directory, readable by
the store's user only.

### Peers: the user's own nodes only

Given peers (`P2pOnly`), the node connects to them and to no other,
finds no address, accepts no connection, and Podman publishes no
peer-to-peer port. Each peer is given as `-connect`, and every option
that would discover or accept is set off explicitly, from each node's
source (`onlyPeers` cites the lines):

| Option | Bitcoin Core 32.1 | Bitcoin Cash Node 29.2.0 |
| --- | --- | --- |
| `-connect=PEER`, each | yes | yes |
| `-listen=0`, `-dnsseed=0` | yes (what `-connect` soft-sets) | yes (the same) |
| `-discover=0`, `-natpmp=0`, `-listenonion=0` | yes (what `-listen=0` soft-sets) | yes (the same) |
| `-i2pacceptincoming=0` | yes | no I2P |
| `-upnp=0` | read as `-natpmp` since 29.0 | yes |
| `-fixedseeds=0` | yes | no such option |

Tested on regtest for both nodes,
with the shared node of each as the only peer: `getpeerinfo` shows one
outbound connection, to that peer; every connection the node tried, in
its log with `-debug=net`, is to it; the node printed `DNS seeding
disabled`; `getnetworkinfo` shows no local address; in the container
nothing listens on TCP but the RPC; `podman port` shows nothing. Regtest
has no DNS seeds and no fixed seeds, so their absence there proves less
than the options and the source do.

A peer is `HOST`, `HOST:PORT`, `[IPV6]` or `[IPV6]:PORT`, as both nodes
split it (`SplitHostPort`); with no port, the node uses the chain's.
Neither node refuses a malformed one: a bad port stays in the host's
name, whose lookup fails, and the node tries it forever. So `parsePeer`
refuses it first (`MalformedPeer`), and also refuses:

- **`127.0.0.1`, `::1` and `localhost`.** In the container the loopback
  is the node itself. The machine is `host.containers.internal`, which
  Podman puts in the container's `/etc/hosts`; under `pasta` it is
  `169.254.1.2`, which reaches the host's own address on its default
  route, not its loopback (checked with Podman 6.2.1: a server bound to
  `0.0.0.0` or to that address is reached, one bound to `127.0.0.1` is
  not). A bitcoind of the machine listens on all addresses by default, so
  `host.containers.internal:8333` reaches it; one bound to `127.0.0.1`
  only cannot be a peer of the store's node.
- **Onion and I2P addresses**: the node has no proxy to reach them.

Addresses that the peers send are kept in the node's `peers.dat`, and
never dialled.

### Ports of the host

- **Peer-to-peer:** published by default on the address and port that the
  caller gives (for the store, `0.0.0.0` and the network's port), so that
  the node takes peers as any node does. It can be left unpublished; the
  node still connects out (tested: `podman port` lists nothing). With
  peers given, the node does not listen and nothing is published.
- **JSON-RPC:** published on `127.0.0.1` only, and only when the caller
  gives credentials for it (the store reads `NODE_RPC_USER` and
  `NODE_RPC_PASSWORD`). The node is then given a second `-rpcauth` for
  them. It still binds and allows its loopback only (`-rpcbind=127.0.0.1`,
  `-rpcallowip=127.0.0.1`), as when nothing is published: the published
  port leads to a second port of the entry point's `socat`
  (`openRpcPort`, 9332), which joins each connection to the node on the
  container's loopback. Podman's forwarder does not connect from that
  loopback: with pasta (Podman 6.2.1), a connection to the published port
  on the host's `127.0.0.1` reaches the container from the host's own
  network address, which pasta copies into the container (checked:
  `192.168.1.47` on this machine). An allowed range of the node would have
  to name that address, which changes with the machine and its network;
  `rpcallowip=0.0.0.0/0` would let in every address that reaches the
  container's port. Tested: from each address of the
  container but its loopback, the node's own port refuses the connection
  and the entry point's answers. The user's tools reach it as they would a
  node run on the machine (tested, with a wrong password answered 401).

### Ready

The node is ready when it prints `init message: Done loading`. Both nodes
print it right after their RPC leaves its warm-up (`init.cpp`,
`SetRPCWarmupFinished`, then `InitMessage`). So it is an event, and the
store does not poll. One call of `getblockchaininfo` then checks it. An
answer -28 (the warm-up) there would contradict the order of the sources:
it is reported as `NodeNotAnswering`, and the start fails, rather than
being tried again on a timer.

## Users and protections

A container is a boundary, not a wall: its programs share the kernel of
the machine. So each layer below takes something away from a program
that an attacker took over, through the node's peer-to-peer port for one.

Each layer, what it takes away, and how that is known:

- **Subordinate ids.** Every id of a container but the store's own is an
  id that no one on the machine uses. Root of a container is such an id,
  not the store's user. `checkPodman` refuses a user without them
  (tested).
- **An unprivileged user inside.** The node runs as the store's user and
  group, Valkey as the user `valkey` of its package. Neither runs as root
  of its container, and neither can become root there (tested: the first
  process is not uid 0, and `setpriv --reuid=0` is refused).
- **`--cap-drop all`.** No capability, now or later: the effective and
  the bounding sets are empty (tested).
- **`no-new-privileges`.** A set-user-id file gives nothing (tested:
  `NoNewPrivs` is 1).
- **`--read-only`.** The programs write only to the folders mounted for
  them (tested: a write to `/` is refused).
- **Seccomp.** Podman's default filter of system calls stays on (tested:
  `Seccomp` is 2).
- **A limit on processes.** 2048, where the cgroups allow a limit (tested
  where they do; see below).
- **No network for Valkey.** Valkey has only the loopback of its own
  namespace, and listens on no port (tested: its only interface is `lo`).

SELinux is the layer not used: `label=disable` turns its separation off
for these two containers, for the reasons in
[Files](#files-the-store-reads-the-nodes-blocks-directly).

### Who each program is on the host

- **The node** is the store's own user. It has to be: it writes the
  block files that the store reads, and both nodes write them `0600` in a
  folder `0700`. A node that escaped its container would be the store's
  user, with the store's files. Inside, it is no more than that user.
- **Valkey** is an id of the store's subordinate range (on the test
  machine, 524387), with no group of the store's user. Its folders are
  open folders inside folders that only the store's user can enter. So a
  Valkey that escaped its container would have neither the store's user
  nor any of its groups, and could not even reach its own files on the
  host. Its socket is `0666`, so that the store connects to it; the
  folder above keeps every other user away. The store owns the folders,
  so it removes Valkey's files as its own (tested), with no
  `podman unshare`.

An alternative for Valkey was the store's group as a supplementary group
of Valkey, with folders `2770`. It works, and was rejected: an escaped
Valkey could then read what the store's user leaves to its group.

### What the store says it has

At each start the store reads, from `/proc` of the host, what the kernel
enforces on the first process of each container (`Protections`): its
user and group on the host, its capabilities, `NoNewPrivs`, seccomp,
whether its root is read-only, its network interfaces and the limit on
its processes, and logs it in one line with the container's other
start-up lines. It is what is in force, not what was asked for. A reading
that fails is logged as a warning, and the container runs on.

The limit on processes needs a cgroup of the container's own. Rootless,
with no systemd of the user (Podman then falls back to the `cgroupfs`
manager), the runtime makes no cgroup where the user's cgroup is not
delegated, and then refuses every limit: crun says "cannot set limits
without cgroups". Podman itself sets no default limit there. So the store
first starts a container of the image's `/bin/true` with the limit; if
Podman refuses it, it starts the real one without, and `Protections` says
why (`PidsLimitRefused`, with what Podman said).

### The helpers that set up the user namespace

`newuidmap` and `newgidmap` are set-user-id programs of the system. Podman
runs them when it makes its user namespace, once until the next boot, to
map the user's subordinate range into it (checked on this machine:
`newuidmap PID 0 1000 1 1 524288 65536`, and the same for groups). The
containers do not run them.

### What stays exposed

Whatever the setup:

- The node's peer-to-peer port is open to the Internet, exactly as for a
  `bitcoind` run directly on the machine. A flaw of the node that a peer
  can reach runs as the store's user, inside the layers above.
- The node's RPC, when it is published on 127.0.0.1 for the user's tools,
  is reached by every local user who has its password.
- The kernel is shared, as with every container: a flaw of the kernel
  passes every layer.
- Podman, its monitor `conmon` and `pasta` run as the store's user.

## Owned: the containers run only while the store does

A container outlives the program that started it: Podman's monitor keeps
it running. A store killed with `SIGKILL` runs no cleanup. So each
container watches its owner itself:

1. Before it starts a container, the store listens on its owner socket.
2. The entry point of the image connects to it, and holds the connection.
3. When the connection ends, the entry point sends `SIGTERM` to the node
   or to Valkey, which stops as at any clean stop: the node flushes its
   cache and writes its mempool, Valkey writes its snapshot.
4. The kernel closes the store's end however the store ends. If no store
   listens, the connection fails at once, and the program stops.

The store's ends of the socket are close-on-exec, and every `podman` that
it runs has its other descriptors closed. A child process that kept the
connection would keep the container running after the store died.

The alternative was to run `podman run` as a child with a signal on the
death of its parent (`PR_SET_PDEATHSIG`). That signal follows the death
of the thread that made the child, which in GHC's threaded runtime is any
thread; it needs a helper program to set; and Podman passes it on only
while the `podman` process lives. The owner socket needs none of that.

Tested: the test kills the owner of a node with `SIGKILL`; the container
stops by itself, the node's log ends with `Shutdown: done`, and its
`mempool.dat` is written.

### The exit is an event

The store runs `podman run` attached, as a child. Its exit is the exit of
the container, with the exit code of the node: the caller waits on it
(`nodeExited`, an `Async`), and is never asked to poll. Every line that the
container prints goes to the caller's log as it comes.

### A clean stop

1. The RPC `stop`.
2. A wait for the container to exit, with no bound. A node can take
   minutes to flush a large cache, and a stop that killed it would cost a
   long replay at the next start. The progress of the wait is the node's
   own log, line by line.
3. If the RPC fails, the store closes the owner connection instead, which
   sends the same `SIGTERM`; the failure goes to the log.

Bitcoin Cash Node waits 30 seconds at its stop for each open connection
of its RPC to close (tested: a client that kept an idle connection made
its stop take 30 seconds, and 1 without it). A client of the published
RPC, or of `rpc.sock`, should not keep idle connections open.

Nothing in the store kills a node. A service manager that stops the store
must give it time: set `TimeoutStopSec=` of its unit to minutes, not the
default 90 seconds, on a large node.

### One owner for a directory, and stale containers

A lock file in the run directory (`node.lock`, `valkey.lock`) says which
store owns the containers. It is the kernel's lock, so a store that dies
lets it go. A second store on the same directory is refused
(`DirectoryInUse`, tested).

Each container carries the label `io.haskoin.store.directory` with the
absolute path of its data directory. With the lock held, a container that
carries the label is from an earlier run whose owner is gone. The store
waits for it to exit (`podman wait`: it is stopping already, since its
owner connection closed), and removes it. The containers run with
`--rm`, so this only happens when Podman's cleanup did not.

## The version of the data directory

The data directory holds `haskoin-store-node.version`: the node and the
version that last ran on it, as `bitcoin-core 32.1`. At each start:

| The file says | The store |
| --- | --- |
| nothing, and the directory is empty | starts, and writes its own version |
| the same node, an older or the same version | starts, and writes its own version |
| the same node, a newer version | refuses: `NodeDirectoryNewer` |
| the other node | refuses: `NodeDirectoryOtherKind` |
| nothing, and the directory has files | refuses: `NodeDirectoryUnversioned` |

A node upgrades its databases on the way up and not down, so a store
that pins an older node must not open a directory of a newer one. To use
an existing node's directory, write the file by hand with the node and
the version that last ran on it.

## Upgrading the pinned node

1. Take the new release's checksums file, and check its signatures: for
   Bitcoin Core, `SHA256SUMS` and `SHA256SUMS.asc` against the keys of
   `bitcoin-core/guix.sigs`; for Bitcoin Cash Node, the signed
   `SHA256SUMS` of its announcements against
   `contrib/gitian-signing/pubkeys.txt`.
2. Change `coreRelease` or `bchnRelease` in
   `Haskoin.Store.Container.Image`: the version, the URL and both hashes.
3. Run `haskell-dev test Container`. The new recipe is a new tag, so the
   new image is built; the old one stays for an older store.

A store with the new pin takes a directory of the old node, and writes
its new version there. The old store then refuses that directory.

## Installation

This section applies only to a store that runs a node or a Valkey of its
own ([When Podman is needed](#when-podman-is-needed)). A store given a
bitcoind with ZeroMQ and a Redis needs none of it. The store runs its
containers with rootless Podman, as the user that runs the store, and
that user needs a range of subordinate ids. The store never
runs as root of the machine, and never changes the system: it checks what
it needs at its start (`checkPodman`) and stops, saying what to do, when
something is missing.

### What it needs

Each need, why, and what the store says without it:

- **Podman 4.0 or newer.** Every option that the store passes is in the
  manual of Podman 4.0 (checked). Tested with 6.2.1 on Fedora; the
  options were also run by hand with 5.7.0 on Ubuntu 26.04.1, as a
  service account ([On a real service account](#on-a-real-service-account)).
  Ubuntu 22.04 has 3.4, too old. `PodmanTooOld`.
- **A range of subordinate ids** for the user, in `/etc/subuid` and
  `/etc/subgid`. The images hold files of other ids than root, and the
  containers' root and Valkey's user are ids of the range.
  `NoSubordinateIds`.
- **`newuidmap` and `newgidmap`**, which Podman runs to map the range:
  package `uidmap` on Debian and Ubuntu, `shadow-utils` on Fedora.
  Without them Podman cannot make its user namespace, and the store
  reports what Podman said (`PodmanFailed`).
- **User namespaces.** Every rootless container is one.
  `NoUserNamespace`, with the kernel's settings that limit them.
- **`pasta`** (package `passt`), or `slirp4netns` for Podman 4: the
  network of a rootless container and its published ports.
  `NoNetworkProgram`.
- **A runtime directory.** Podman keeps the state of its containers in
  `XDG_RUNTIME_DIR` or, unset, in `/run/user/UID`, which systemd makes
  for a session or for a lingering user. A service account has no
  session (checked: without either, Podman cannot start a container).
  A lingering user needs no `XDG_RUNTIME_DIR` in its environment: Podman
  finds `/run/user/UID` by itself (checked on a service account with the
  variable unset). `NoRuntimeDir`, `RuntimeDirUnusable`.
- **A home that the user can write**, or `XDG_CONFIG_HOME` and
  `XDG_DATA_HOME` set to directories that it can. Podman reads its
  configuration from `XDG_CONFIG_HOME`, or `HOME/.config`, which must
  exist or be made; it keeps its images and containers in
  `containers/storage` of `XDG_DATA_HOME`, or of `HOME/.local/share`,
  which it writes. With no `HOME`, Podman takes the home of the user's
  entry in `/etc/passwd`, and so does the check. A home that belongs to
  root, as one made by hand for a system user, stops Podman at its first
  command. This happened on a real server
  ([On a real service account](#on-a-real-service-account)), and the
  tests repeat it with `/usr` as the home
  (`stat /usr/.config: no such file or directory`). The store refuses it
  before Podman: `PodmanDirUnusable`, or `HomeUnusable` for a home that
  does not exist.
- **An ordinary user.** Run as root of the machine, the containers would
  run as root of the machine. Root of a user namespace (a container,
  `unshare --user`) is an ordinary user, and is taken (tested).
  `PodmanAsRoot`.
- **The network**, for the first build of each image (see
  [The images](#the-images)). `ImageBuildFailed`.
- **Ports above 1023** for the peer-to-peer port: rootless Podman cannot
  publish lower ones without a change of
  `net.ipv4.ip_unprivileged_port_start`. The default ports of the nodes
  are all above.

An ordinary user made with `useradd` gets a range of 65536 subordinate
ids on these systems, but a system user (`useradd --system`) gets none:
the account of a server needs one before its first start.

### Commands

Debian 12 or newer, Ubuntu 24.04 or newer:

```
sudo apt-get install podman uidmap passt slirp4netns
```

Fedora:

```
sudo dnf install podman shadow-utils passt
```

Then, on all three, for a service account `haskoin` with its home in
`/srv/haskoin` (skip the first command for an existing user). Pick a range
that no line of `/etc/subuid` or `/etc/subgid` overlaps:

```
sudo useradd --system --create-home --home-dir /srv/haskoin --shell /usr/sbin/nologin haskoin
sudo chown haskoin: /srv/haskoin      # only for a home that exists and is not the user's
cat /etc/subuid /etc/subgid
sudo usermod --add-subuids 200000-265535 --add-subgids 200000-265535 haskoin
grep haskoin /etc/subuid /etc/subgid
sudo loginctl enable-linger haskoin
```

The `grep` must print one line from each file, as
`/etc/subuid:haskoin:200000:65536`. `loginctl enable-linger` has systemd
make `/run/user/UID` for the user at boot, with no session (an ordinary
user who logs in has it already). If that user ran Podman before its
range was added, its Podman needs `podman system migrate` once, as that
user.

`useradd --create-home` makes the home and gives it to the user. A home
that existed before belongs to whoever made it: `ls -ld /srv/haskoin`
must show the user as its owner, or the `chown` above gives it.

### AppArmor on Ubuntu

Ubuntu 24.04 and newer set `kernel.apparmor_restrict_unprivileged_userns`
to 1: a program may make a user namespace only if its AppArmor profile
allows it. What was checked in the packages of Ubuntu 26.04: the
`apparmor` package (5.0.2-0ubuntu1~26.04.1) ships the profiles `podman`
(for `/usr/bin/podman`), `crun`, `runc`, `buildah` and `slirp4netns`,
each unconfined and with the rule `userns`. The `podman` package ships no
profile of its own, and `passt` ships a confining one for `pasta`. So
Ubuntu's own Podman, at its own path, should make its user namespace; a
Podman installed elsewhere, as under `/usr/local/bin`, is not covered by
the profile. Ubuntu's own Podman was then seen to work under it: on
Ubuntu 26.04.1, with AppArmor enforcing and that setting at 1, a service
account ran containers with the store's options
([On a real service account](#on-a-real-service-account)). A Podman
installed at another path was not tested. Where it fails, the store
reports `NoUserNamespace` with the value of that setting. To confirm:

```
sysctl kernel.apparmor_restrict_unprivileged_userns
sudo aa-status | grep -E 'podman|crun|runc'
sudo -u haskoin sh -c 'cd && podman unshare cat /proc/self/uid_map'
```

The last must print two lines, the second the range of `/etc/subuid`.

### Checking the setup

As the store's user, with the account above:

```
sudo -u haskoin sh -c 'cd && podman info --format "{{.Host.Security.Rootless}} {{.Host.IDMappings.UIDMap}}"'
```

It must print `true` and two mappings, the second the range of
`/etc/subuid`, as `true [{0 1001 1} {1 200000 65536}]`. One mapping only
means no range: the store refuses it. Then:

```
sudo -u haskoin sh -c 'cd && podman run --rm docker.io/library/ubuntu:26.04 true'
```

starts a container, which proves the namespace, the storage and the
runtime directory. The store makes these checks itself at its start, and
names what is missing.

### On a real service account

What this section asks for was first met on a server, not designed: on
Ubuntu 26.04.1 with Podman 5.7.0 (conmon 2.1.13, crun 1.21, pasta
20260120, cgroups v2 with the systemd manager, AppArmor enforcing), for
a system user `haskoin` (uid 124, shell `/bin/false`) whose home
`/srv/haskoin` had been made by hand and belonged to root, mode 755.
The commands were Podman's own, run by hand with `sudo -u haskoin`; the
store's library has not run there yet.

- **The home.** With the home root's, the first command stopped:

  ```
  $ sudo -u haskoin env HOME=/srv/haskoin podman info
  stat /srv/haskoin/.config: no such file or directory
  ```

  Podman names no other path and does not say that the cause is a home
  it cannot write. After `sudo chown haskoin:haskoin /srv/haskoin` the
  same command worked, and Podman made by itself, each with mode 700 and
  the user as owner: `.config`, `.local/share/containers/storage` and
  `.local/share/containers/cache`. Its storage root is then
  `/srv/haskoin/.local/share/containers/storage`: the images of the node
  and of Valkey are kept there, so the home needs their room as well.
- **Subordinate ids and lingering.** The account had neither, as a
  system user has not. After `usermod --add-subuids 493216-558751
  --add-subgids 493216-558751 haskoin` and `loginctl enable-linger
  haskoin`, `podman info` showed the mappings `{0 124 1}` and
  `{1 493216 65536}` and the run root `/run/user/124/containers`. The
  services that already ran as that user were not disturbed by either
  command.
- **The environment.** With lingering on, neither `XDG_RUNTIME_DIR` nor
  `DBUS_SESSION_BUS_ADDRESS` had to be set: `podman info` and
  `podman run` gave the same results with them and without. `sudo -u`
  leaves `XDG_RUNTIME_DIR` empty and sets `HOME`. Without lingering: not
  tested there.
- **The store's options.** Each of these ended with status 0 and no
  warning: `--pids-limit 2048 --cap-drop all --security-opt
  no-new-privileges --read-only`; `--userns=keep-id`, inside which `id`
  showed the user's own uid and gid (its supplementary groups are not
  carried in); `--network none --cap-drop all --read-only`, with no
  effective capability. So a service account is given the limit of
  processes, which the test machine could not show.

Not tested anywhere yet: a store that a systemd unit starts and that
then starts its containers. What is known to matter for such a unit, from
how Podman works and not from a run: it must not hide the home or
`/run/user` from the program (`ProtectHome=`, or `ProtectSystem=strict`
without the paths made writable), and it must not set
`NoNewPrivileges=`, since `newuidmap` and `newgidmap` need the privilege
that their files carry. The unit of an older store on that server set
none of these: `User=`, `Group=`, an `EnvironmentFile=` and
`Restart=on-failure`.



## Disk layout

The store chooses the directories (`Haskoin.Store.Start`); the library
takes them as they are. For a data folder `DIR` (`--dir`) and a network
`NET`:

```
DIR/NET/store.lock               the lock of the store: one store a folder
DIR/NET/db/                      the store's database
DIR/NET/bootstrap/               the temporary files of a bootstrap, deleted at its end
DIR/NET/work/                    the folders of the image builds
DIR/NET/node/                    the node's data directory (mounted at /data)
DIR/NET/node/haskoin-store-node.version
DIR/NET/node/blocks/             or DIR/NET/node/regtest/blocks/, and so on:
                                 the block and undo files the store reads
DIR/NET/valkey/                  0700, the store's user only
DIR/NET/valkey/data/             0777, Valkey's snapshot dump.rdb (mounted at /data)
DIR/NET/run/                     0700, sockets and locks (mounted at /run/haskoin in the node)
DIR/NET/run/zmq.sock  rpc.sock
DIR/NET/run/valkey/              0777, Valkey's sockets (mounted at /run/haskoin in Valkey)
DIR/NET/run/valkey/valkey.sock
DIR/NET/run/node.lock  valkey.lock
```

On the main chain the node's files are at the top of its data directory;
on the others, in a folder of the chain (`testnet3`, `testnet4`,
`regtest`), as each node does.

The images and the layers of their builds are in the user's own Podman
storage, `~/.local/share/containers/storage`. The three images share
their base and take at most 700 MB, with the layers of the downloads of
the nodes on top. The state of running containers is in the
runtime directory, `/run/user/UID/containers` and `/run/user/UID/libpod`.

### Inspecting, as the store's user

```
podman ps --filter label=io.haskoin.store.directory        # the store's containers, by directory
podman logs haskoin-store-bitcoin-core-0123456789ab          # a name from podman ps
podman inspect --format '{{.State.Pid}}' NAME                # its first process
grep -E '^(Uid|Gid|CapEff|CapBnd|NoNewPrivs|Seccomp)' /proc/PID/status
podman images 'localhost/haskoin-store-*'                    # the images, by recipe
podman unshare ls -ln DIR/NET/valkey/data                     # Valkey's files, as ids inside
```

A recipe that changes, with a new release of the store, gives a new tag,
and the images of older tags stay. Once no store of the machine uses
them, remove them, and then the layers that no image uses:

```
podman rmi localhost/haskoin-store-bitcoin-core:OLDTAG
podman image prune
```

## What is not done here

- A node or a Valkey that exits while the store runs stops the store, with
  what the container said (`ContainerStopped`): the exit is the event. A
  supervisor such as systemd starts the store again, which starts its
  containers again, as after a store killed: the next start waits for a
  stale container of its folder to stop, then replaces it (tested in
  `Haskoin.Store.StartSpec`, "a store killed").
- A rootless container's inbound peer-to-peer connections on a server
  were not measured.
- The limit on the processes was seen in force on a machine whose user's
  cgroup is delegated (a desktop session). Where it is not, the store
  expects Podman to refuse it and says so (`PidsLimitRefused`); that path
  was not seen on a real account.
