# Monitoring

## In short

A store tells an operator how it is in four ways: `/health` (can it serve, and
if not, why), `/dbstats` (where RocksDB's memory and disk go), its metrics
over StatsD, and its log. It also limits long requests so that a busy store
stays up. This page says what each shows and what to do about it.

For a quick look from a terminal, `hsq` prints a summary of `/health`, and
`hsq /block/best` any answer of the API ([hsq.md](hsq.md)).

## Words used here

The shared words, such as store, fleet and keeper, are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **check** | One part of the answer of `/health`: what it looks at, and whether it passes, is degraded or fails. |
| **degraded** | Working, but someone should look. It never fails the health. |
| **long request** | A request that answers a list, a whole block or an xpub. Only so many run at once. |
| **slot** | The right to run one long request. |
| **the pool** | The mempool that the stores of a fleet share. |

## Health

`/health` says whether the store can serve, and why not. Point your load
balancer at it: a store that answers 503 should get no requests until it
answers 200 again. A store that syncs from scratch answers 503 until it
has its node's blocks.

| Status | Meaning |
| --- | --- |
| 200 | No check fails; some may be degraded |
| 503 | A check fails; the body says which, and the header `Retry-After` says to ask again in 5 seconds |

Every answer has `Cache-Control: no-store`: a proxy keeps no copy, and a
monitor sees the store as it is. `/health` is never held in the line of
the admission controller ([Overload](#overload)).

**The format** is made to outlive the checks that it carries: a client
written today reads the answer of a store of a later version, whatever
checks it adds or drops. At the root, `ok`, `degraded` and a `text` for
people; then `checks`, a list of objects, each with:

| Field | What it says |
| --- | --- |
| `type` | What the check looks at: a stable name in lower case, with hyphens ([The checks](#the-checks) lists them) |
| `ok` | The check passes or is degraded: `false` only when it fails |
| `degraded` | The check works, and someone should look: a price service that fails, writes that RocksDB delays. It does not fail the health |
| `text` | What the check found, in words for people |
| `data` | What the check found, for programs: an object whose fields depend on the type, `{}` when there is none |

A check is in one of three states: passing (`ok` true, `degraded` false),
degraded (`ok` true, `degraded` true) or failing (`ok` false, `degraded`
false). `ok` false with `degraded` true is not a state, and a client reads
it as failing. The root is in one of the same three states: its `ok` is
true exactly when no check fails, and its `degraded` is true exactly when
no check fails and at least one is degraded; a store with a check that
fails is failing, with `degraded` false, whatever else is degraded. The
root's `text` says the state, then what fails, then what is degraded.

The rules that a client can rely on, for any later version of the store:

- **Ignore what you do not know.** A check of a type that a client does not
  know, and a field of `data` that it does not know, are skipped, never an
  error: a later version may add checks and fields, and may drop checks.
- **`ok`, `degraded` and `text` are enough** for any monitor, at the root
  or in each check. A program that wants more reads `data` of the types
  that it knows.
- **Every fact of a `text` is also a field of `data`.** The words may change
  between versions; the fields keep their names and meanings.
- **The list may hold two checks of one type** in a later version; today
  each type is there at most once.

The Haskell client of haskoin-core reads the format so
(`Health` of `Haskoin.Store.Data`): a check of a type that it does not
know, or whose `data` it cannot read, is kept as it came.


### The checks

A store is healthy, and answers 200, when no check fails; a degraded check
leaves it healthy, and says that someone should look, as does `degraded` at
the root of the answer. Redis is not checked: a store that loses Redis stops.

| Type | What it looks at | Fails | Degraded |
| --- | --- | --- | --- |
| `service` | What the store is: its version, its network, the time of the answer | never | never |
| `node` | How the store stands with its node | its RPC does not answer, its ZeroMQ messages do not arrive, it is in its initial block download, or the store stopped following it | never |
| `blocks` | Whether the database has the node's blocks, and whether the node's best block is recent | more than 3 blocks behind, the node's best block not known yet, or older than the limit of the chain (4 hours on Bitcoin, 8 on Bitcoin Cash, 90 minutes on Bitcoin Cash after its switch to one-minute blocks) or than `--block-timeout` | never |
| `database` | Whether RocksDB takes writes | writes stopped, or not known | writes delayed, or background errors |
| `mempool` | How the shared mempool stands with the node's | never | no transaction and no block for `--tx-timeout`, or more than 10,000 asked of the node and not taken in |
| `fleet` | How the store stands with its fleet | its node is on another chain than the block that the keeper holds next, or two blocks or more behind it | never |
| `prices` | The price service of the Blockchain.info endpoints | never | its last request to the ticker or the history failed |
| `preparation` | What a store that is not ready yet is doing | always | never |

The checks of the mempool and the prices never fail: a store at the head
of the chain answers every request rightly from what it has, and a price
service that does not answer leaves the prices of its answers stale or
missing, nothing more. A store run with `--no-blockchain-info` asks for no
price, and has no check `prices`. The check `preparation` is the only
check but `service` of a store that is not ready yet
([Running](../README.md#running), the empty database); a store that is ready
has none.

### What each check holds in `data`

**`node`** (`NodeHealth` of `Haskoin.Store.Data`, in haskoin-core):

| Field | What it says |
| --- | --- |
| `rpc` | The node answers its JSON-RPC: its last call answered. Fails the check when false |
| `zmq` | The store's subscription to the node's ZeroMQ messages is connected, and nothing else. Fails the check when false. A gap in the messages leaves it `true`: the store then reads the node's mempool again, which `dirty` of `mempool` shows while it lasts, and asks the node for its best block again, which `blocks` shows until the blocks are in |
| `synced` | The node is out of its initial block download, as it last said. Fails the check when false |
| `following` | The store follows the node's chain: its follower has not stopped, and it owes no check of the store's chain (at the start, or after the link lost its node). Fails the check when false |
| `stop` | Why the follower stopped, in its own words, one sentence; `null` otherwise. The `text` and the log say it too |
| `checking` | While the store checks its chain with the node's files, a step of every start and of every return of its node, how far it has gone: `{"done": 500, "total": 2100}`, the blocks looked at, of how many (`done` is 0 while the check is due and has not begun); `null` otherwise. `following` is `true` exactly when `stop` and `checking` are both `null` |
| `reorganising` | The store is taking a reorganisation of the node's chain in: requests go on meanwhile, from the fleet tip ([architecture.md](architecture.md)). Decides nothing |

Each request of `/health` makes the store ask the node how it stands
(`getblockchaininfo`), and is answered at once from what the store knew
before: the answer of a request shows in the next one.

**`blocks`:** `headers`, the height of the node's best header (`null`
until the store has heard it since it started); `blocks`, the height of
the best block of the database, or, while the store walks over a
reorganisation, that of the block it walked from until its database is
higher again; `lag`, how many blocks the store is behind (`null` with
`headers`); `max-lag`, the most allowed (3); `age`, the seconds since the
best header came; and `max-age`, the most allowed
([The age of the best block](#the-age-of-the-best-block) says what it is).

**`database`:** what RocksDB said at its last reading
([The database](#the-database)).

**`mempool`** says how the pool stands with the mempool of the keeper's
node, as the keeper reports it to the whole fleet
([mempool-mirror.md](mempool-mirror.md)):

| Field | What it says |
| --- | --- |
| `synced` | Whether the pool holds the node's mempool as the keeper last read it: everything that the reading named is taken in, and the keeper has missed nothing since. What the node takes after the reading is on its way, and does not make it `false`. Never unknown |
| `primed` | Whether the pool has been synced at least once since the store started, as a pump is primed once it was first filled. A store whose pool started again is primed and not synced |
| `restoring` | Whether a reorganisation took transactions out of the pool that it has not had back yet: `true` from the move of the fleet tip that abandoned blocks until the pool holds everything that the first whole reading of the node's mempool after it named. Read from Redis, so every store says it from the moment of the move. A client that must not miss a transaction should wait while it is `true`. A pool emptied and filled again says `rebuilding` of the check `fleet` instead |
| `dirty` | Whether the keeper may have missed some, and is about to read the node's mempool again |
| `known`, `held` | How many transactions are on their way to the pool, and how many of them the keeper holds |
| `pending`, `max-pending` | How many of the node's transactions this store asked for and has not taken in yet, and the most before the check is degraded (10,000) |
| `age`, `max-age` | Seconds since the newest transaction of the pool or the best header came, whichever is newer, and the most before the check is degraded (`--tx-timeout`) |

To give a new store traffic only once its mempool is as full as it can
be, wait for `synced` to be `true`: a store whose pool is not synced is
healthy, and its check `mempool` passes.

**`fleet`:** `rebuilding`, whether the shared mempool fills again from the
keeper's node, after it was emptied or another store took the keeping,
until the keeper's mirror is in sync (read from Redis, so every store says
it from the moment the pool was emptied): answers show part of the mempool
meanwhile, and the check is degraded and passes; `keeper`, whether this store
keeps the pool of the fleet: it writes the shared mempool and moves the
fleet tip ([fleet-mempool.md](fleet-mempool.md)); and two that
fail the check, each true when it is wrong. `conflict`: the store's node
follows another chain than the block that the keeper holds next, with at
least as much work. `behind`: the store's newest block is two blocks or
more below that block, a catch-up rather than one import. A store that fails either does not answer for its fleet, so
that a balancer sends its requests elsewhere; it goes on following its
node and voting ([one-fleet.md](one-fleet.md), "Health").

**`prices`:** `ticker`, the latest prices asked on a period, and
`history`, the past prices asked when a request needs them. Each has
`asked`, false until the store has asked since it started, and then `up`,
whether the last request succeeded, and `success-age`, the seconds since
the last success (`null` for none).

**`service`:** `version`, `net` (the name of the network: `btc`, `bch`,
`btctest`...) and `time`, when the store answered, in ISO 8601 and UTC.

**`preparation`** (a store that is not ready yet, [Running](../README.md#running)): `phase` (`starting`, `asking`, `waiting-for-node`,
`waiting-for-download`, `waiting-for-index` or `bootstrap`), `rpc` and
`synced` as in `node`, then `headers` and `blocks`, the heights
of the node's best header and best block at its last answer, `index`, the
height of its index of coin statistics while the store waits for it,
`step`, the step of the bootstrap, `problem`, why the node does not
answer, and `rebuild`, why the database is built again; each of these
`null` when there is none.

The options that set the limits of the checks:

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--block-timeout` | `BLOCK_TIMEOUT` | the limit of the chain | Most seconds since the node's best block was made, or since the store heard of it if that is earlier; given, it replaces the limit of the chain ([The age of the best block](#the-age-of-the-best-block)) |
| `--tx-timeout` | `TX_TIMEOUT` | `1800` | Most seconds since the newest transaction or the best block, past which the check `mempool` is degraded |

### Examples

These are answers of the stores of the test suite, on regtest. The texts are
each on one line, as JSON has no way to continue a string. A healthy store,
the keeper of its fleet (200):

```json
{
  "ok": true,
  "degraded": false,
  "text": "Healthy. It has every block of its node up to height 152.",
  "checks": [
    {"type": "service", "ok": true, "degraded": false,
     "text": "Haskoin Store 3.0.0 on bchreg, at 2026-12-06T20:42:33Z.",
     "data": {"version": "3.0.0", "net": "bchreg", "time": "2026-12-06T20:42:33Z"}},
    {"type": "node", "ok": true, "degraded": false,
     "text": "The store follows its node: the node answers its RPC, its ZeroMQ messages arrive, and it is out of its initial block download.",
     "data": {"rpc": true, "zmq": true, "synced": true, "following": true,
              "stop": null, "checking": null, "reorganising": false}},
    {"type": "blocks", "ok": true, "degraded": false,
     "text": "The database has every block up to the best header, at height 152. The best header is new, within the 4 hours allowed.",
     "data": {"headers": 152, "blocks": 152, "lag": 0, "max-lag": 3, "age": 0, "max-age": 14400}},
    {"type": "database", "ok": true, "degraded": false,
     "text": "RocksDB writes at full speed. Nothing waits to be compacted or flushed.",
     "data": {"writes": "flowing", "pending-compaction-bytes": 0, "delayed-write-rate": 0,
              "running-compactions": 0, "running-flushes": 0, "immutable-memtables": 0,
              "size-bytes": 0, "live-data-bytes": 0, "background-errors": 0}},
    {"type": "mempool", "ok": true, "degraded": false,
     "text": "The shared mempool holds what the node's holds.",
     "data": {"synced": true, "primed": true, "restoring": false, "dirty": false,
              "known": 0, "held": 0, "pending": 0, "max-pending": 10000,
              "age": 0, "max-age": 1800}},
    {"type": "fleet", "ok": true, "degraded": false,
     "text": "The store is the keeper of its fleet: it writes the shared mempool and moves the fleet tip.",
     "data": {"rebuilding": false, "keeper": true, "conflict": false, "behind": false}},
    {"type": "prices", "ok": true, "degraded": false,
     "text": "The ticker of prices has not been asked since the store started. The history of prices has not been asked since the store started.",
     "data": {"ticker": {"asked": false}, "history": {"asked": false}}}
  ]
}
```

A failing store answers 503, with the same shape and `"ok": false`. For
example, a store that has not heard its node's best block since it started has
a check `blocks` with `"ok": false`, `"headers": null` and `"lag": null`, and a
check `mempool` with `"synced": false`, which passes.

A degraded store answers 200 with `"degraded": true` and a check with
`"degraded": true`, for example `prices` when the price service does not
answer. A store with an empty database whose node is in its initial block
download answers 503 with only the checks `service` and `preparation`
(`"phase": "waiting-for-download"`), and every other request with 503
(`behind-fleet`).

### How the answer is worked out

Each request works out the checks when it comes, the ages included,
from what the store keeps: nothing in the answer is older than the
request, but the database, which the store reads every five seconds.
The store also runs the checks by itself, to log a change of health and to
tell its fleet whether it may take its turns: as it starts, at each new
block, at each change of its node's state or best block, of the state of its
mirror of the mempool or of whether its database takes writes, and when the
best block becomes older than its limit (`max-age`); never on a clock. These
runs ask the node nothing.

**A reorganisation passes.** `reorganising` of the check `node` says that
the store is taking the node's reorganisation in, and requests go on
meanwhile. A deeper one than 3 blocks does not fail `blocks` either: while
the store takes blocks back and puts the node's new ones in, it measures
itself from the block it walked from, not from its database.

**Until the store has heard its node's best block** since it started, it
cannot tell how far behind its node it is, and does not pretend to:
`blocks` fails, with `"headers": null` and `"lag": null`. That lasts a
moment after the store starts, or for as long as its node does not
answer. A store in a fleet takes no turn in it until then, and none
while it is more than 3 blocks behind: a store that measured itself against
its own best block would find itself well, and could move the fleet back to
it. The age of the best block decides nothing of the turns: a fleet whose
network found no block for a while still moves.

### The age of the best block

The limit (`max-age` of the check `blocks`)
follows the chain, because the longest wait that a working node shows
depends on it. Without `--block-timeout` it is 4 hours on Bitcoin and its
test networks, 8 hours on Bitcoin Cash and its test networks, and 90
minutes on Bitcoin Cash once its chain has switched to blocks of one minute
(May 2027, CHIP-2025-03): the block that the store waits for decides, so the
limit changes when the store imports the first block of one minute. [block-gaps.md](block-gaps.md) has how the
limits were worked out, and what the check cannot tell apart (a network that
lost most of its hash rate looks like a stuck node). `--block-timeout`, given, is used as
it is, on every network. Where the chain switched is found from the times of
its headers, once for each new best block, and kept with that block's hash,
so a request of `/health` reads nothing for it, and a reorganisation needs
no care.

The ages of the best block and of the newest transaction (`age` of
the checks `blocks` and `mempool`) count from the block's time, or from
when the store first heard of the block if that is earlier, and are never
negative. A block's time may be up to two hours ahead of the clock by the
rules of consensus, and is on testnet4 as a rule: counted from its own
time alone, such a block would be younger than nothing, and the checks
could not fail until up to two hours after the limit. Counted
from when the store heard of it, they fail on time. After a restart, the store first
hears of its node's best block as it starts; the block's own time is then
the earlier, and keeps an old tip old: a chain that stopped does not look
new because the store started again.

### The database

The check `database` shows what RocksDB reports every
five seconds: `"writes"` is `flowing`, `delayed` or `stopped`, with
`"pending-compaction-bytes"` and `"delayed-write-rate"` (bytes a second, 0
when not delayed), and the work that explains it: `"running-compactions"`,
`"running-flushes"`, `"immutable-memtables"` (full tables in memory waiting
to be flushed), `"size-bytes"` and `"live-data-bytes"` of the files, and
`"background-errors"` since the database opened. RocksDB delays writes and
then stops them when its compactions fall behind ([Configuration](configuration.md#rocksdb)). A
number that RocksDB does not give is `null`, never 0. A `"writes"` of
`null`, which the store gives too before its first reading at start, fails
the check: the store cannot tell whether it imports blocks. Any other
`null` decides nothing. `"size-bytes"` counts the table files that the
database reads now (`rocksdb.live-sst-files-size`), not those that only
an old version of RocksDB's file list still holds, whose count walks
every file of every version. The
store logs a warning when writes are delayed or stopped and a line when
they recover.

- **Stopped writes make the store unhealthy:** it imports nothing until
  they flow again.
- **Delayed writes, and background errors, make the check degraded.**
  RocksDB slows writes for seconds at a time during a sync, and the store
  answers requests at full speed meanwhile. If the delay makes it fall
  behind, the check of the blocks fails.

### A server that is not synchronized

A server that is not synchronized with the network, because it does
not have the block to answer from yet and is two blocks behind the keeper or in
conflict with it, answers any request with 503 and `{"error": "behind-fleet"}`
(one that is only a block behind waits for the block instead), with the message
"This server is not synchronized with the network". Have the load balancer
try another server, and alert if one keeps saying it: its `/health` and
its log will say why.

## Overload

A store asked for more than its cores can do still answers the simple
requests at once. Only so many long requests run at once, and the limit
follows what the cores keep up with.
[congestion-control.md](congestion-control.md) explains the design.

- **What is limited:** the long routes, those that answer lists, whole
  blocks and xpubs. Each holds a slot until its last byte is sent.
  Requests for one thing by its key, such as a transaction or a balance,
  and those that read nothing from the database, such as `/health` and
  `/events`, are not limited.
- **The limit adapts.** A probe on each core notes how late a woken
  thread runs, less the pauses of GHC's collector, while long requests run
  and never while none does, so that an idle store costs nothing. When the
  slowest tenth of those delays is over the target (25 ms) and the cores are
  busy, the limit comes down by a quarter; when it is under, every slot is in
  use and the cores have room, the limit grows, as TCP CUBIC's window does.
  It stays between two a core and `--max-requests` (sixteen a core). Requests
  that wait for the disk give their cores back, so the limit grows for them.
- **The line** in front of the slots holds up to 64 requests for up to a
  second, and is managed by CoDel: when the line is overloaded, a request
  that finds no slot free is refused at once. While the cores have room and
  the limit is under its ceiling, the line waits for the limit to grow
  instead.
- **A refused request** gets 429, `{"error": "server-busy"}` and
  `Retry-After: 1`, as nginx's `limit_conn_status 429` does: clients and
  proxies take it to mean "come back later", where some retry a 503 at
  once. Have the load balancer try another server on a 429 (with nginx,
  `proxy_next_upstream error timeout http_429`).
- **Xpubs** are long requests like the others, and are answered at once:
  none waits for a job ([xpub-indexing.md](xpub-indexing.md)).
- **Behind nginx:** keep connections to the store open (`keepalive` in the
  `upstream`, with `keepalive_timeout` under Warp's idle timeout of 30
  seconds, and `proxy_http_version 1.1` with `proxy_set_header Connection
  ""` in the `location`): a new connection for each request makes the
  slowest requests much slower under load. And keep clients apart in the
  proxy: the store does not tell them apart, `limit_conn` per client address
  and `limit_req` do.
- **Off:** `--max-requests 0` answers every request as it comes, during a
  reorganisation too.
- **Watch** `web.cap.limit`, `web.cap.delay_us` and the refusals in
  [StatsD](#statsd). A limit stuck at the ceiling with long waits points at
  the disk; one stuck at the minimum with a high delay points at work that
  is not limited.

## StatsD

With `--statsd-host`, the store reports on the web server (`web.*`), the
database (`db.*`), the import of blocks (`store.*`), the fleet's cache of
xpubs (`fleet.cache.*`) and GHC's garbage collector (`rts.*`). Every name
starts with the prefix `haskoin_store` and the network: `web.reruns` of a
store of Bitcoin is `haskoin_store.btc.web.reruns`.

The store sends each sample as it is taken, and no statistics of its own:
the StatsD server, such as Telegraf, works them out. Of the commonest it
sends one sample in ten, marked `@0.1` so that the server counts it ten
times: the timings of the kinds of request, the counters `web.server_errors`,
`web.client_errors` and `web.reruns`, the reads of the database and the
counters of the fleet's cache. The others are sent whole. A gauge is sent
when it changes; `web.events_connected` and `db.iterators` as changes, `+1`
and `-1`, which the server adds up.

The metrics of the web server:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.<kind>` | timing | Milliseconds to answer a request of one kind, one metric for each: `web.address_balance`, `web.xpub_balances`, `web.transaction`, `web.blockchain_multiaddr` and so on |
| `web.server_errors` | counter | Requests that failed with a server error |
| `web.client_errors` | counter | Requests that failed with a client error |
| `web.reruns` | counter | Requests answered again because the fleet tip moved meanwhile |
| `web.events_connected` | gauge | Clients connected to the stream of events |

The reads of the database (`db.best_block`, `db.blocks`, `db.txs`,
`db.balances`, `db.unspents`) are counters of the items read, and `db.iterators`
a gauge of the iterators open on RocksDB.

The metrics of the block store:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `store.blocks` | gauge | Height of the best block |
| `store.block` | timing | Milliseconds to import a block, with publishing its events |
| `store.block_prepare` | timing | Of those, working out what the import needs of the block |
| `store.block_prefetch` | timing | Reading ahead what the rules will read |
| `store.block_read_unspents` | timing | Of the read ahead: the unspent outputs that the block spends |
| `store.block_apply` | timing | The rules, in memory |
| `store.block_write` | timing | Writing the batch to RocksDB |
| `store.last_block_ms`, `store.last_block_prepare_ms`, `store.last_block_prefetch_ms`, `store.last_block_apply_ms`, `store.last_block_write_ms` | gauge | The same times of the latest block, kept until the next one, so that a chart averaging seconds shows them right at any zoom |
| `store.block_pool`, `store.block_tip` | timing | Sent by the keeper alone, once for each move of the fleet tip: milliseconds from the end of the import of a block until the shared mempool is in step with the keeper's node again, and of those, until the keeper moved the fleet tip to the block. `store.block` does not count them ([mempool-mirror.md](mempool-mirror.md), "The time of the pool after a block") |
| `store.last_block_pool_ms`, `store.last_block_tip_ms` | gauge | The same times of the latest block, kept until the next one |
| `db.pending_compaction_bytes` | gauge | Bytes RocksDB has to compact, over every column family, every five seconds |
| `db.write_delayed` | gauge | Writes to RocksDB: 0 flowing, 1 delayed, 2 stopped |

A slow `store.block_prefetch` is the disk or RocksDB's cache, and the
`store.block_read_*` timings say which kind of key it waited for; the other
stages are mostly CPU.

The metrics of the fleet's cache:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `fleet.cache.hits` | counter | Requests about an xpub whose balances the cache gave |
| `fleet.cache.misses` | counter | Requests about an xpub that the cache did not have for the fleet tip and the gaps, which the store made on the spot |
| `fleet.cache.advanced` | counter | Of those, the ones that the store made from the entry of an earlier block and what the blocks between touched, without a full scan |

Each counter is raised at the member's turn by what it counted since the
last, and each gauge is set then.

Each new block makes every entry stale, so the first request for a key after
a block is a miss; the share of hits says how much of the load the cache takes.

The metrics of the garbage collector, sent once a second:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `rts.gcs` | counter | Collections |
| `rts.major_gcs` | counter | Collections of the whole heap |
| `rts.gc_pause_us` | counter | Microseconds that every thread was stopped for the collector |
| `rts.gc_pause_mean_us` | gauge | Mean pause of a collection in the last second |
| `rts.gc_pause_percent` | gauge | Share of the last second that every thread was stopped |
| `rts.gc_cpu_us` | counter | Microseconds of CPU that the collector used, on all cores |
| `rts.allocated_bytes` | counter | Bytes allocated |
| `rts.live_bytes` | gauge | Bytes live after the major collections of the second; unchanged without one ([Memory](#memory)) |
| `rts.heap_bytes` | gauge | Bytes that the heap holds from the system |

- **Every collection stops every thread**, the small ones too. While it is
  stopped the store answers nothing, not even `/health`, so a high
  `rts.gc_pause_percent` shows up as slow answers everywhere.
- **The executable runs with `+RTS -T`**, which GHC needs to keep these
  statistics. Without it, as in a program that uses the library, the log
  says so and there are no `rts.*` metrics.

The metrics of admission control ([Overload](#overload)):

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.cap.limit` | gauge | The limit on long requests, every half second while long requests run; the gauges of the controller keep their last value while none does |
| `web.cap.delay_us` | gauge | 90th percentile of the scheduler's delay in the last half second, without the collector's pauses, in microseconds |
| `web.cap.lateness_us` | gauge | The same with the collector's pauses |
| `web.cap.used` | gauge | Use of the cores that the controller sees, smoothed over two seconds, in hundredths of the capabilities |
| `web.cap.round_trip_us` | gauge | Time that a long request holds its slot, smoothed, in microseconds: the controller cuts at most once in it |
| `web.cap.overloaded` | gauge | 1 while CoDel finds the line overloaded |
| `web.cap.sojourn` | timing | Milliseconds that an admitted long request waited for its slot |
| `web.cap.refused_full` | counter | Requests refused because the line was full |
| `web.cap.refused_waited` | counter | Requests refused after waiting a second (`requestWait`) |
| `web.cap.refused_codel` | counter | Requests refused by CoDel |
| `web.requests_refused` | counter | Requests refused with `server-busy`, for any reason |
| `web.requests_running` | gauge | Long requests being answered, sent when it changes, at most once a second |
| `web.requests_waiting` | gauge | Long requests waiting for a slot, sent as `web.requests_running` |

And for each long route, named by the fixed segments of its path, such as
`address_transactions_full`: `web.cap.<route>.running` (gauge, the slots it
holds), `web.cap.<route>.waited` and `web.cap.<route>.held` (timings in
milliseconds: the wait for a slot, and the time that a request held it, to
the last byte) and `web.cap.<route>.refused` (counter).

`tools/grafana/haskoin-store.json` is a Grafana dashboard for these,
read from InfluxDB as [Telegraf](https://github.com/influxdata/telegraf)
writes the samples that a store sends. It needs Telegraf's `statsd`
input with percentiles of timings and `delete_gauges = false`:
[grafana.md](grafana.md) has the configuration, how to install the dashboard,
and what each panel's figure is made of.

## Database statistics

`/dbstats` answers the state of the RocksDB database in JSON: where its
memory goes, how big it is on disk, whether it keeps up with the writes,
and the limit of open files it runs under. Each number is an integer, in
bytes or a count, with its unit in its name. A number that RocksDB does
not give is `null`, never 0. Each part has a `text`, which says what its
numbers mean for an operator. A program reads the numbers: the texts may
change between versions. The client of haskoin-core reads it with
`GetDbStats` (a `DbStats`).

Read it in this order:

1. **Memory.** `total.memory-bytes` is what RocksDB uses outside the GHC
   heap: `total.memtable-bytes`, `total.table-reader-bytes` (the indexes
   and filters of the open table files) and `block-cache.usage-bytes`.
   The block cache fills up to `block-cache.capacity-bytes` and stays
   there. `families` says which column family holds what.
2. **Disk.** `sst-file-bytes` and `live-data-bytes` of each column family
   and of `total`: what is above the live data is data deleted or written
   over that compaction has not dropped yet. `files-per-level` counts the
   table files, level 0 first.
3. **Keeping up.** `total.pending-compaction-bytes`, `immutable-memtables`
   (more than one in a column family: flushes are behind),
   `running-compactions` and `running-flushes`, `write-stopped` and
   `delayed-write-rate-bytes-per-second` (0 when writes are not slowed
   down). The top `text` says whether anything needs attention.
4. **Limits.** `total.table-files` against `open-files-limit`, a number or
   `"unlimited"` (see [Configuration](configuration.md#rocksdb)).

A call answers from what RocksDB keeps up to date, with no read of a table
file, so the endpoint is cheap enough to poll. It leaves out RocksDB's own
report (`rocksdb.stats`), which is text with tables and histograms whose
format changes with RocksDB.

The answer holds `text`, `families` (one object for each column family, with
the fields above), `total`, `block-cache`, `running-compactions`,
`running-flushes`, `write-stopped`, `delayed-write-rate-bytes-per-second`,
`background-errors` and `open-files-limit`. An example of a large database
(the test `DbStatsSpec` reads it back as a client would):

```json
{
  "text": "The database keeps up with the writes of the store. Writes go through at full speed. Compaction has 1.1 GiB to rewrite. Running now: 1 compaction and 0 flushes.",
  "families": [
    {
      "name": "tx",
      "memtable-bytes": 67108864,
      "table-reader-bytes": 5100000000,
      "immutable-memtables": 0,
      "pending-compaction-bytes": 0,
      "live-data-bytes": 540000000000,
      "sst-file-bytes": 552000000000,
      "files-per-level": [1, 5, 52, 512, 7630],
      "estimated-keys": 1180000000,
      "text": "Column family tx: memtables 64.0 MiB, table readers (indexes and filters) 4.7 GiB. On disk, 514.0 GiB of table files in 8,200 files (1, 5, 52, 512, 7,630 by level), live data 502.9 GiB. About 1,180,000,000 keys. Nothing to compact. No full memtable waits to be flushed."
    },
    {
      "name": "addr-tx",
      "memtable-bytes": 33554432,
      "table-reader-bytes": 2400000000,
      "immutable-memtables": 1,
      "pending-compaction-bytes": 1200000000,
      "live-data-bytes": 300000000000,
      "sst-file-bytes": 310000000000,
      "files-per-level": [3, 6, 48, 470, 4100],
      "estimated-keys": 2900000000,
      "text": "Column family addr-tx: memtables 32.0 MiB, table readers (indexes and filters) 2.2 GiB. On disk, 288.7 GiB of table files in 4,627 files (3, 6, 48, 470, 4,100 by level), live data 279.3 GiB. About 2,900,000,000 keys. 1.1 GiB to compact. 1 full memtable waits to be flushed."
    }
  ],
  "total": {
    "memtable-bytes": 100663296,
    "table-reader-bytes": 7500000000,
    "immutable-memtables": 1,
    "pending-compaction-bytes": 1200000000,
    "live-data-bytes": 840000000000,
    "sst-file-bytes": 862000000000,
    "table-files": 12827,
    "estimated-keys": 4080000000,
    "memory-bytes": 8671663296,
    "text": "Memory of RocksDB outside the GHC heap: 8.0 GiB, of which memtables 96.0 MiB, table readers 6.9 GiB and block cache 1,021.3 MiB. Table files: 802.8 GiB, live data 782.3 GiB. 12,827 table files, with no limit of open files: all stay open."
  },
  "block-cache": {
    "capacity-bytes": 1073741824,
    "usage-bytes": 1071000000,
    "pinned-bytes": 2097152,
    "text": "Block cache: used 1,021.3 MiB of 1.0 GiB (99.7%), pinned by reads in progress 2.0 MiB."
  },
  "running-compactions": 1,
  "running-flushes": 0,
  "write-stopped": false,
  "delayed-write-rate-bytes-per-second": 0,
  "background-errors": 0,
  "open-files-limit": "unlimited"
}
```

## Memory

The resident memory of the store is its GHC heap plus RocksDB.

- **RocksDB:** the block cache and memtables fill up to `--block-cache-mb`
  and 256 MiB, then stay there. The indexes and filters of the open table
  files come on top, about 0.9% of the database (see
  [Configuration](configuration.md#rocksdb)). `/dbstats` gives the three and
  their sum (`total.memory-bytes`, [Database statistics](#database-statistics)).
- **The heap** gives memory back to the system as soon as it no longer
  needs it. The executable is built with
  `--disable-delayed-os-memory-return` for that. Without the flag, Linux
  keeps counting returned memory as resident until it needs it, and the
  heap looks as if it never shrinks after a peak.
- **The heap collects less often**, with 64 MiB of new objects for each
  core between collections (`-A64m`), where GHC's default is 4. Every
  collection stops every thread, so fewer collections mean less time stopped.
  The price is more memory for each core, and longer pauses, though rarer.
  To change it, set for example `GHCRTS=-A16m` in the environment of the
  store. If you build the store some other way, pass
  `+RTS -A64m --disable-delayed-os-memory-return -RTS` yourself.
- **The collector is GHC's default**, which copies. `GHCRTS=--nonmoving-gc`
  selects the non-moving one.
- **The watch of the node's files** holds the records of the node's files
  that the store has not taken in or checked yet
  ([shared-files.md](shared-files.md)). A database that followed from the
  genesis block has every file walked at the first start, which on a chain
  of small blocks is hundreds of thousands of records, given back at the
  next major collection.
- **`rts.live_bytes`** is the live heap after the major collections of
  the second, and `rts.heap_bytes` what the heap holds from the system.
- **A quiet store collects as an idle program.** GHC collects the whole
  heap of a program that has had nothing to run for 0.3 s (`-I`), and gives
  back what that frees. Nothing in the store wakes more often than that
  while it has no request to answer, but a few waits on a clock: the member's
  turn every two seconds, the renewal of the lease of the mirror, and the
  poll of RocksDB's stalls every five seconds
  ([concurrency.md](concurrency.md), "What still waits on a clock").
  `+RTS -I0` turns the idle collection off. A store that is never idle for
  0.3 s collects its old generation only when that has doubled.
- **A Redis that is gone ends what waits in it.** The read of the fleet's
  events and the subscriber of Redis's announcements wait without end. A
  Redis that dies closes their connection; one whose machine or network
  vanished is found by TCP keepalive at the system's timing (on Linux
  `net.ipv4.tcp_keepalive_time`, `tcp_keepalive_intvl` and
  `tcp_keepalive_probes`). The store has no time of its own for it.
- **A stop ends in bounded time.** The web server closes the connections
  that it still serves, streams of events included, and the keeper gives
  the keeping up waiting for Redis for one lease at most (ten seconds by
  default): a frozen Redis delays the stop of a store by a lease, and no
  more.

## Logs

Logs go to standard error, one line per message, tagged with the component,
such as `[Info#Follower] Best block: ...`. Run as a service of systemd or in
a container of Podman, with the output not a terminal, each line begins with
its priority mark for the journal (`<7>` debug, `<6>` Info, `<4>` Warn, `<3>`
Error), which the journal strips and uses: `journalctl -p warning -u
haskoin-btc-store` shows the Warn and Error lines only. A terminal or a file
gets the plain line.

| Level | What it is for |
| --- | --- |
| Error | Something wrong with the store or its database. Alert on these |
| Warn | Something unusual that the store dealt with: the link to the node down, the price service not answering, a block taken back, the shared mempool of a fleet started again |
| Info | Milestones: start-up, the link to the node up, each new best block |
| Debug | Everything else, with `--debug`: each transaction, each request |

What the log says about the server itself, without `--debug`:

- **Health.** One line when `/health` changes: `No longer healthy: `
  with the texts of the checks that fail, such as `The database is 5
  blocks behind the best header, at height 900, more than the 3 allowed:
  ...`, as a warning, and `Healthy again`. A store that is still syncing
  says `Not healthy yet` once, which is not a warning. A store that is not
  ready yet logs each change of its phase, with the text of its check
  `preparation`.
- **Slow requests.** A warning for a request that took 5 seconds
  (`slowRequest`) or more to answer, with the request and how long it took, until
  the last byte was sent. A client or proxy that reads slowly can make a
  request slow too. A response cut short ends in `, cut short`. The stream
  of events is left out.
- **Every request**, with `--access-log`, which is off by default:
  `203.0.113.7 GET /block/best HTTP/1.1: 200 OK, 0.4 ms`. A public
  server usually has a proxy in front that keeps this log better. The
  address is the first of `X-Forwarded-For` when a proxy sent one, and
  `unix` for a client on a [Unix socket](api.md#unix-sockets) without one.

A store that loses Redis stops, and says so in its last line:
`haskoin-store: Redis closed its connection to the store: …`.

Nothing that a client does is an error. A transaction that the node
refuses, a request with a bad parameter or for something unknown, and a
client that hangs up are all ordinary on a public server: the first is
logged as information, the others for debugging.

