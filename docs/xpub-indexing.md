# Xpubs: answered from the fleet's cache

How the store answers a question about an extended public key (xpub).
The architecture around it is in [one-fleet.md](one-fleet.md).

## In short

A wallet asks about one key that stands for all of its addresses.
Reading each of them from the database for every request is slow. So
every answer about an xpub comes from one cache that the fleet shares in
Redis (`Haskoin.Store.Fleet.XPub`), never straight from the database.
Each xpub is read from the database once, by one store, in background
threads, and every store answers from that one entry. So two stores
never give two answers. The cost: the first request for an xpub waits,
or is told to come back later.

There is no other cache: none in memory, and none of a store alone.

## Words used here

The shared words (store, fleet, the chain, the pool, the tip, view,
xpub, the cache, entry, decision) are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **branch** | One of the two rows of addresses of an xpub: receiving (0) and change (1). The code says chain. |
| **gap** | The run of unused addresses that ends a branch: its addresses are those up to the last used one, and a gap more. |
| **scan**, **window** | A scan reads a branch in order, up to the gap. What it reads is the window. |
| **lookahead** | A gap's worth of unused addresses after the window of each branch, kept in the entry too. |
| **the chain's layer** | The part of an entry that comes from the chain, as it is at one block. |
| **the pool's layer** | What the pool does at the addresses of an entry. It is not kept in the entry: each read makes it from the pool, at the version of the pool that the request took. |
| **the cache's tip** | The block that the chain's layer of every entry is at. |
| **version** | A number on an entry, new at every change to it. |
| **marked** | Said of an entry that a move of the tip is writing. |
| **hit**, **miss** | A read that the cache answers, and one that it cannot. |
| **build**, **job** | A build reads an xpub from the database and writes its entry. A job is one build, waiting or running. |
| **the indexer** | The background threads of a store that run the builds. |
| **the door** | The code between a request and the cache. |
| **lock**, **holder** | The lock is a key in Redis that says which store builds an entry, and when it expects to be done. That store is the holder. The code also says dibs. |
| **evict** | To delete an entry because the cache is full. |

## An entry

An entry has, for the addresses that a scan of the key reads:

- **the chain's layer**: balances, transactions and unspent outputs at
  the cache's tip, which is the fleet tip;
- **lookahead**: derived and indexed when the entry is built. So a read
  finds a payment in the pool to the next address of a wallet at once;
- **its addresses as a set** (`e:ID:aset`), beside the hash that holds
  the path and the chain's balance of each (`e:ID:addrs`), written in the
  same step. The two hold the same addresses: the history test of
  `CacheSpec` checks it after every step.

The pool's layer is read, not kept. Each read of the entry finds the
addresses of the entry that the pool touches with one intersection of its
set with the set of the addresses of the pool (`SINTER` with
`pool:addrs`), which goes through the smaller of the two, and reads the
postings of those at the version of the pool that the request took
([fleet-mempool.md](fleet-mempool.md), "Reading"); the store makes the
sums and lists in Haskell (`pooledAddresses` and `listed` of
`Haskoin.Store.Fleet.XPub`). The set costs 47 to 51 bytes for each
address of an entry, against about 670 for the rest of the entry and the
set of the entries of the address (`fx:of:`), measured with
`haskoin-store-bench xpub-page`. The intersection takes 0.04 ms for a key
of 100 addresses and 0.45 ms for one of 10,000 on the bench of the pool,
where asking the pool about each address took 0.13 and 4.5 ms. In 2.2.0
the pool's layer was kept in each entry: every write of the pool edited
every entry that had one of its addresses, and a move of a full block
with a cached key at every address took 2.7 seconds.

For example, with a gap of 32 (the default of `--xpub-gap`), a wallet
has used receiving addresses 0 to 2. The window is 0 to 34, and the
lookahead is 35 to 66. A payment to address 10 arrives in the pool. The
window is now 0 to 42. The entry has all of it, and goes on answering.

## Exact reads

**A read answers only where the cache is.** The request's tip, the fleet
tip and the cache's tip must be the same block. And the scan must need
no address that the entry lacks.

**A request reads one version of each entry.** Every change to an entry
gives it a new version. If one changes, the request is answered again. A
list read with other numbers of addresses than the request read first
answers `moved`, since only a build adds addresses, and the request is
answered again from the cache.

**An entry need not be older than the request's pool.** An entry holds
the chain at the fleet tip and nothing of the pool, and a read checks
that the tip is the request's block. What changes an entry between two
blocks is a build, which adds addresses, read from the chain at that
block. A request that reads at version V of the pool an entry built after
V gets what the chain at its block and the pool at V give: the scan runs
with the pool at V, and the entry has every address that it reads, or
the read misses. So a read does not refuse an entry changed after V, and
a request is not answered again for it.

## The tip move

The keeper, the one store that moves the fleet tip
([keeper.md](keeper.md)), brings the cache along:

1. It writes the cache's part first, in pieces (`cacheBegin`, then
   `cachePieces`). Each piece marks the entries that it touches.
2. One step moves the fleet tip and the cache's tip, and publishes the
   pool (`fleetCommitTelling`, the decision `advance`). It gives every
   marked entry a new version and clears the marks. The pool's part was
   written ahead of the readers, and the version published takes out
   what the blocks confirmed or made invalid
   ([fleet-mempool.md](fleet-mempool.md), "In one step").

**No request sees half a move.** A read of a marked entry waits up to
two seconds for the end of the move, and a build waits up to five while a
move is under way. Then the request is answered again. Each store that
ends a move says so on the channel
`fleet:cleared` of Redis, and what waits looks again when it hears it.

**A move that goes quiet is aborted.** The store says every two seconds
that it is at its move (`cacheBeat`). A move whose store said nothing
for ten seconds is aborted by whoever finds it.

**New blocks go in address by address.** They are read from the store's
view of its database at the new tip (`tipMoves`).

**A reorganisation empties the cache**, in the step of the move: what
the abandoned blocks did at its addresses is not read. A restart of the
pool empties it too ("When nobody can say what the blocks did" of
[fleet-mempool.md](fleet-mempool.md#when-nobody-can-say-what-the-blocks-did)).
Entries are built again on demand.

**Nothing has to catch up.** This upkeep is atomic with the tip, the pool
is read at the version published with it, and both are exact by
construction. So there is nothing to check afterwards. It
cannot share a rule with anything that works from events.

## The indexer

`Haskoin.Store.XPub.Indexer` runs the builds in threads of its own,
one per core (`defaultSettings`, a constant). So no request thread
reads an xpub.

Jobs wait in one queue, first in, first out, with no key in it twice. A
request for a key already queued joins its job.

Before it queues a job, the store estimates when the job would be done:
its place in the queue, over the threads, times the median time of
recent jobs. With 40 jobs ahead, 8 threads and a median of 2 s, that is
(40 ÷ 8 + 1) × 2 s = 12 s. The estimate is rough, since the size of an
xpub is unknown until it is read. It only has to tell soon from later.

A job that runs knows more. As soon as it has read the balances of the
addresses that it has to read, it tells its size: what it costs to read
them (`indexCost`), counted from the transactions and unspent outputs in
those balances. The indexer keeps the size while the job runs and forgets
it when the job ends, however it ends. From the jobs that told their size
it learns a rate, the median time per thousand units of the latest 31.
Before any job has told, it takes 100 microseconds a transaction. A
request that joins a running job is told what is left of it, by one rule.
The job is expected to take `total` in all: its size times the rate, or
the median if it told no size. With `e` the time it has run:

- while `e` is less than `total`, `total - e` is left;
- past `total`, the job is expected to need as long again as it has
  overrun, and never less than the median: `max(median, e - total)`.

So the estimate of a job that proves larger than it said grows only with
the overrun. A job expected in 2 s that has run 32 s has 30 s left: a
request that may wait 10 s is refused at once and told to come back in
30 s. An estimate held at the median would have it wait the whole 10 s and
come back in 1 s, again and again, for as long as the build took. Telling
a size puts the new estimate in the lock once; it sets no timer.

A job is refused at once, and nothing is taken, when the estimate is
past the horizon (30 s) or the queue is full (1,000 jobs).

**Nothing wakes while nothing is due.** A request that waits sets no
timer. One thread, the sweeper, refuses those whose wait is up: it
sleeps until the earliest deadline, and not at all while no request
waits. A request whose deadline comes before all the others wakes it
(`Haskoin.Store.Alarm`). The locks of the jobs that the store holds are
renewed every ten seconds, by a thread that sleeps only while the store
holds one.

## The door

`Haskoin.Store.XPub.Service` is the door. `xpubQuery` in the web server
puts it in front of the queries.

| Case | What happens |
| --- | --- |
| A hit | The cache answers. The other reads of the request use the same version of the entry. If it changed or is gone, the request is answered again, up to three times, and then gets 503. |
| A miss | The door asks the indexer. One store of the fleet builds the entry: the store that queues the job takes the lock, which carries the estimate of when it will be done, by the clock of Redis (`Haskoin.Store.XPub.Lock`). |
| The job is expected later than the wait (10 s) | The request is refused at once with 429, and the same `Retry-After` on every store. This includes a job that has run past its estimate by more than the wait: it is expected to need as long again as the overrun, and the request is told so. |
| The job is expected sooner | The request waits until the build is announced (`fleet:built`). It gets 429 if the wait runs out. |
| The holder dies | Its lock expires within 30 s. The next store that asks takes the lock and builds. |
| The wallet would take more than `--redis-max-xpub-mb` | The build writes nothing, and the request gets 400 with a message naming the setting ("How much memory", below). A request that waited on another store's build asks again when the lock goes, and builds itself, with the same answer. The refusal is remembered: later requests get the same 400 at once, with no build. |
| A request says `nocache` | The parameter is ignored. An entry is never stale, so there is nothing to read again. |

**The scan runs in Redis.** Each read of an entry first runs the scan
of the key over the addresses that the entry has, to see that the entry
still has exactly the addresses that the scan reads: a payment in the
pool may have moved the end of the scan. The script of the cache does
this next to the addresses, in one place for both reads of an entry
(modes `bals` and `page` of `xpub.lua`), and answers with the numbers of addresses,
whether the lookahead runs low, and whether an address that the scan
reads has a transaction. With no transaction, the store checks whether
the key was used with another kind of address (`checkDerive`).

- **A page** of the transactions or unspent outputs of a key needs no
  more (`cachedOutline`). For a key of 5,000 used addresses that is about
  50 bytes in place of 541 KB, and a page takes about 5 ms in place of 30.
  The page itself is one more call, or two when the pool touches an
  address of the key: the store works out from the postings how much of
  the page the pool fills and which outputs of the chain it spends, and
  asks for the chain past that (`listed`). Both calls read the state that
  the request took, and a build between them makes the second answer
  `moved` (`XPubPageSpec`, "a page read in two calls").
- **The balance endpoints** and the Blockchain.info API also get the
  balances of the addresses that the scan reads (`cachedEntry`).

**The one assumption.** The script tells whether an address is used
without decoding its balance: an address is used if the entry keeps a
balance for it, or if the pool has a transaction at it. The indexer
keeps a balance only when it is not null. So this is the same as asking
whether the balance, pool included, is null, as long as **a balance
that is not null has at least one transaction**, in the chain and in
the pool. Both are built that way: a transaction is what changes a
balance. `CacheSpec` checks it on every balance that it reads from real
stores. The same rule spares the pool: the script asks the pool only
about the addresses with no balance kept. `XPubPageSpec` holds the
script to the scan as Haskell ran it (`window`, kept in the tests), in a
Valkey, over entries and pools at the edges of the scan (gaps of none,
one and two, a used address one short of the gap and one past it, an
address missing, a transaction of the pool that makes an address used,
and one withdrawn) and over random ones.

**Every store makes the same decision**, from the one estimate in the
lock.

**What is announced.** Only a build that put its entry in the cache. A
build that was abandoned fails its job. A store counts announcements
only for the keys that its requests wait for, and forgets a key when the
last of those requests is done. A reconnection to Redis wakes nobody: a
build announced while the connection was down is found when the wait
runs out.

**The cache cannot be turned off.** Its bound of memory is all that is set.

## What the cache keeps

**Eviction.** Past 10,000 entries (`maxCachedXPubs`), or past
`--redis-max-xpub-mb` of memory, the cache evicts by the
GreedyDual rule: by what an entry would cost to build again, and by how
recently it was used. It runs after each build. It deletes each entry
before it writes the new level: a Redis at its `maxmemory` refuses a
script whose first write needs memory, and carries out one that deleted
first, so an eviction frees memory even then, a moment after it, as
Valkey frees large values in a thread of its own (`FullSpec`).

**How much memory.** The cache is bounded twice: by its number of
entries (10,000, fixed) and by the memory of Redis that they
take between them (`--redis-max-xpub-mb`, 2,048 MB). The count alone was
no bound on memory: one wallet of a hundred thousand addresses is one
entry, and 10,000 large wallets took more memory than a server has. A
Redis that fills up stops the whole fleet until a person makes room
([fleet-mempool.md](fleet-mempool.md), "Weak points").

The memory of an entry is estimated, never measured: Redis has no cheap
way to say what a group of keys takes, and `MEMORY USAGE` on every key of
an entry would be a scan. Each build writes its estimate in the entry
(`size` in `e:ID:meta`) and adds it to the count of the cache
(`fx:bytes`), in the same decision as the rows that it writes. A move of
the tip adds what it writes into an entry the same way. A drop or an
eviction takes the entry's size off. So the count is always the sum of the
sizes of the entries: `CacheBytesSpec` checks it after random histories
of builds, moves, drops and evictions, 100 in the model of Redis and 10
in a Valkey.

The estimate (`entryBytes` of `Haskoin.Store.Fleet.XPub.Decide`) comes
from what `MEMORY USAGE` said of the keys of entries of five shapes, times
1.5 for what Redis takes beside its keys (its `used_memory` grew by 1.3
to 1.6 times the sum of the keys):

| For each | Bytes in the estimate | Measured, keys alone | What |
| --- | --- | --- | --- |
| address, used or not | 450 | 300 | its row of `e:ID:addrs` (60 to 90), its member of `e:ID:aset` (50), the set `fx:of:` of the address (110), and that set's member of the index of the area (50) |
| transaction, at each address of the entry that it touches | 165 | 10 to 110 | its member of `e:ID:txs` |
| unspent output | 390 | 260 | its member of `e:ID:outs` (120) and its row of `e:ID:oval` (140) |
| entry | 1,000 | about 700 | the keys of the entry themselves |

The addresses are the used ones and, in each of the two branches, a gap
after the last used one and a lookahead of a gap more: with `--xpub-gap`
32, 128 more than the used ones.

| Wallet | One entry |
| --- | --- |
| Unused | 60 KB |
| 50 used addresses, 200 transactions, 20 unspent outputs | 120 KB |
| 5,000, 50,000 and 2,000 | 11 MB |
| 100,000, 1,000,000 and 50,000 | 230 MB |

The estimate errs above, never below, as a bound should. For the five
shapes it is 1.8 to 2.2 times what `MEMORY USAGE` says of the keys that
the build made or grew, and `CacheBytesSpec` holds it between 1.5 and 2.5
times. It is above for three reasons: a transaction that pays several
addresses of a wallet is counted at each of them; a move of the tip adds
what a block writes into an entry, and takes nothing off for what it
spends, so an entry only grows until it is built again or dropped; and the
set of the entries of an address is counted in each entry that has the
address. It was not measured on entries larger than 228 addresses and
1,000 outputs.

**An entry larger than the whole cache** is not cached. A build reads the
whole key before it writes, so it knows the estimate first: a new entry
over `--redis-max-xpub-mb` is not written at all, and an entry that a
build would grow past it is dropped. The request is answered 400, as a
request past another limit of the server, with `user-error` and a message
that says that this server does not serve the xpub and names the setting
(`Unservable` and `Unserved` of `Haskoin.Store.XPub.Indexer`), on the
native routes and the Blockchain.info ones alike. It is not 503, which
says to ask again: asking again gets the same answer for as long as the
setting stays. The store logs a warning, once for each build refused. No
eviction could make room for it, and evicting every other entry for one
wallet would empty the cache for everyone. At the default of 2,048 MB that
is a wallet of millions of addresses. `nocache` does not help: the
database never answers a query about an xpub.

**The refusal is remembered.** A build reads the whole wallet from the
database before it knows that it is too large. Without a record, each
request for the wallet would do that again, in a worker of the indexer. So a
refused build writes the size that it found, the estimate that it
compared with the setting, in one hash of the cache, `fx:refused`, under
the id of the xpub (`refuse` of `Haskoin.Store.Fleet.XPub.Decide`). The id
is a hash of the key and of the kind of its addresses, as for an entry.

1. A read that misses the xpub gets the size from the same script, in the
   same call (`xpub.lua`, modes `bals` and `page`). A hit reads nothing
   more; a miss reads one field more.
2. If the size is over this store's own `--redis-max-xpub-mb`, the
   request gets the same 400 at once, and no job is queued. The store
   logs it only at the level of debug, so a client that asks again and
   again fills no log.
3. If the size is under it, because the setting was raised or another
   store of the fleet has a larger one, the request asks the indexer as
   if nothing were recorded. Each store decides by its own setting, from
   the one record.

A wallet only grows, so the record does not go stale, and has no expiry.
It goes:

- with a build that adds addresses to the xpub's entry;
- with `DELETE /xpub/:xpub`, which drops the entry and the record;
- with the whole cache: `fx:refused` is a key of the cache's area, so
  every emptying of the cache deletes it (a reorganisation, a restart of
  the pool, the emptying of a cache written by 2.2.0).

A new refusal writes the new size over the old one. The record keeps
5,000 xpubs at most (`mostRefused`), some 100 bytes each, which the count
of bytes of the cache leaves out. Past that a new refusal is not recorded,
and its xpub is built and refused at each request. A refusal reads the
names of the hash to count them, which is cheap only because refusals
are rare. The tests are `CacheBytesSpec`, in the model of
Redis and in a Valkey.

**A cache written by 2.2.0** has entries without a size. A store of
this version empties it once, as it starts, if it finds entries and no
count (`sized`); they are built again on demand, each with its size. A
fleet that runs both versions at once undercounts the entries that the
stores of 2.2.0 build until they are stopped.

**Extending the lookahead.** When payments use up more than half of the
lookahead, the indexer is asked to extend it. Reads go on answering
meanwhile. A read that needs an address the entry lacks is a miss.

**With an empty Redis**, as at the first start of a fleet, entries are
built as requests ask for them. The first requests wait or get 429.

## What could be simpler

- **One copy of the addresses of an entry.** The set alone could keep them, and a hash for each address
  (`fx:of:`) its path and chain balance for each entry, in place of the hash of the entry: a read would ask one
  hash for each address. Not done yet.
