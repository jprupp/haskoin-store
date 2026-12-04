# The store's own node and Valkey

How a store runs its own full node and its own Valkey, each in a
container that only lives while the store does. The code is
`Haskoin.Store.Container` and its three modules; the tests are
`Haskoin.Store.ContainerSpec`.

## In short

A store needs a full node to follow, and a Redis to keep its pool in.
Most users want neither to be their problem. So by default the store
starts both itself, with rootless Podman:

1. It builds the image of the node from a recipe that it carries. The
   node is the official release of Bitcoin Core or Bitcoin Cash Node, and
   the build refuses any archive whose SHA-256 is not the one that this
   release of the store pins.
2. It starts the node with its data directory on the host. The node's
   block files are the store's: there is no second copy.
3. It talks to the node through two Unix sockets: JSON-RPC and ZeroMQ.
4. The node is a normal node of the network: it takes peers on its
   peer-to-peer port, and connects to others.
5. It starts Valkey the same way, on a third Unix socket.
6. When the store stops, or dies, both containers stop cleanly by
   themselves.

## Words used here

| Word | What it means here |
| --- | --- |
| **container** | A program run by Podman in a filesystem of its own, from an image. |
| **image** | The filesystem that a container starts from, built from a **recipe** (a Containerfile). |
| **rootless** | Podman run by an ordinary user, not by root. Root inside the container is that user outside it. |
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
`ca-certificates` and `curl` for the download, `sha256sum` (in the base)
for the check, `socat` for the RPC socket, and `valkey-server` for Valkey.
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

All three start with the same steps: the base, then the packages. Podman
keeps every step it builds, and reuses it when the step and those before
it are the same. So the base and the packages are fetched once for all
three.

A node's image has three stages:

1. **Fetch.** Download the archive. This step does not name the hash.
2. **Check.** Compare the archive's SHA-256 with the pin. A mismatch stops
   the build with a line that names both hashes; the store reports it as
   `ReleaseHashMismatch`. Then unpack it.
3. **Final.** The base, with only what was unpacked copied in. The archive
   is in no layer of the image.

Because the fetch does not name the hash, a recipe that differs only in
its hash finds the download in Podman's cache. The test of a wrong hash
uses this: it downloads nothing.

Valkey's image is the base with the entry point. Ubuntu's `valkey-server`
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

## The node's container

### Files: the store reads the node's blocks directly

The node's data directory is a directory of the host, mounted in the
container at `/data`. In rootless Podman, root in the container is the
store's user on the host. So every file that the node writes belongs to
the store's user, and the store reads `blocks/` with no copy and no
change of owner (tested: the owner of `blk00000.dat` is the user who ran
the test).

The options that this takes:

- **No `--userns` option.** The default maps the container's root to the
  user. `--userns=keep-id` would run the node as the user's own id
  inside, which gains nothing here.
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

Everything meets in the run directory, mounted at `/run/haskoin`:

| Socket | Who makes it | What it is |
| --- | --- | --- |
| `zmq.sock` | the node | ZeroMQ, published by the node itself |
| `rpc.sock` | `socat` in the container | JSON-RPC, joined to the RPC port on the container's 127.0.0.1 |
| `node-owner.sock` | the store | the owner socket of the node |
| `valkey.sock` | Valkey | Valkey's only way in: it listens on no port |
| `valkey-owner.sock` | the store | the owner socket of Valkey |

The node is given the address of `zmq.sock` as each node reads it.
Bitcoin Core takes `unix:PATH`, and refuses to start on `ipc://PATH`,
which it reads as a host and a port (`init.cpp`, the check of ports).
Bitcoin Cash Node takes `ipc://PATH`, as libzmq names it. Neither node
serves JSON-RPC on a Unix socket, hence `socat`.

`socat` was chosen as the relay because it is the smallest thing that
does it: one Ubuntu package, one command line, a process per connection.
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
| `-rpcauth=haskoin-store:SALT$HMAC` | the store's credentials, made at each start |
| `-zmqpubhashblock`, `-zmqpubhashtx` | on `zmq.sock` |
| `-zmqpubsequence`, on Bitcoin Core | Bitcoin Cash Node has no `sequence` topic |
| the chain's flag, port and RPC port | `-regtest`, `-testnet`, `-testnet4` or none |

The caller's extra arguments come after these. Those that would break
what the store relies on are refused before anything starts
(`RefusedNodeArgument`): pruning, any wallet option, and what the store
sets itself (the chain, the directories, the configuration file, the RPC,
ZeroMQ, the ports, a reindex).

### Credentials

At each start, the store makes a password of 32 random bytes from the
kernel, and keeps it in memory. The node is given only its salted HMAC,
as Bitcoin Core's `share/rpcauth/rpcauth.py` makes it. What `podman
inspect` or the node's log shows is that HMAC, never the password. The
node still writes its own cookie file in its data directory, readable by
the store's user only.

### Ports of the host

- **Peer-to-peer:** published by default on the address and port that the
  caller gives (for the store, `0.0.0.0` and the network's port), so that
  the node takes peers as any node does. It can be left unpublished; the
  node still connects out (tested: `podman port` lists nothing).
- **JSON-RPC:** published on `127.0.0.1` only, and only when the caller
  gives credentials for it (the store reads `NODE_RPC_USER` and
  `NODE_RPC_PASSWORD`). The node is then given a second `-rpcauth` for
  them, and listens on all its addresses inside the container, since
  Podman's forwarder does not connect from the container's loopback. The
  user's tools reach it as they would a node run on the machine (tested,
  with a wrong password answered 401).

### Ready

The node is ready when it prints `init message: Done loading`. Both nodes
print it right after their RPC leaves its warm-up (`init.cpp`,
`SetRPCWarmupFinished`, then `InitMessage`). So it is an event, and the
store does not poll. One call of `getblockchaininfo` then checks it. An
answer -28 (the warm-up) there would contradict the order of the sources:
it is reported as `NodeNotAnswering`, and the start fails, rather than
being tried again on a timer.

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

## What a user needs

- **Podman 4.0 or newer**, rootless. The store checks the version
  (`PodmanTooOld`). It was tested with Podman 6.2.1, with the `pasta`
  network.
- **Subordinate ids** for the user that runs the store: a range of 65536
  in `/etc/subuid` and in `/etc/subgid`. The images have files that
  belong to ids other than root, and rootless Podman cannot unpack them
  without such a range. The store checks it with `podman info`, and
  without it stops with `NoSubordinateIds`, which says what to run:

  ```
  usermod --add-subuids 100000-165535 --add-subgids 100000-165535 haskoin
  podman system migrate
  ```

  Pick a range that no other user of the machine has. A system user made
  with `useradd --system` gets no range by default: the `haskoin` user of
  a server needs this before its first start.
- **The network**, for the first build of each image (above).
- **Ports above 1023** for the peer-to-peer port, as rootless Podman
  cannot publish lower ones without a change of
  `net.ipv4.ip_unprivileged_port_start`. The default ports of the nodes
  are all above.

## Disk layout

The store chooses the directories; the library takes them as they are.
The layout the plan gives the store, for a data folder `DIR` and a
network `NET`:

```
DIR/NET/node/                    the node's data directory (mounted at /data)
DIR/NET/node/haskoin-store-node.version
DIR/NET/node/blocks/             or DIR/NET/node/regtest/blocks/, and so on:
                                 the block and undo files the store reads
DIR/NET/valkey/                  Valkey's snapshot, dump.rdb
DIR/NET/run/                     sockets and locks (mounted at /run/haskoin)
DIR/NET/run/zmq.sock  rpc.sock  valkey.sock
DIR/NET/run/node.lock  valkey.lock
```

On the main chain the node's files are at the top of its data directory;
on the others, in a folder of the chain (`testnet3`, `testnet4`,
`regtest`), as each node does.

## What is not done here

- The store does not use this library yet: the command line, the
  defaults and the wait for the node's own initial download come with the
  stage that wires it in.
- A node that crashes is reported as the exit of its container. Restarting
  it is the caller's choice.
- A rootless container's inbound peer-to-peer connections on a server
  were not measured.
