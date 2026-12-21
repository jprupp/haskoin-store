# Configuration

## In short

Every option of the store has a command-line flag and an environment
variable, with a default that suits most machines. This page lists them by
purpose (the node, the web server, Redis, health, metrics, RocksDB), says what
Redis needs, and lists what is fixed in the code. `haskoin-store --help` shows
the current values.

## Words used here

The shared words, such as store, fleet and keeper, are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **the node** | The Bitcoin Core or Bitcoin Cash Node that the store follows. |
| **the pool** | The mempool that the stores of a fleet share, kept in Redis. |
| **xpub** | An extended public key: a wallet's key, from which a store derives its addresses. |
| **long request** | A request that answers a list, a whole block or an xpub. |

Every option has an environment variable that sets its default, which is handy
in containers. Booleans in variables accept `true`/`false`, `yes`/`no`,
`on`/`off` and `1`/`0`. An empty variable counts as unset; one that does
not parse stops the store at its start, with its name and its value (the
value is left out for `NODE_RPC` and `REDIS_URL`, which can hold a
password). `haskoin-store --help` shows the current values.

## Fixed values

What has no option here is fixed, by a constant of the module that uses
it. A builder who wants another value changes the constant and builds the
store again. Where they are:

- **RocksDB:** `Haskoin.Store.Database.Reader`: 256 MiB of memtables
  (`writeBufferBytes`), 1 GiB of write-ahead log (`maxWalBytes`), every
  table file open (`maxFiles = Nothing`), Bloom filters on what is read by key;
  and `defaultBackgroundJobs` of `Haskoin.Store.Database.Stalls`, one
  background job a core, 2 to 16 ([RocksDB](#rocksdb)).
- **The cache of xpubs:** `xpubGapInit` of
  `Haskoin.Store.Database.Reader`, 20 addresses looked at for an xpub with
  no transactions.
- **The web server:** `Haskoin.Store.Web.State`: 200,000 items in a list
  (`maxListItems`), 5,000 full transactions or items named in a list
  (`maxFullListItems`), an `offset` of 50,000 at most (`maxListOffset`),
  100 items when no `limit` is given (`defaultListItems`).
  `Haskoin.Store.Web`: the admission control's minimum of two long requests
  a core (`minRequestsPerCore`), target of 25 ms (`targetDelay`), line of
  64 (`requestQueue`) and wait of a second (`requestWait`)
  ([Overload](monitoring.md#overload)), and a warning in the log for a request of 5
  seconds (`slowRequest`). `tickerRefresh` of `Haskoin.Store.Web.Binfo`,
  prices every 90 seconds. `socketMode` of `Haskoin.Store.Web.Listen`,
  `0660`.
- **Health:** `laggingBlocks` of `Haskoin.Store.Web.Config`, 3 blocks;
  `maxPendingTxs` of `Haskoin.Store.Web.Health`, 10,000 transactions.
- **StatsD:** `app/Main.hs`: the prefix `haskoin_store`, single samples
  sent, no aggregates ([StatsD](monitoring.md#statsd)).

## Network and node

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `-n`, `--net` | `NET` | the node's | Network: `btc`, `bch`, the testnets `btctest4`, `bchtest4`, `bchtest3` and `btctest` (Bitcoin testnet3, deprecated), Bitcoin Cash's chipnet `bchchip` (the test network of the upgrades to come, not in the pods), or regtest `btcreg`, `bchreg`. Without it, the network of the node that the store follows, as the node says ([Running](../README.md#running)). |
| `-d`, `--dir` | `DIR` | `~/.haskoin-store` | Data directory: a folder of each network in it |
| `--replace-old-database` | `REPLACE_OLD_DATABASE` | off | Delete a database of an older version, which no migration converts, and build it again from the node's files, which takes as long as a first start. Without it, the store refuses such a database and stops. A database of a newer version is refused either way ([A database of another version](block-files.md#a-database-of-another-version)) |
| `--node-rpc` | `NODE_RPC` | the user's node | JSON-RPC URL of the node to follow, such as `http://user:password@127.0.0.1:8332/`. The store takes the node's best chain and its mempool over it, unchecked, publishes transactions through it, and asks it where it publishes over ZeroMQ ([node.md](node.md)). Without it, the node that `bitcoin-cli` would reach; when nothing runs there, the store does not start |
| `--node-blocks` | `NODE_BLOCKS` | the node's own | The `blocks` folder of the node, which the store reads in place, keeping no block files of its own ([shared-files.md](shared-files.md)). Without it, the folder of the configuration of the node found, or, for `--node-rpc`, the folder beside the log that the node's `getrpcinfo` names. The store refuses to start if it cannot find or read the node's files, naming the folder that it tried |
| `--upgrade2027-activation-time` | `UPGRADE2027_ACTIVATION_TIME` | the network's | Bitcoin Cash regtest only: the time, in seconds since the epoch, from which blocks come every minute (the May 2027 upgrade), for a test that must reach it. Give the node the same, as `-upgrade2027activationtime=SECONDS`: the store does not read it from the node, and a store and a node with two times disagree on the subsidy of the blocks. Every other network refuses it, and so does a number that is not a time. Without it, the time of the network, which is the node's own |

## Web server and limits

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--host` / `--port` | `HOST` / `PORT` | `*` / `3000` | Address the API listens on |
| `--socket` | `SOCKET` | none | Listen on a Unix socket at this path instead of `--host` and `--port`, with the permissions `0660` ([Unix sockets](api.md#unix-sockets)) |
| `--noweb` | `NO_WEB` | off | Index only, no API |
| `--tls-cert` / `--tls-key` | `TLS_CERT` / `TLS_KEY` | none | Serve HTTPS with this certificate chain and private key, both files in PEM |
| `--no-blockchain-info` | `NO_BLOCKCHAIN_INFO` | off | Disable the `/blockchain/` endpoints and price lookups |
| `--max-requests` | `MAX_REQUESTS` | 16 a core | Most long requests (lists, whole blocks, xpubs) answered at once, the ceiling of a limit that adapts; see [Overload](monitoring.md#overload) (0 = no limit) |
| `--xpub-gap` | `XPUB_GAP` | `32` | Unused addresses kept after the last used one of each chain of an xpub; payments further away are not seen |
| `--xpub-max-addresses` | `XPUB_MAX_ADDRESSES` | `65535` | Most addresses of an xpub that a request reads, both chains together, used and unused (the gaps count); an xpub with more is refused with 400. `0` is no limit |
| `--ticker-url` | `TICKER_URL` | Blockchain.info ticker | Source of current prices |
| `--price-history-url` | `PRICE_HISTORY_URL` | Blockchain.info price index | Source of historical prices |

## Redis: the fleet

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--redis-url` | `REDIS_URL` | the Redis on port 6379 | Redis of the fleet, which every store needs: its tip, mempool and xpub cache; `redis://:PASSWORD@HOST:6379` for one with a password (its characters other than letters, digits and `-._~` percent-escaped, `@` as `%40`), `unix:PATH` for a Redis on a Unix socket, `unix://:PASSWORD@/PATH` (or `unix://USER:PASSWORD@/PATH`) for one that wants a password. Without it, the Redis that answers on port 6379 of this machine; anything else there is an error; and when nothing listens there, the store does not start |
| `--no-xpub-cache` | `NO_XPUB_CACHE` | off | Build the tree of each xpub in memory, from the database ([xpub-indexing.md](xpub-indexing.md)) |

Redis is how stores agree, and every store is a member of a fleet, even a
fleet of one. Every key starts with `hs3:<network>:`. The store sets an
expiry on every tree of the xpub cache and on no other key, and leaves
the memory to Redis: when Redis needs room, it evicts trees of the
cache, and never the pool or the fleet's other keys. That works only with
a `volatile-` policy, which evicts keys that have an expiry, and a
`maxmemory` above 0, the bound at which it starts. So the store reads
`INFO memory` at its start, which an ACL user needs (`+info`, or the
category `@dangerous` that holds it), and refuses a Redis that has:

- an `allkeys-` policy (`allkeys-lru`, `allkeys-lfu`, `allkeys-random`):
  it may evict the pool;
- `noeviction`, or `maxmemory` 0: it would never evict an entry, and the
  cache would grow until the pool's writes fail;
- no policy that the store knows.

The refusal says what it found and gives the two lines to set, in
`valkey.conf`:

```
maxmemory 2gb
maxmemory-policy volatile-lru
```

or as `CONFIG SET maxmemory 2gb` and `CONFIG SET maxmemory-policy
volatile-lru`, or the matching parameters of a managed service. The check
is of the Redis, so it is the same with `--no-xpub-cache`: another store of
the fleet may use the cache. A change made while the store runs is not
seen. The pod and the NixOS module run Valkey with both lines
([pod.md](pod.md), [nixos.md](nixos.md)); a Redis that you run is yours to
set. The Valkey of the installer and of the NixOS module has its own
files: `/etc/haskoin-store/NET-valkey.conf`, `/var/lib/haskoin-store/NET-valkey`
and `/var/log/haskoin-store/NET-valkey.log`, never the system's Valkey's.

**Give Redis room.** Set `maxmemory` to hold the pool at its largest, plus
a tenth for the rest of the fleet (the tip, the leases, the stream of
events, the double-spend proofs) and for what Redis needs to work. The pool
follows the node's mempool, and so is bounded by the node's own limit
(`maxmempool`, 300 MB by default): about 300 MB of Redis for each 100,000
transactions. All the rest goes to the xpub cache by itself: the tree of a
key takes about 31 bytes for an address never used and up to 119 for a used
one, some 14 KB for a wallet of 100 used addresses ([xpub-indexing.md](xpub-indexing.md),
"What it costs Redis"). Leave room on the machine above `maxmemory`: it
bounds the data, and the process takes somewhat more. Give the stores a
Redis of their own: the keys of another application that have an expiry
compete with the trees, and its other keys take room from them. Several
networks on one Redis share its `maxmemory`; their pools must fit together.

A Redis that reaches its `maxmemory` with no entry left to evict refuses
the store's writes, and every store stops, saying so, until someone raises
`maxmemory`; nothing is left half written ([fleet-mempool.md](fleet-mempool.md),
"Weak points").

What the stores of a fleet share, and how one of them, the keeper, keeps
the pool, is in [one-fleet.md](one-fleet.md) and
[fleet-mempool.md](fleet-mempool.md). What an operator needs of it:

- **Redis is a hard dependency.** A store that loses its connection to
  Redis stops, with a message that names Redis, and whatever runs it
  (systemd, Kubernetes) starts it again. Nothing keeps a store running
  without Redis. A store that starts with an empty Redis works: the first
  store of a fleet sets the tip, the keeper fills the pool from its node,
  and the trees of the xpub cache are made as requests ask for them.
- **A Redis that lost its data, or was restored from an older copy,** can
  make the stores answer from an older state than they already showed,
  and they cannot tell
  ([one-fleet.md](one-fleet.md#the-fleet-only-moves-forward)).
- **The node is the only memory of the mempool.** A node that crashed
  loses its mempool (both nodes write `mempool.dat` only when they stop
  cleanly), and the pool loses it too.
- **`/events` is the same stream on every store**, written to Redis with
  each change of the pool and each move of the tip.

## Health

`/health` and its checks are explained in [monitoring.md](monitoring.md#health).
These two options set the limits of its checks:

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--block-timeout` | `BLOCK_TIMEOUT` | none: the limit of the chain, 14400 (4 hours) on Bitcoin, 28800 (8 hours) on Bitcoin Cash, 5400 (90 minutes) on Bitcoin Cash after its switch to one-minute blocks; no limit on regtest | Most seconds since the node's best block was made, or since the store heard of it if that is earlier, whatever the chain; given, it replaces the limit of the chain, and `-1` means no limit on any network (any other negative number is refused) ([The age of the best block](monitoring.md#the-age-of-the-best-block)) |
| `--tx-timeout` | `TX_TIMEOUT` | `1800` | Most seconds since the newest transaction or the best block, past which the check `mempool` is degraded |

## Metrics and logging

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--statsd-host` / `--statsd-port` | `STATSD_HOST` / `STATSD_PORT` | none / `8125` | StatsD server; metrics are sent exactly when a host is given |
| `--access-log` | `ACCESS_LOG` | off | Log every request, with the address of the client and the time it took |
| `--debug` | `DEBUG` | off | Verbose logging |

## RocksDB

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--block-cache-mb` | `BLOCK_CACHE_MB` | `1024` | Shared block cache for data blocks; indexes and filters stay in memory outside it (0 = RocksDB default) |

Memory used by RocksDB is roughly the block cache plus the memtables, on top of
the Haskell heap. `/dbstats` shows where it goes (`total.memory-bytes`).

Every table file stays open by default, and keeps its index and its
filter in memory while it is open.

- **Why all files open:** a lookup in a file that is not open opens it
  first, which reads its footer and properties again. An open file costs a file
  descriptor and a few kilobytes. The store raises its limit of open
  files to the most that the system allows at its start, and the reader
  of the node's files keeps each block and undo file of the node open too
  once it has read a record there. So the hard limit of the process
  (`LimitNOFILE` in systemd, `ulimit -Hn`) must be above the number of
  table files (about one for each 64 MiB of database, and
  `total.table-files` of `/dbstats`) plus the node's block and undo files
  (about 11,000 on mainnet). A store whose limit cannot hold its open
  files, the node's, and 4 for each processor and 64 more for its other work refuses to
  start, and says the limit and what it needs.
- **Indexes and filters stay in memory**, with their open files and
  outside the block cache, so that data blocks cannot push them out and
  every lookup reads them back. They come to about 0.9% of the database
  (`/dbstats`, `total.table-reader-bytes`). Keep all files open
  (above) so that they are read once, when the store starts, which takes
  longer on a large database. The block cache (`--block-cache-mb`) holds
  data blocks only.

RocksDB flushes and compacts in the background. The store gives it one
thread a core, at least 2 and at most 16, a quarter of them for flushes
and the rest for compactions (`defaultBackgroundJobs`, a constant: no
option sets another number).

- **Why not RocksDB's two:** a fresh sync writes faster than one
  compaction thread keeps up with, and RocksDB then delays writes and, past a
  larger backlog, stops them. The store logs when RocksDB delays or stops
  writes, and `/health` reports it
  ([monitoring.md](monitoring.md#the-database)).
- **Why not more than 16:** past that the disk is the limit, and more
  threads only make reads wait longer for it.
- Each compaction has one thread: `rocksdb-haskell-jprupp` cannot set
  `max_subcompactions`.

Bloom filters are on by default. They let RocksDB skip the table files that
cannot have a key, which is most of what a lookup of a transaction, an
output or a balance would otherwise read.

- **What has them:** the data that is read by key: transactions, spenders,
  unspent outputs, blocks and balances. The two indices by
  address, which are scanned, do not.
- **What they cost:** about 1.25 bytes for each key, held in memory with
  the indexes, outside the block cache (above). On a chain with billions
  of keys that is gigabytes: plan memory for it. They cannot be turned
  off.

