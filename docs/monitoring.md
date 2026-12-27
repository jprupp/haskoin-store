# Monitoring

An operator needs to know whether a store can serve, why not, and where its memory and time go. A store says it four
ways: `/health` (can it serve, and if not, why), `/dbstats` (how big the database is on disk, and what it holds in
memory), metrics over StatsD, and its log. It also limits long requests so that a busy store stays up. This page is
for the operator; it says what each shows and what to do about it.

For a quick look from a terminal, `hsq` prints a summary of `/health` ([hsq.md](hsq.md)).

## Words used here

The shared words, such as store, fleet and keeper, are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **check** | One part of the answer of `/health`: what it looks at, and whether it passes, is degraded or fails. |
| **degraded** | Working, but someone should look. It never fails the health. |
| **long request** | A request that answers a list, a whole block or an xpub. Only so many run at once, each in a **slot**. |

## Health

`/health` says whether the store can serve, and why not. Point your load balancer at it: a store that answers
503 gets no requests until it answers 200 again. A store that syncs from scratch answers 503 until it has its
node's blocks.

| Status | Meaning |
| --- | --- |
| 200 | No check fails; some may be degraded |
| 503 | A check fails; the body says which, and `Retry-After` says to ask again in 5 seconds |

Every answer has `Cache-Control: no-store`, and `/health` is never held in the admission line ([Overload](#overload)).

**The format** is made to outlive the checks that it carries: a client written today reads the answer of a
later store, whatever checks it adds or drops. The root has `ok`, `degraded` and a `text` for people, then
`checks`, a list of objects, each with:

| Field | What it says |
| --- | --- |
| `type` | What the check looks at: a stable name in lower case, with hyphens ([The checks](#the-checks)) |
| `ok` | The check passes or is degraded: `false` only when it fails |
| `degraded` | The check works, and someone should look: a price service that fails |
| `text` | What the check found, in words for people |
| `data` | What the check found, for programs: an object whose fields depend on the type, `{}` when there is none |

A check is passing (`ok` true, `degraded` false), degraded (`ok` true, `degraded` true) or failing (`ok`
false, `degraded` false). `ok` false with `degraded` true is not a state; a client reads it as failing. The root
is in the same three states: `ok` is true exactly when no check fails, and `degraded` is true exactly when no
check fails and at least one is degraded. Its `text` says the state, then what fails, then what is degraded.

What a client can rely on, for any later version:

- **Ignore what you do not know.** A check of an unknown type, and an unknown field of `data`, are skipped, never
  an error: a later version may add or drop checks and fields.
- **`ok`, `degraded` and `text` are enough** for any monitor, at the root or in each check. A program that wants
  more reads `data` of the types it knows.
- **Every fact of a `text` is also a field of `data`.** The words may change; the fields keep their names and
  meanings.
- **The list may hold two checks of one type** in a later version; today each type is there once at most.

### The checks

The store answers 200 when no check fails. Redis is not checked: a store that loses Redis stops.

| Type | What it looks at | Fails | Degraded |
| --- | --- | --- | --- |
| `service` | What the store is: its version, its network, the time of the answer | never | never |
| `node` | How the store stands with its node | its RPC does not answer, its ZeroMQ messages do not arrive, it is in its initial block download, or the store stopped following it | never |
| `blocks` | Whether the database has the node's blocks, and whether the node's best block is recent | more than 3 blocks behind, the node's best block not known yet, or older than the limit of the chain (4 hours on Bitcoin, 8 on Bitcoin Cash, 90 minutes on Bitcoin Cash after its switch to one-minute blocks) or than `--block-timeout` | never |
| `mempool` | How the shared mempool stands with the node's | never | no transaction and no block for `--tx-timeout`, or more than 10,000 asked of the node and not taken in |
| `fleet` | How the store stands with its fleet | its node is on another chain than the block that the keeper holds next, or two blocks or more behind it | never |
| `prices` | The price service of the Blockchain.info endpoints | never | its last request to the ticker or the history failed |
| `preparation` | What a store that is not ready yet is doing | always | never |

The checks of the mempool and the prices never fail: a store at the head of the chain answers every request
rightly from what it has, and a price service that does not answer leaves the prices stale or missing, nothing
more. A store run with `--no-blockchain-info` asks for no price, makes no HTTP session, and has no check
`prices`. `preparation` is the only check but `service` of a store that is not ready yet
([Running](../README.md#running)); a ready store has none.

The options that set the limits:

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--block-timeout` | `BLOCK_TIMEOUT` | the limit of the chain; none on regtest | Most seconds since the node's best block was made, or since the store heard of it if that is earlier; given, it replaces the limit of the chain; `-1` means no limit on any network ([The age of the best block](#the-age-of-the-best-block)) |
| `--tx-timeout` | `TX_TIMEOUT` | `1800` | Most seconds since the newest transaction or the best block, past which `mempool` is degraded |

### What each check holds in `data`

**`node`** (`NodeHealth` of `Haskoin.Store.Data`, in haskoin-client):

| Field | What it says |
| --- | --- |
| `rpc` | The node answers its JSON-RPC: its last call answered. Fails the check when false |
| `zmq` | The store's subscription to the node's ZeroMQ messages is connected, and nothing else. Fails the check when false. A gap in the messages leaves it `true`: the store then reads the node's mempool again (`dirty` of `mempool` shows it) and asks for the node's best block again (`blocks` shows it until the blocks are in) |
| `synced` | The node is out of its initial block download, as it last said; always true on regtest, where the flag only says that the last block is more than a day old. Fails the check when false |
| `following` | The store follows the node's chain: its follower has not stopped, and it owes no check of the store's chain (at the start, or after the link lost its node). Fails the check when false |
| `stop` | Why the follower stopped, in one sentence; `null` otherwise. The `text` and the log say it too |
| `checking` | While the store checks its chain with the node's files, after the node started again, and at a start of the store that does not know the places checked: `{"done": 500, "total": 2100}`, the blocks looked at, of how many (`done` is 0 while the check is due and has not begun); `null` otherwise. `following` is `true` exactly when `stop` and `checking` are both `null` |
| `reorganising` | The store is taking a reorganisation of the node's chain in; requests go on meanwhile, from the fleet tip ([architecture.md](architecture.md)). Decides nothing |

A request of `/health` makes the store ask the node how it stands (`getblockchaininfo`) and is answered at once
from what it knew before: the answer of a request shows in the next one.

**`blocks`:** `headers`, the height of the node's best header (`null` until the store has heard it since it
started); `blocks`, the height of the best block of the database, or, while the store walks over a
reorganisation, that of the block it walked from until its database is higher again; `lag`, how many blocks the
store is behind (`null` with `headers`); `max-lag`, the most allowed (3); `age`, the seconds since the best
header came; and `max-age`, the most allowed (-1: no limit; [The age of the best block](#the-age-of-the-best-block)).

**`mempool`** says how the pool stands with the mempool of the keeper's node, as the keeper reports it to the
whole fleet ([mempool-mirror.md](mempool-mirror.md)):

| Field | What it says |
| --- | --- |
| `synced` | The pool holds the node's mempool as the keeper last read it: everything that the reading named is taken in, and the keeper has missed nothing since. What the node takes after the reading is on its way and does not make it `false`. Never unknown |
| `primed` | The pool has been synced at least once since the store started. A store whose pool started again is primed and not synced |
| `restoring` | A reorganisation took transactions out of the pool that it has not had back yet: `true` from the move of the fleet tip that abandoned blocks until the pool holds everything that the first whole reading of the node's mempool after it named. Every store says it, at most one second after the move: from its view of the pool in memory while that is fresh, else from Redis, and `true` if Redis cannot be read or does not answer within two seconds ([design/pool-view-cache.md](design/pool-view-cache.md)). A client that must not miss a transaction should wait while it is `true`. A pool emptied and filled again says `rebuilding` of `fleet` instead |
| `dirty` | The keeper may have missed some transactions, and is about to read the node's mempool again |
| `known`, `held` | `known`: how many distinct transactions are on their way to the pool (to fetch, being fetched, or refused for now). `held`: how many of them the pool refused and are not wanted again yet, because a parent is missing or a conflict lasts until the next block. `held` is never more than `known` |
| `pending`, `max-pending` | How many of the node's transactions this store asked for and has not taken in yet, and the most before the check is degraded (10,000) |
| `age`, `max-age` | Seconds since the newest transaction of the pool or the best header came, whichever is newer, and the most before the check is degraded (`--tx-timeout`) |

To give a new store traffic only once its mempool is as full as it can be, wait for `synced` to be `true`: a
store whose pool is not synced is healthy, and its check `mempool` passes.

**`fleet`:**

| Field | What it says |
| --- | --- |
| `rebuilding` | The shared mempool fills again from the keeper's node, after it was emptied or another store took the keeping, until the keeper's mirror is in sync. Every store says it, at most one second after the pool was emptied, read as `restoring` is. Answers show part of the mempool meanwhile; the check is degraded and passes |
| `keeper` | This store keeps the pool of the fleet: it writes the shared mempool and moves the fleet tip ([fleet-mempool.md](fleet-mempool.md)) |
| `conflict` | Fails the check. The store's node follows another chain than the block that the keeper holds next, with at least as much work |
| `behind` | Fails the check. The store's newest block is two blocks or more below that block: a catch-up rather than one import |
| `generation` | Another word each time that a reorganisation, a restart of the pool or the loss of Redis's data takes transactions out of the shared mempool, the same from every store of the fleet. `null` if Redis cannot be read, or no store ever wrote to the pool. Decides nothing: a client that reads the mempool in several requests compares it before and after ([mempool-mirror.md](mempool-mirror.md#to-read-the-mempool-in-several-requests)) |

A store that fails either does not answer for its fleet, so a balancer sends its requests elsewhere; it goes on
following its node and voting ([one-fleet.md](one-fleet.md), "Health").

**`prices`:** `ticker`, the latest prices asked on a period, and `history`, the past prices asked when a request
needs them. Each has `asked`, false until the store has asked since it started; then `up`, whether the last
request succeeded, and `success-age`, the seconds since the last success (`null` for none).

**`service`:** `version`, `net` (the name of the network: `btc`, `bch`, `btctest`...) and `time`, when the store
answered, in ISO 8601 and UTC.

**`preparation`** (a store that is not ready yet, [Running](../README.md#running)): `phase` (`starting`,
`asking`, `waiting-for-node`, `waiting-for-download`, `waiting-for-index` or `bootstrap`), `rpc` and `synced` as
in `node`, `headers` and `blocks` (the heights of the node's best header and best block at its last answer),
`index` (the height of its index of coin statistics while the store waits for it), `step` (the step of the
bootstrap), `problem` (why the node does not answer) and `rebuild` (why the database is built again); each
`null` when there is none.

### Examples

These are answers of the stores of the test suite, on regtest. The texts are each on one line, as JSON has no
way to continue a string. A healthy store, the keeper of its fleet (200):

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
    {"type": "mempool", "ok": true, "degraded": false,
     "text": "The shared mempool holds what the node's holds.",
     "data": {"synced": true, "primed": true, "restoring": false, "dirty": false,
              "known": 0, "held": 0, "pending": 0, "max-pending": 10000,
              "age": 0, "max-age": 1800}},
    {"type": "fleet", "ok": true, "degraded": false,
     "text": "The store is the keeper of its fleet: it writes the shared mempool and moves the fleet tip.",
     "data": {"rebuilding": false, "keeper": true, "conflict": false, "behind": false,
              "generation": "5d1f0c8e27ab9346"}},
    {"type": "prices", "ok": true, "degraded": false,
     "text": "The ticker of prices has not been asked since the store started. The history of prices has not been asked since the store started.",
     "data": {"ticker": {"asked": false}, "history": {"asked": false}}}
  ]
}
```

A failing store answers 503 with the same shape and `"ok": false`: one that has not heard its node's best block
yet has a check `blocks` with `"ok": false`, `"headers": null` and `"lag": null`. A degraded store answers 200 with
`"degraded": true`, and `"degraded": true` in the check, for example `prices` when the price service does not
answer. A store with an empty database whose node is in its initial block download answers 503 with only the
checks `service` and `preparation` (`"phase": "waiting-for-download"`), and every other request with 503
(`behind-fleet`).

### How the answer is worked out

Each request works out the checks when it comes, the ages included, from what the store keeps. The store also runs the
checks by itself, to log a change of health and to tell its fleet whether it may take its turns: as it starts, at each
new block, at each change of its node's state or best block, or of the state of its mempool mirror, and when the best
block becomes older than its limit (`max-age`); never on a clock. These runs ask the node nothing.

**A reorganisation passes.** `reorganising` of `node` says that the store is taking the node's reorganisation in,
and requests go on meanwhile. A reorganisation deeper than 3 blocks does not fail `blocks` either: while the
store takes blocks back and puts the node's new ones in, it measures itself from the block it walked from, not
from its database.

**Until the store has heard its node's best block** since it started, it cannot tell how far behind its node it
is, and does not pretend to: `blocks` fails, with `"headers": null` and `"lag": null`. That lasts a moment after
the start, or as long as the node does not answer. A store in a fleet takes no turn until then, and none while it
is more than 3 blocks behind: a store that measured itself against its own best block would find itself well and
could move the fleet back to it. The age of the best block decides nothing of the turns: a fleet whose network
found no block for a while still moves.

### The age of the best block

The limit (`max-age` of `blocks`) follows the chain, because the longest wait that a working node shows depends on
it. Without `--block-timeout` it is 4 hours on Bitcoin and its test networks, 8 hours on Bitcoin Cash and its test
networks, and 90 minutes on Bitcoin Cash once its chain has switched to blocks of one minute (May 2027,
CHIP-2025-03): the limit changes when the store imports the first block of one minute. [block-gaps.md](block-gaps.md)
says how the limits come out and what the check cannot tell apart (a network that lost most of its hash rate looks
like a stuck node). On regtest there is no limit: its blocks come only when asked for. `--block-timeout`, given, is
used as it is, on every network, and `-1` means no limit on any network (any other negative number is refused at
start). With no limit, `max-age` says -1. The store finds where the chain
switched from the times of its headers, once for each new best block, and keeps it with that block's hash, its
height and its time, so `/health` reads the database once for each new best block, and a reorganisation needs no care.

The ages of the best block and of the newest transaction (`age` of `blocks` and `mempool`) count from the block's
time, or from when the store first heard of the block if that is earlier, and are never negative. By the rules of
consensus a block's time may be up to two hours ahead of the clock (on testnet4 it usually is); counted from its
own time alone, such a block would be younger than nothing, and the checks could not fail until up to two hours
after the limit. After a restart the store first hears of its node's best block as it starts; the block's own time
is then the earlier, so a chain that stopped does not look new because the store started again.

### A server that is not synchronized

A server two blocks behind the keeper, or in conflict with it, answers any request with 503 and
`{"error": "behind-fleet"}` ("This server is not synchronized with the network"). One only a block behind waits
for the block instead. Have the load balancer try another server, and alert if one keeps saying it: its `/health`
and its log say why.

## Overload

A store asked for more than its cores can do still answers the simple requests at once. Only so many long
requests run at once, and the limit follows what the cores keep up with.
[congestion-control.md](congestion-control.md) explains the design.

- **What is limited:** the long routes, those that answer lists, whole blocks and xpubs. Each holds a slot until
  its last byte is sent. Requests for one thing by its key, such as a transaction or a balance, and those that
  read nothing from the database, such as `/health` and `/events`, are not limited. Xpubs are long requests like
  the others, and none waits for a job ([xpub-indexing.md](xpub-indexing.md)).
- **The limit adapts.** A probe on each core notes how late a woken thread runs, less the pauses of GHC's
  collector, while long requests run and never while none does, so an idle store costs nothing. When the slowest
  tenth of those delays is over the target (25 ms) and the cores are busy, the limit comes down by a quarter; when
  it is under, every slot is in use and the cores have room, the limit grows, as TCP CUBIC's window does. It stays
  between two a core and `--max-requests` (sixteen a core; 0 turns the limit off). Requests that wait for the disk give
  their cores back, so the limit grows for them.
- **The line** in front of the slots holds up to 64 requests for up to a second, and is managed by CoDel: when
  the line is overloaded, a request that finds no slot free is refused at once. While the cores have room and the
  limit is under its ceiling, the line waits for the limit to grow instead.
- **Huge lists take turns.** A list of more than 5,000 entries of an address, or of several, is answered in a turn, one
  a core, in place of a slot. It waits for it up to 20 seconds in a line of its own, so quick lists never wait behind
  huge ones ([congestion-control.md](congestion-control.md#huge-lists-take-turns)).
- **A refused request** gets 429, `{"error": "server-busy"}` and `Retry-After: 1`, as nginx's
  `limit_conn_status 429` does: clients and proxies take it to mean "come back later", where some retry a 503 at
  once. Have the load balancer try another server on a 429 (with nginx, `proxy_next_upstream error timeout
  http_429`).
- **Behind nginx:** keep connections to the store open (`keepalive` in the `upstream`, with `keepalive_timeout`
  under Warp's idle timeout of 30 seconds, and `proxy_http_version 1.1` with `proxy_set_header Connection ""` in
  the `location`): a new connection for each request makes the slowest requests much slower under load. Keep
  clients apart in the proxy too: the store does not tell them apart, `limit_conn` per client address and
  `limit_req` do.
- **Watch** `web.cap.limit`, `web.cap.delay_us` and the refusals in [StatsD](#statsd). A limit stuck at the
  ceiling with long waits points at the disk; one stuck at the minimum with a high delay points at work that is
  not limited.

## StatsD

With `--statsd-host`, the store reports on the web server (`web.*`), the database (`db.*`), the import of blocks
(`store.*`), the fleet's cache of xpubs (`fleet.cache.*`) and GHC's garbage collector (`rts.*`). Every name starts
with the prefix `haskoin_store` and the network: `web.server_errors` of a store of Bitcoin is
`haskoin_store.btc.web.server_errors`.

The store sends each sample as it is taken, and no statistics of its own: the StatsD server, such as Telegraf,
works them out. Of the commonest, it sends one sample in ten, marked `@0.1` so that the server counts it ten
times: the timings of the kinds of request, `web.server_errors`, `web.client_errors`, the reads of the database
and the counters of the fleet's cache. The others are sent whole. A gauge is sent when it changes;
`web.events_connected` as changes, `+1` and `-1`, which the server adds up.

The metrics of the web server:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.<kind>` | timing | Milliseconds to answer a request of one kind, one metric for each: `web.address_balance`, `web.xpub_balances`, `web.transaction`, `web.blockchain_multiaddr` and so on |
| `web.server_errors` | counter | Requests that failed with a server error |
| `web.client_errors` | counter | Requests that failed with a client error |
| `web.events_connected` | gauge | Clients connected to the stream of events |

Counters of the items read from the database: `db.best_block`, `db.blocks`, `db.txs`, `db.balances` and
`db.unspents`.

The metrics of the block store:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `store.blocks` | gauge | Height of the best block |
| `store.block` | timing | Milliseconds to import a block, with publishing its events |
| `store.block_prepare` | timing | Of those, working out what the import needs of the block |
| `store.block_prefetch` | timing | Reading the block's undo record and finding the outputs that it spends |
| `store.block_read_unspents` | timing | Of those: finding the outputs that the block spends |
| `store.block_apply` | timing | The rules, in memory |
| `store.block_write` | timing | Putting the step of the block on the recent layer, with the wait for a fold when the layer is full (232 blocks) |
| `store.last_block_ms`, `store.last_block_prepare_ms`, `store.last_block_prefetch_ms`, `store.last_block_apply_ms`, `store.last_block_write_ms` | gauge | The same times of the latest block, kept until the next one, so that a chart averaging seconds shows them right at any zoom |
| `store.block_pool`, `store.block_tip` | timing | Sent by the keeper alone, once for each move of the fleet tip: milliseconds from the end of the import of a block until the shared mempool is in step with the keeper's node again, and of those, until the keeper moved the fleet tip to the block. `store.block` does not count them ([mempool-mirror.md](mempool-mirror.md), "The time of the pool after a block") |
| `store.last_block_pool_ms`, `store.last_block_tip_ms` | gauge | The same times of the latest block, kept until the next one |
| `store.mempool_lost` | counter | Gaps in the node's messages of the mempool (`sequence` on Bitcoin Core, `hashtx` on Bitcoin Cash Node) that the store saw, the start of each subscription left out. Each makes the store read the node's mempool again; many say that the store reads its ZeroMQ socket too slowly |

A slow `store.block_prefetch` is the disk, and `store.block_read_unspents` says whether it
waited for the unspent outputs. A slow `store.block_write` is an import that waits for a fold or a join: the disk
too, in a store that catches up. The other stages are mostly CPU.

The metrics of the fleet's cache ([xpub-indexing.md](xpub-indexing.md)). Each counter is raised at the member's
turn by what it counted since the last, and each gauge is set then.

| Metric | Kind | Meaning |
| --- | --- | --- |
| `fleet.cache.hits` | counter | Requests about an xpub whose tree the cache gave |
| `fleet.cache.misses` | counter | Requests about an xpub that the cache did not have for the fleet tip and the gaps, which the store made on the spot |
| `fleet.cache.advanced` | counter | Of those, the ones that the store made from the tree of an earlier block and what the blocks between touched, without a full scan |

Each new block makes every tree stale, so the first request for a key after a block is a miss; the share of hits
says how much of the load the cache takes.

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

- **Every collection stops every thread**, the small ones too. While it is stopped the store answers nothing, not
  even `/health`, so a high `rts.gc_pause_percent` shows up as slow answers everywhere.
- **The executable runs with `+RTS -T`**, which GHC needs to keep these statistics. Without it, as in a program
  that uses the library, the log says so and there are no `rts.*` metrics.

The metrics of admission control ([Overload](#overload)):

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.cap.limit` | gauge | The limit on long requests, every half second while long requests run; the gauges of the controller keep their last value while none does |
| `web.cap.delay_us` | gauge | 90th percentile of the scheduler's delay in the last half second, without the collector's pauses, in microseconds |
| `web.cap.lateness_us` | gauge | The same with the collector's pauses |
| `web.cap.used` | gauge | Use of the cores that the controller sees, smoothed over two seconds, in hundredths of the capabilities |
| `web.cap.round_trip_us` | gauge | Time that a long request holds its slot, smoothed, in microseconds: the controller cuts at most once in it |
| `web.cap.overloaded` | gauge | 1 while CoDel finds the line overloaded |
| `web.cap.sojourn` | timing | Milliseconds that an admitted long request waited for its slot, or for its turn |
| `web.cap.refused_full` | counter | Requests refused because the line was full |
| `web.cap.refused_waited` | counter | Requests refused after waiting too long: a second for a slot, 20 for a turn |
| `web.cap.refused_codel` | counter | Requests refused by CoDel |
| `web.cap.turns` | gauge | Huge lists that hold a turn, sent as `web.requests_running` |
| `web.cap.turns_lapsed` | gauge | Huge lists that go on after their turn went to another |
| `web.cap.turns_waiting` | gauge | Requests that wait for a turn |
| `web.requests_refused` | counter | Requests refused with `server-busy`, for any reason |
| `web.requests_running` | gauge | Long requests being answered, sent when it changes, at most once a second |
| `web.requests_waiting` | gauge | Long requests waiting for a slot or a turn, sent as `web.requests_running` |

For each long route, named by the fixed segments of its path, such as `address_transactions_full`:
`web.cap.<route>.running` (gauge, the slots and turns it holds), `web.cap.<route>.waited` and `web.cap.<route>.held`
(timings in milliseconds: the wait for a slot or a turn, and the time that a request held it, to the last byte; a
huge list counts in both, once for its slot and once for its turn) and
`web.cap.<route>.refused` (counter).

`tools/grafana/haskoin-store.json` is a Grafana dashboard for these, read from InfluxDB as
[Telegraf](https://github.com/influxdata/telegraf) writes the samples that a store sends. [grafana.md](grafana.md)
has the Telegraf configuration, how to install the dashboard, and what each panel's figure is made of.

## Database statistics

`/dbstats` answers the state of the database in JSON: how big its files are, which generation of the folder is
current, and how many blocks are held in memory. Sizes are in bytes. The `text` is for people and may change between
versions. A client reads it as `DbStats` of haskoin-client. This sample has made-up numbers and two of the files:

```json
{
  "text": "The files hold the blocks up to height 950,000, in 9.3 GiB. The memory holds the newest 108 blocks, up to height 950,108, in 300.0 MiB.",
  "best": {"height": 950108, "hash": "00000000000000000000a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7"},
  "settled": {"height": 950000, "hash": "000000000000000000013c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c"},
  "generation": 41,
  "layer-steps": 108,
  "layer-bytes": 314572800,
  "kept-steps": 100,
  "file-bytes": 10027471584,
  "directory-bytes": 150994944,
  "files": [
    {
      "table": "blocks",
      "kind": "array",
      "recent": false,
      "file": "blocks.arr",
      "bytes": 212800224,
      "records": 950001,
      "directory-bytes": null
    },
    {
      "table": "coins",
      "kind": "run",
      "recent": false,
      "file": "coins.37.run",
      "bytes": 9663676416,
      "records": null,
      "directory-bytes": 150994944
    }
  ]
}
```

Read it in this order:

1. **Disk.** `file-bytes` is what the database takes on disk, and `files` has the size of each file, with its
   table. The design estimates about 220 GB on Bitcoin; that is an estimate and not a measure.
   `directory-bytes` is the part of it that the store also holds in memory: a directory lies beside each file of
   the kind `index` or `run`, and is `null` for the others.
2. **The generation.** It goes up by one each time files are replaced: at each fold, which moves the oldest of
   the blocks in memory into the files, and at each join of a small file of new changes (`recent`) into its
   large one.
3. **The blocks in memory.** `layer-steps` counts them and `layer-bytes` is what they take: 100 to 116 blocks
   at the tip, once the chain is that long. There are more while a fold or a join runs and the store catches up, and
   never more than 232: the import then waits for the next fold. A number that stays at 232 says that the folds are
   slower than the import. `kept-steps` of them stay at each fold: a reorganisation deeper than that needs a rebuild.

`best` is the newest block of the store and `settled` the newest one in the files; each is `null` until there is
one. `records` is `null` for a `run`, which does not count them.

## Memory

The resident memory of the store is its GHC heap, the newest blocks of the database and the page cache that the system
gives its files.

- **The database** holds the newest blocks in memory (100 to 116 at the tip, never more than 232), the directories of
  its files (`directory-bytes`), and about 90 bytes for each block of the chain, of which 81 are outside the heap:
  `rts.live_bytes` and `rts.heap_bytes` do not count them. It reads the rest from its files, which the system's page
  cache keeps: memory that the heap leaves free goes to that cache ([Configuration](configuration.md#database)).
  `/dbstats` shows the steps held ([Database statistics](#database-statistics)).
- **The heap** gives memory back to the system as soon as it no longer needs it. The executable is built with
  `--disable-delayed-os-memory-return` for that. Without the flag, Linux keeps counting returned memory as
  resident until it needs it, and the heap looks as if it never shrinks after a peak.
- **New objects** get 64 MiB for each core between collections (`-A64m`), where GHC's default is 4. Every collection
  stops every thread, so a smaller area makes a busy store slower: with 128 connections on 4 cores, 8 MiB answered
  about 40% fewer requests a second on Bitcoin and 25% fewer on Bitcoin Cash. It costs memory for each core: 300 to
  500 MB in all in the same test. If memory is short, set for example `GHCRTS=-A8m` in the environment of the store.
  If you build the store some other way, pass `+RTS -A64m --disable-delayed-os-memory-return -RTS` yourself.
- **A quiet store does not collect when idle.** GHC collects the whole heap of a program that has had nothing to
  run for 0.3 s (`-I`). The store wakes more often than that even with no request to answer (the member's turn
  every two seconds, the renewal of the lease of the mirror:
  [concurrency.md](concurrency.md), "What still waits on a clock"), so the idle collection would copy the whole
  heap about once a second. The executable is built with `-I0`, which turns it off: a collection runs when new
  objects fill the allocation area. To bring it back, set `GHCRTS=-I0.3` in the environment of the store. If you
  build the store some other way, pass `+RTS -I0 -RTS` yourself.
- **The store collects three times after its start**, once it has first caught up with its node: that frees what
  the start read and checked, and gives the memory back. Each of the three stops every thread for as long as a
  major collection takes, and `rts.major_gcs` counts them. While the store waits for its node, or takes in the
  blocks that it missed, they have not come yet, and it may hold more memory. The executable is built with
  `-Fd1`, so that GHC gives back half of the room that it keeps at each; if you build the store some other way,
  pass `+RTS -Fd1 -RTS` yourself.
- **A Redis that is gone ends what waits in it.** A Redis that dies closes the connections of the readers of the
  fleet's events and announcements; one whose machine or network vanished is found by TCP keepalive at the
  system's timing (on Linux `net.ipv4.tcp_keepalive_time`, `tcp_keepalive_intvl` and `tcp_keepalive_probes`). The
  store has no time of its own for it.
- **A stop ends in bounded time.** The web server closes the connections that it still serves, streams of events
  included, and the keeper gives the keeping up waiting for Redis for one lease at most (ten seconds by default):
  a frozen Redis delays the stop of a store by a lease, and no more.

## Logs

Logs go to standard error, one line per message, tagged with the component, such as
`[Info#Follower] Best block: ...`. Run as a service of systemd or in a container of Podman, with the output not a
terminal, each line begins with its priority mark for the journal (`<7>` debug, `<6>` Info, `<4>` Warn, `<3>`
Error), which the journal strips and uses: `journalctl -p warning -u haskoin-btc-store` shows the Warn and Error
lines only. A terminal or a file gets the plain line.

| Level | What it is for |
| --- | --- |
| Error | Something wrong with the store or its database. Alert on these |
| Warn | Something unusual that the store dealt with: the link to the node down, the price service not answering, a block taken back, the shared mempool of a fleet started again |
| Info | Milestones: start-up, the link to the node up, each new best block |
| Debug | Everything else, with `--debug`: each transaction, each request |

What the log says about the server itself, without `--debug`:

- **Health.** One line when `/health` changes: `No longer healthy: ` with the texts of the checks that fail, such
  as `The database is 5 blocks behind the best header, at height 900, more than the 3 allowed: ...`, as a
  warning, and `Healthy again`. A store that is still syncing says `Not healthy yet` once, which is not a
  warning. A store that is not ready yet logs each change of its phase.
- **Slow requests.** A warning for a request that took 5 seconds or more to answer, until the last byte was sent,
  with the request and how long it took. A client or proxy that reads slowly can make a request slow too. A
  response cut short ends in `, cut short`. The stream of events is left out.
- **Every request**, with `--access-log`, which is off by default:
  `203.0.113.7 GET /block/best HTTP/1.1: 200 OK, 0.4 ms`. A public server usually has a proxy in front that keeps
  this log better. The address is the first of `X-Forwarded-For` when a proxy sent one, and `unix` for a client
  on a [Unix socket](api.md#unix-sockets) without one.

A store that loses Redis stops, and says so in its last line (`Redis closed its connection to the store`).

Nothing that a client does is an error. A transaction that the node refuses, a request with a bad parameter or for
something unknown, and a client that hangs up are all ordinary on a public server: the first is logged as
information, the others for debugging.
