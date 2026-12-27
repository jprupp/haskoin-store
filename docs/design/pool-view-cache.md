# A view of the pool in each store's memory

How each store keeps a view of the shared pool in its own memory (`Haskoin.Store.Fleet.PoolView`), and why an answer
from it is right.

## Why

Without the view, every request that a member of the fleet answers makes at least one round trip to Valkey:

- a request that reads the pool pins its version there (`pool.pin` of `pool.lua`);
- a request that reads nothing of the pool asks Valkey for the tip when it is done (`answeringWith`);
- `/health` asks Valkey for the shortfall of the pool (`memberShortfall`).

On a benchmark, `GET /address/A/balance` reaches 29,000 answers a second with the round trip, and 75,000 without it.

Most of these requests learn nothing from the trip. Most addresses and most transactions that are asked about are
not in the pool, and the tip moves once per block.

## What a reader sees

A request is answered from a state at least as new as the one that Redis held **one freshness window before it
began**. The window is one second; call it *W*.

- A store whose view is fresh answers without asking Redis.
- A store whose view is not fresh answers with the round trip: it confirms its state in Redis after the request
  began.

No store answers from a state older than that, whatever the network or Redis do. The bound comes from the store's
own monotonic clock, not from a promise that the connection is healthy. See "The staleness bound" below.

This is the price of no round trip. A client that reads two stores within *W* of a change may see the
change on one and not yet on the other.

A client that reads one store twice still sees the fleet move only forward. Some requests of a store still pin
their state in Redis: those made while the view is not fresh, and every replay after a move. So each store keeps a
**mark**: the newest state that a pin taken from Redis has found, as a word and a version. A request uses the view
only if the view has the mark's word and a version at least the mark's. Otherwise it is answered from Redis. The tip
never moves without a new published version, and the version never goes down under one word. So no answer of a
store is older than an answer that it gave before.

`POST /transactions` gives the transaction to the node and does not wait for the pool. A client that reads its
transaction back at once may miss it, for as long as the mirror takes, and for up to *W* more with the view.

## The stream of news

The keeper appends to a stream, `pool:news`, in the same step of Redis as each of these:

| entry | written by | fields |
|---|---|---|
| `w`: a batch of the pool | each batch of `Pool.Write` (`writes`), published or written ahead | `v` (its version), `p` (whether it publishes), `a`, `t`, `s` (below) |
| `p`: a publish without a batch | `discardAhead` | `v` (the version published) |
| `m`: a move of the tip | `advance` of `Pool.Decide`: `emptied`, and the publish of what was written ahead with the move | `v` (the version published), `h` (the new tip), `x` (whether the pool was emptied) |

Only `m` entries carry a tip: only `advance` moves it, and it publishes a version in the same step. A batch that
publishes and `discardAhead` leave the tip where it is.

Every entry also has:

- `n`, its number. It is kept in `pool:news-n`. Each step that appends reads it and writes it plus one: in
  `Pool.Write` it is in the `WATCH` with the tenure and the counter of versions, and in `Pool.Decide` it is a read of
  the same atomic session.
- `e`, the word of the counter of versions (`pool:epoch`). `Pool.Write` reads it in the same `MGET` as the counter;
  it changes only together with the counter, which is watched.

Only the keeper appends, under its tenure, and only in steps that already take its lock of writes or run as one
atomic session. So the numbers have no gaps and no repeats, as long as Redis keeps its data.

The stream keeps about 1,000 entries (`MAXLEN ~ 1000`). A `w` entry may name hundreds of transactions, and a store
that falls 1,000 entries behind reads the pool again whole anyway.

The fields `a`, `t` and `s` are lists of byte strings, each with its length in two bytes:

- `a` is exactly the members that the batch adds to `pool:addrs` (the argument list of its `SADD`);
- `t` is the ids of every transaction that the batch gives a life to;
- `s` is the ids of the transactions whose outputs they spend, as many bytes as an id.

A batch adds to `pool:addrs`, `pool:ids` and `pool:spent` only for a transaction that is new to the pool. One that is
born again, after a death, gets only its life. That is still covered: a transaction that has a life keeps its members
(the clean-up removes a transaction's members only with its life), and one whose life the clean-up removed is new
the next time it comes. The clean-up removes an address from `pool:addrs` only when it has no posting left.

## The view

Each store keeps one immutable value in an `IORef`, replaced whole by a single thread, the *listener*:

```
PoolView
  { word      -- pool:epoch of the version
  , tip       -- the fleet tip published with it
  , version   -- the published version
  , number    -- the number of the last entry of the news applied
  , from      -- the ID of that entry in the stream, where the listener reads on
  , addrs     -- IntSet: hashes of the addresses that may have postings at the version
  , txs       -- IntSet: hashes of the ids that may be in the pool at the version
  , spent     -- IntSet: hashes of the ids whose outputs the pool may spend at the version
  , fetched   -- how many members the sets held after the last whole read
  , shortfall -- the four counts that say whether the pool is short, and `pool:epoch`
  , heard     -- monotonic time at which the reads of Redis whose replies this view applied were sent
  , synced    -- whether the listener has read the pool whole since it last lost the news
  }
```

The sets are **supersets**.

- An address, an id or an output whose hash is not in its set has nothing in the pool at the version.
- One that is in its set may still have nothing there. A collision of hashes, or something that left the pool, only
  costs a read of Redis.

So the sets never need an entry taken out to stay right. Only their size needs it; see "Keeping the sets small".

## The listener

### Start

1. One `MULTI` reads `pool:epoch`, `pool:published`, `fleet:tip`, `pool:news-n` and the ID of the last entry of
   `pool:news`. Call the ID *L*.
2. Then `SSCAN` reads `pool:addrs` whole, `ZSCAN` reads `pool:ids` whole, and `ZSCAN` reads `pool:spent` whole.
   Each piece is a short command, so Redis is never held for long.
3. Then the listener reads `pool:news` from *L*, sent after the scans ended, up to 1,000 entries at a
   time, until a reply is empty. The first entry must have the number that the `MULTI` read plus one.
4. Last, it reads the four counts of the shortfall, with the word that they count under (`pool:epoch`).
   Only then is the view `synced`.

### Then

For as long as the store lives, on a connection of its own, the listener sends in one pipeline:

1. `MGET` of `pool:news-n`, `pool:epoch`, `pool:published`, `fleet:tip` and the four counts of the shortfall;
2. `XREAD BLOCK 250 STREAMS pool:news <last ID>`, with no `COUNT`.

It notes the time *s* at which it sent them. Then, for each entry of the reply, in order:

- If `e` is not the view's word, or `n` is not one more than the last `n`, there is a gap. Go back to Start.
  One word is taken in place of the view's: the first, when the view has none and is at version 0. The counter had
  not counted yet and the pool was empty, so nothing is lost, and the view takes the word.
- `w`: add `a`, `t` and `s` to the sets. If it publishes, take its version.
- `p`: take its version.
- `m`: if `x`, empty the sets. Then take its version and its tip.

After the whole reply, the view is written once, with the shortfall of the `MGET` and `heard` = *s*, but only if two
things hold. If one does not, the listener goes back to Start:

- The last `n` applied is at least the `pool:news-n` that the `MGET` read. If it is lower, the stream lost entries
  that the count says were written (a stream deleted or recreated while the connection stayed up).
- The view after the entry with that number has the word, the version and the tip that the `MGET` read. If not, a
  keeper changed the pool without news, as one of an older release does.

So readers never see a version without every set entry that came before it, and an empty reply renews `heard` only
when the count confirms that nothing was missed.

The shortfall is read in each loop, by the `MGET`, sent at *s* with the `XREAD`. A request that takes it from the
view finds it less than *W* old, as it does the pool: it takes the view only while `now - heard < W`, and `heard` is
*s* (after a Start, a time before the read). That one second is the only bound. The 250 ms of `BLOCK` are not one:

- They bound only how long Redis holds an `XREAD` with no news. The round trips and the work of the listener come on
  top.
- The view of one loop is in use until the next loop's reply is applied. So with no news a shortfall is about
  250 ms old when its view is written, and about 500 ms old when the next replaces it.

The steps that begin a shortfall (a reorganisation, an emptied pool) append their `m` entry in the same step. The
step that ends one (`keeperRestored`, run by the mirror) appends no news: it does not run under the keeper's lock of
writes, and a news count changed outside that lock would abort a batch that watches it.

If the connection fails, or there is a gap, the view is no longer `synced`. The listener logs a warning, waits one
second and goes back to Start.

## How a request uses the view

`sharedW` of `Haskoin.Store.Web` reads the view once, at the start of the request.

If the request is not a replay after a move, the view is `synced`, `now - heard < W`, and the view is not older
than the mark:

- The request is answered at `view.tip` (`withViewAt`; `memberAwaitTip` if the store lacks the block).
- Its `Pin` is made already taken at `(view.word, view.version)`. So every read of the pool that it makes is at that
  version, and `confirm` asks Redis nothing.
- `viewedPool` lays the sets of that same value of the view over the reads of `redisPool`, and answers from them
  what they can, with no read of Redis. The record of `redisPool` is made only when a read goes to Redis. The sets
  are used only with the pin that comes from the same value: a pin taken from Redis may be newer than the sets.
  - `summaries`, `postings`, `addressTxs`, `addressOuts`, `spentOutputs` and `addressTokens`, for an address whose
    hash is not in `addrs`: no postings;
  - `bodies`, for an id in neither `txs` nor `spent`: not in the pool, and no output spent there;
  - `spenders`, for an output whose id is not in `spent`: not spent.

  The other reads (categories, pages of the mempool, prefixes of ids), and the rest of a mixed list, go to Redis at
  the pinned version.

  `postings` is what the read of a wallet asks of the pool for all its addresses at once
  ([xpub-indexing.md](../xpub-indexing.md), "The two reads of Redis"). So a request for the transactions or the
  unspent outputs of addresses that the pool does not touch makes no call to Redis. A request for a key still makes
  one call, for its trees and for which of its addresses the pool touches.

Otherwise, the request takes its state from Redis, and its pin raises the mark.

A replay after a move (`TipMoved`) always goes to Redis. The version of a pin taken from a view may fall below the
floor, because the tip moved three times or the pool was emptied since the view was read. Every read of the pool in
Redis checks the pin, the test of the addresses of a key too, and then gets `gone`. What the view itself answers is
right for its version whatever the floor is, so a request that needs nothing else ends without asking. The replay
must not take the same view again, or it would spend its three tries at once.

`/health` takes the shortfall from the view when the view is fresh. Otherwise it reads it from Redis, once for all
the requests of the moment. A request that comes during a read waits for the next one, and no request waits longer than
two seconds for Redis in all: without an answer by then, it counts the pool as short.

## Why it is right

### One version per request

The pin is taken whole, from one value of the view: the tip and the version that one step of Redis published
together. Each read of Redis is pinned at that version, exactly as a pin taken by `pool.pin` would be.

Each answer from memory is what Redis would give at that version.

1. The listener applied every `w` entry that came before the one that published the version. Entries are applied in
   order of the stream, which is the order of the steps, and with no gap (`n`).
2. Each address that has a posting alive at version *v* got that posting in a batch of version at most *v*. That
   batch put the address in its `a` field, in the same step that wrote the posting. The same holds for `t` with
   `pool:ids`, and for `s` with `pool:spent`.
3. The sets only grow, except at an `m` entry with `x`. After an emptying, nothing that came before it
   is alive at any later version.
4. After a full fetch, the sets hold every member that the three keys had when the `MULTI` ran and kept throughout
   the scan. A member added after the `MULTI` comes with an entry after *L*. A member that the clean-up took away
   during the scan had no posting at any version that can still be read (the floor). And the view's version is at
   least the floor, because the floor is raised only by a publish, which the listener applies first.

So an address with a posting alive at the view's version is in `addrs`. One that is not in it has none, and the
empty answer is the answer at that version. A request that mixes answers from memory with reads of Redis at the
pinned version gets all of its parts at one version.

### The staleness bound

Suppose a request begins at time *t* and finds `now - heard < W`. Let *s* be `heard`: the time at which the listener
sent the `XREAD` whose reply the view applied. Redis made that reply at a time *r* no earlier than *s*. The reply
held every entry appended up to *r*, and the listener applied all of them.

So the view's state is at least as new as Redis's state at time *r*. And *r* ≥ *s* > *t* − *W*.

This depends on nothing but the order in which Redis serves one connection and the store's own monotonic clock. A
silent network, a stuck connection, or a Redis that does not answer only stop `heard` from moving, and after *W*
the store asks Redis per request again.

### Lost or reordered entries

A stream keeps its order. Entries are lost when:

- the stream is trimmed past a slow listener;
- Redis loses its data;
- Redis is restored from an older copy.

Each of these breaks the run of `n`:

- After a trim, the first entry read is further on.
- After a loss, new entries count from one, under a stream ID that is still later in time.
- After a restore from a copy, the numbers go back.

Each sends the listener back to Start. A listener that waits on an ID that Redis no longer has gets the later
entries, and their `n` shows the gap.

The one case it cannot see is one that the stores cannot see without it either: a Redis restored from an older
copy whose numbers happen to follow on ([one-fleet.md](../one-fleet.md), "What is not guaranteed").

### Reconnects

A new connection always goes back to Start. The view is not fresh until the full fetch ends, and requests meanwhile
are answered from Redis.

### Keeper restarts and changes of keeper

A new keeper writes under the same keys, and appends to `pool:news` under its own tenure. It reads `pool:news-n` and
goes on from it. A change of keeper wipes nothing.

- An emptying of the pool (a keeper that does not know the old tip, or a way too long to walk) is an
  `m` entry with `x`.
- A new counter of versions after a Redis that lost its data comes with a new word. The view checks the word of
  every entry, so a pin is never made of a word and a version that do not belong together.

### What else could make the view wrong

Nothing else writes the members of the three keys: only `writes`, for transactions new to the pool, in batches that
publish. The Lua scripts write only `pool:memo`.

The extended keys ask `pool:addrs` in Redis which of their addresses the pool touches (`wallet` of `tree.lua`, or
`touched` of `read.lua` for a tree made in memory), later than the version of the pin. That key has no versions, and
the clean-up takes addresses from it. It holds every address with a posting at the version of the pin only while that
version is at or above the floor. So the script checks the pin in the same step, as every read of the pool does
(`pool.pin`), and a request below the floor gets `gone` rather than an answer without the payment. An address that
came after the version of the pin may be there too: the postings, read at that version, show nothing for it.

### Startup

The view starts not `synced`, so the store answers from Redis until its first full fetch ends.

## Keeping the sets small

The sets grow between two blocks, as `pool:addrs` does. The clean-up after a block trims the keys, not the sets.

So the listener goes back to Start when the sets together hold more than twice what they held after the last full
fetch, plus 10,000. The old view is kept until the new one is `synced`, but nothing renews its `heard` meanwhile: if
the read takes longer than *W*, requests go to Redis until it ends.

At 300,000 transactions in the pool, the three sets take about 30 MB.

## Health

A store whose view is not fresh answers through Redis, so it is not unwell for that. `/health` has no field for it;
the log has a warning each time that the listener loses the news.

## Tests

- `Haskoin.Store.Fleet.PoolViewSpec`: the entries of the news, read back and applied to a view; gaps and other
  words; the freshness and the mark.
- `Haskoin.Store.Fleet.CacheSpec`:
  - a request that takes the view gives the same answer as one that reads Redis, as the pool changes;
  - the calls to Redis of a request for the lists of addresses, with a view and without one, for addresses in the
    pool and not in it;
  - a request that took a view gives the same answer after a payment enters the pool and after the tip moves;
  - a request that took a view finds the payment of a key in the pool until the floor passes its version, and is then
    answered again, with a tree from the cache and with one made in memory.
- `Haskoin.Store.XPub.TreeSpec`: the test of the addresses of a key checks the version of the request, and takes one
  if it has none.
