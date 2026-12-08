# Beside the store: the images of the node and of Valkey, and which Redis

A store needs two programs beside it: a full node, which it follows, and
a Redis, where it keeps the data of its fleet. It starts neither. This
page says what the repository gives to run them, the images in
`containers/`, how those images are pinned and built, and which Redis a
store uses when it is told of none. The images are tested by every test
of a node or of Valkey, which runs them (`Haskoin.Store.Integration.Image`),
and their files by `Haskoin.Store.ContainersSpec`; the choice of a Redis
by `Haskoin.Store.RedisChoiceSpec` and `Haskoin.Store.StartSpec`.

## In short

1. The store follows the node and the Redis of its settings, or finds
   them where they run by default on its machine. With none, it stops,
   and its error says what is missing and what to set
   ([node.md](node.md), the README, "Running").
2. `containers/` has a Containerfile for each: Bitcoin Core, Bitcoin Cash
   Node and Valkey. Each folder is the whole context of its build.
3. A node's image is the official release of the node. The build refuses
   an archive whose SHA-256 is not the one pinned at the top of its
   Containerfile, so no image exists with other bytes.
4. Every image starts from Ubuntu 26.04, named by its digest, with
   packages from a dated snapshot of the Ubuntu archive.
5. No program runs as root of its container.
6. The test suite builds the images from these same files, and runs its
   nodes and its Valkeys from them: the files that a user builds are the
   files that every run of the suite runs.

## Words used here

| Word | What it means here |
| --- | --- |
| **container** | A program run by Podman in a filesystem of its own, from an image. |
| **image** | The filesystem that a container starts from, built from a **Containerfile**, its recipe. |
| **stage** | A part of a Containerfile that starts with `FROM`. Only the last one is the image; the others make files that it copies. |
| **layer** | What one step of a Containerfile adds. Podman keeps each layer, and reuses it while the step and those before it stay the same. |
| **pin** | A value that the repository fixes for good: the node's version and the SHA-256 of its archive, the digest of the base, the date of the snapshot. |
| **pod** | A group of containers that share one network, so that each reaches the others on `127.0.0.1`. |

## The files

```
containers/
  README.md                       what each folder is, and how to build it
  bitcoin-core/Containerfile      Bitcoin Core, for Bitcoin
  bitcoin-cash-node/Containerfile Bitcoin Cash Node, for Bitcoin Cash
  valkey/Containerfile            Valkey, the Redis
```

Build an image from its folder:

```sh
podman build --tag haskoin-store-bitcoin-core containers/bitcoin-core
```

A node's image runs `bitcoind` with its data directory at `/data`:

```sh
podman run --volume bitcoin-data:/data localhost/haskoin-store-bitcoin-core
```

Arguments after the image replace the default ones (`-datadir=/data
-printtoconsole=1`). The store needs more of the node than its defaults:
its ZeroMQ topics, and `-coinstatsindex=1` for a bootstrap (the README,
"The node"). Valkey's image runs `valkey-server`, which keeps its
snapshot in `/var/lib/valkey`.

The folder leaves room for what comes next: the image of the store
itself, and the description of a pod of the node, Valkey and the store.

## What is pinned, and what is trusted

| What | How it is fixed | Who vouches for it |
| --- | --- | --- |
| The node's binary | SHA-256 of the release archive, for each node and architecture | Us (below) |
| The base image | Ubuntu 26.04, by the digest of its multi-architecture index | The digest itself |
| Ubuntu's packages | The Ubuntu archive at a fixed snapshot date | Ubuntu's signatures, checked by apt |

The pins of a node are the first lines of its Containerfile, as build
arguments (`ARG VERSION`, `ARG SHA256_AMD64`, `ARG SHA256_ARM64`): one
place for each node. The base and the snapshot (`ARG BASE`, `ARG
SNAPSHOT`) are the same in every file, which
`Haskoin.Store.ContainersSpec` checks.

The node's binary is the only thing pinned by its own hash: the hash was
checked against the signed checksums of the release when it was pinned.
No signature is checked at the build, and nothing is built from source:
the owner chose a hash checked once, by hand, against the signatures of
the release's builders, over a check of signatures at every build. A
build argument can be changed on the command line of `podman build`; the
images of the repository are those of the values in the files.

The base is named by its digest, not by the tag `26.04`. A build months
later gives the same base, even after Ubuntu has published newer images
under that tag. The price: security fixes of the base come only with a
change of the pin.

Where the archives come from:

- **Bitcoin Core**: `https://bitcoincore.org/bin/bitcoin-core-32.1/`, the
  project's own site, by a versioned URL.
- **Bitcoin Cash Node**: the project's own site has no versioned folder
  for 29.2.0 (`download.bitcoincashnode.org/releases/` stops at 29.1.0;
  29.2.0 is only under `latest/`, which moves with the next release). So
  the recipe uses the versioned URL that the project's download page links
  to, on its GitHub releases. The pinned hash guards either.

What the images need beside the node comes from Ubuntu's own packages:
`ca-certificates` for the HTTPS of the snapshot and of the download,
`curl` for the download (in a stage that is not the image), `sha256sum`
(in the base) for the check, `libatomic1` for Bitcoin Cash Node's daemon,
and `valkey-server` for Valkey. Nothing comes from a third-party
repository.

## Stages and layers: a download happens once

Every image starts with the same two steps: the base, then its
certificates. Podman reuses a layer when the step and those before it are
the same, so these are fetched once for all three images (checked: the
second and third builds take both from the cache).

A node's image has four stages:

1. **Base.** Ubuntu and its certificates.
2. **Fetch.** Install `curl`, and download the archive. This stage names
   no hash.
3. **Check.** Compare the archive's SHA-256 with the pin. A mismatch stops
   the build with a line that names both hashes. Then unpack it.
4. **The image.** The base, the library that the daemon loads and the
   base lacks (`libatomic1` for Bitcoin Cash Node, none for Bitcoin Core,
   checked with `ldd`), and what was unpacked, copied in. The archive and
   `curl` are in no layer of the image.

Because the fetch names no hash, a build that differs only in its hash
finds the download in Podman's cache, and runs the check alone (checked:
a build with a wrong `SHA256_AMD64` took the download from the cache and
stopped at the check, naming both hashes).

Valkey's image is the base and Ubuntu's `valkey-server`. It is used
rather than the Valkey project's image so that one base is pinned and
trusted for all.

## Users

- **The node** runs as the user `bitcoin`, with the fixed ids 1001 and
  1001, which owns `/data`. Both nodes write their block files readable
  by their owner alone. A program in another container that reads them,
  as the store does, runs as the same ids.
- **Valkey** runs as the user `valkey` of its package.

Neither runs as root of its container (checked by
`Haskoin.Store.ContainersSpec` on the files). The tests run their nodes
as root of their containers instead: rootless, that root is the user of
the tests on the machine, who reads the node's block files from the
folder of the pod, and a container of a pod cannot be given
`--userns=keep-id`, which would map `bitcoin` to that user.

## What a build needs

The network: `docker.io` for the base, `archive.ubuntu.com` and
`snapshot.ubuntu.com` for the packages, and `bitcoincore.org` or
`github.com` for the node. The snapshot service sometimes answers 503:
apt tries each file again eight times, and a build that still fails can
be run again, from the step that failed.

## The tests

`Haskoin.Store.Integration.Image` reads each Containerfile into the test
program when it is compiled, and podman-test builds the image the first
time a test needs it, tagged by a hash of the file: an image is built
again only when its file changes, and the images of older files stay for
older branches. The nodes of the tests run the image's `bitcoind` with
their own arguments, and their Valkeys the image's `valkey-server`. The
test of HTTPS runs `openssl` and `curl` in the image of Valkey with
`curl` added, which no user builds.

## Upgrading the pinned node

1. Take the new release's checksums file, and check its signatures: for
   Bitcoin Core, `SHA256SUMS` and `SHA256SUMS.asc` against the keys of
   `bitcoin-core/guix.sigs`; for Bitcoin Cash Node, the signed
   `SHA256SUMS` of its announcements against
   `contrib/gitian-signing/pubkeys.txt`.
2. Change `VERSION`, `SHA256_AMD64` and `SHA256_ARM64` at the top of
   `containers/bitcoin-core/Containerfile` or
   `containers/bitcoin-cash-node/Containerfile`, and the URL if the
   project moved it.
3. Run `haskell-dev test Containers`, then the whole suite: the new file
   is a new tag, so the tests build the new image and run every node test
   on it.

## Which Redis: the user's or the machine's

`chooseRedis` (`Haskoin.Store.RedisChoice`) decides, and does nothing
else: no write, only a probe of the default port. In order:

1. **A Redis that the user set** (`--redis-url`) is used as set, and not
   probed.
2. **A Redis on the default port**: something accepts a connection on
   `127.0.0.1:6379`, or, when that is refused, on `[::1]:6379`. It is
   asked `PING`, and used if it answers `+PONG` (tested on both
   addresses, with Valkey).
3. **Nothing there**: both connections refused (or the machine has no
   `::1`). The store does not start (`RedisMissing` of
   `Haskoin.Store.Resolve`), and its error names `--redis-url` and the
   README's section "Running in a Podman pod" (tested).

Anything else on the default port is an error that says what to do,
never a guess:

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
