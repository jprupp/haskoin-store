# A view of the pool in each store's memory

Status: design, not built yet (branch `store-fast`, 22 Dec 2026). The brief is in Haskoin's
`briefs/store-fast.md`, fix 1.

## Why

Every request that a member of the fleet answers makes at least one round trip to Valkey:

- a request that reads the pool pins its version there (`pool.pin` of `pool.lua`);
- a request that reads nothing of the pool asks Valkey for the tip when it is done (`answeringWith`);
- `/health` asks Valkey for the shortfall of the pool (`memberShortfall`).

Measured on the bench (22 Dec 2026, `loop-store` round 4):

- `GET /address/A/balance` reaches 29k/s. With the round trip taken out it reaches 75k/s,
  and the indexer reaches 81k/s.
- `/health` reaches 25k/s; the indexers reach 96k-115k/s.

Most of these requests learn nothing from the trip. Most addresses and most transactions that are asked about are
not in the pool, and the tip moves once per block.

## What changes for a reader

### The rule today

`docs/one-fleet.md`, "The fleet only moves forward": no request is answered from a state older than the one that
Redis held when it began. Rule (2) there guarantees it by a read of Redis after the request began.

### The rule with a view in memory

A request is answered from a state at least as new as the one that Redis held **one freshness window before it
began**. The window is one second; call it *W*.

- A store whose view is fresh answers without asking Redis.
- A store whose view is not fresh answers as it does today, with the round trip.

No store answers from a state older than that, whatever the network or Redis do. The bound comes from the store's
own monotonic clock, not from a promise that the connection is healthy. See "The staleness bound" below.

This is a weaker rule than today's, and it is the price of no round trip. A client that reads two stores within *W*
of a change may see the change on one and not yet on the other.

A client that reads one store twice still sees the fleet move only forward. Some requests of a store still pin
their state in Redis: those made while the view is not fresh, and every replay after a move. So each store keeps a
**mark**: the newest state that a pin taken from Redis has found, as a word and a version. A request uses the view
only if the view has the mark's word and a version at least the mark's. Otherwise it is answered as today. The tip
never moves without a new published version, and the version never goes down under one word. So no answer of a
store is older than an answer that it gave before.

`POST /transactions` gives the transaction to the node and does not wait for the pool, today or with this design.
A client that reads its transaction back at once may miss it, today for as long as the mirror takes, and with the
view for up to *W* more.

## The stream of news

The keeper appends to a new stream, `pool:news`, in the same step of Redis as each of these:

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
  { word     -- pool:epoch of the version
  , tip      -- the fleet tip published with it
  , version  -- the published version
  , addrs    -- IntSet: 64-bit hashes of the addresses that may have postings at the version
  , txs      -- IntSet: the first 8 bytes of the ids that may be in the pool at the version
  , spentOf  -- IntSet: the first 8 bytes of the ids whose outputs the pool may spend at the version
  , shortfall
  , heard    -- monotonic time at which the reads of Redis whose replies this view applied were sent
  , synced   -- whether the listener has applied a full fetch since its last gap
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
3. Then the listener reads `pool:news` from *L*, sent after the scans ended, until a reply is empty. The first
   entry must have the number that the `MULTI` read plus one.
4. Only then is the view `synced`.

### Then

For as long as the store lives, on a connection of its own, the listener sends in one pipeline:

1. `MGET pool:news-n` and the four counts of the shortfall (`fleetShortfall`);
2. `XREAD BLOCK 250 STREAMS pool:news <last ID>`, with no `COUNT`.

It notes the time *s* at which it sent them. Then, for each entry of the reply, in order:

- If `e` is not the view's word, or `n` is not one more than the last `n`, there is a gap. Go back to Start.
- `w`: add `a`, `t` and `s` to the sets. If it publishes, take its version.
- `p`: take its version.
- `m`: if `x`, empty the sets. Then take its version and its tip.

After the whole reply, the view is written once, with the shortfall of the `MGET` and `heard` = *s*, but only if the
last `n` applied is at least the `pool:news-n` that the `MGET` read. If it is lower, the stream lost entries that the
count says were written (a stream deleted or recreated while the connection stayed up): go back to Start. So readers
never see a version without every set entry that came before it, and an empty reply renews `heard` only when the
count confirms that nothing was missed.

The shortfall is read in each loop, at most 250 ms apart, so its age has the same bound as the pool's. The steps that
change it (`keeperRestored`, run by the mirror) append no news: they do not run under the keeper's lock of writes,
and a news count changed outside that lock would abort a batch that watches it.

If the connection fails, the listener stops renewing `heard` and connects again. Once it is connected, it goes back
to Start.

## How a request uses the view

`sharedW` of `Haskoin.Store.Web` reads the view once, at the start of the request.

If the request is not a replay after a move, the view is `synced`, `now - heard < W`, and the view is not older
than the mark:

- The request is answered at `view.tip`, as today (`withViewAt`; `memberAwaitTip` if the store lacks the block).
- Its `Pin` is made already taken at `(view.word, view.version)`. So every read of the pool that it makes is at that
  version, and `confirm` asks Redis nothing.
- `redisPool` takes the sets of that same value of the view, and answers from them, with no read of Redis. The sets
  are used only with the pin that comes from the same value: a pin taken from Redis may be newer than the sets.
  - `summaries`, `addressTxs`, `addressOuts` and `addressTokens`, for an address whose hash is not in `addrs`: no
    postings;
  - `bodies`, for an id in neither `txs` nor `spentOf`: not in the pool, and no output spent there;
  - `spenders` and `spentOutputs`, for an output whose id is not in `spentOf`: not spent.

  The other reads (categories, pages of the mempool, prefixes of ids), and the rest of a mixed list, go to Redis at
  the pinned version, as today.

Otherwise, the request is answered exactly as today, and its pin raises the mark.

A replay after a move (`TipMoved`) always goes to Redis. A pin taken from a view whose version fell below the floor,
because the tip moved three times or the pool was emptied within *W*, gets `gone`. The replay must not take the same
view again, or it would spend its three tries at once.

`/health` takes the shortfall from the view when the view is fresh. Otherwise it reads it from Redis, as today. Its
`fleet` check also reports the listener (see below).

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
the store asks Redis per request again, as today.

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

The one case it cannot see is the one that the stores cannot see today either: a Redis restored from an older
copy whose numbers happen to follow on (`docs/one-fleet.md`, "What is not guaranteed").

### Reconnects

A new connection always goes back to Start. The view is not fresh until the full fetch ends, and requests meanwhile
are answered as today.

### Keeper restarts and changes of keeper

A new keeper writes under the same keys, and appends to `pool:news` under its own tenure. It reads `pool:news-n` and
goes on from it. A change of keeper wipes nothing.

- An emptying of the pool (the first tip, a keeper that does not know the old tip, or a way too long to walk) is an
  `m` entry with `x`.
- A new counter of versions after a Redis that lost its data comes with a new word. The view checks the word of
  every entry, so a pin is never made of a word and a version that do not belong together.

### What else could make the view wrong

Nothing else writes the members of the three keys: only `writes`, for transactions new to the pool, in batches that
publish. The Lua scripts write only `pool:memo`. If a mechanism that closes the fleet during a rebuild is added, it
needs an entry of its own.

The extended keys read `pool:addrs` without a version today (`Haskoin.Store.XPub.Tree`). With a view, that read may
be up to *W* after the version of the pin, as it may already be after a slow request. It is a superset there too.

### Startup

The view starts not `synced`, so the store answers as today until its first full fetch ends.

## Keeping the sets small

The sets grow between two blocks, as `pool:addrs` does. The clean-up after a block trims the keys, not the sets.

So the listener goes back to Start when a set holds more than twice what it held after the last full fetch,
plus 10,000. The view stays fresh meanwhile: the old one is kept until the new one is `synced`.

At 300,000 transactions in the pool, the three sets take about 30 MB.

## Health

The `fleet` check of `/health` gets a new field, `listening`: whether the view is `synced` and fresh.

- It is never unknown. A store that has not finished its first fetch says `no`.
- A store that is not listening answers through Redis, so it is not unwell for that alone.
- The text says how long ago the view last heard from Redis.

## Tests

- A pure model of the listener (`Haskoin.Store.Fleet.PoolViewSpec`): random runs of entries, with gaps, trims,
  emptyings and new words. In every run, each view that the model makes answers each address, id and output
  as Redis would at the view's version.
- `Haskoin.Store.Fleet.CacheSpec`: requests answered from the view are at a state no older than *W* before they
  began. A request after `POST /transactions` on the same store sees the transaction. A store whose listener is cut
  off answers through Redis.
- The bench: `check.sh` (answers unchanged), and bal1, tx1 and health against the indexers.

## What changes in the other documents

`docs/one-fleet.md`, "The fleet only moves forward", guarantee 2, says that every request confirms the tip in Redis
after it began. With the view, a request confirms it within *W* before it began, and the mark keeps the answers of
one store in order. The section is rewritten with the code.

## Review

Reviewed by a second model (Fable, 22 Dec 2026) against the code. It found the core argument sound and asked for the
mark, the replay rule, the use of the sets only with their own pin, one view per reply, the count check before
`XREAD`, no news from `keeperRestored`, no tip in `w` and `p`, and a shorter stream. All are in the text above.
