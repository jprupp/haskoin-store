# Xpubs: answered at once, from a cache of balances

How the store answers a question about an extended public key (xpub).
The architecture around it is in [one-fleet.md](one-fleet.md).

## In short

A wallet asks about one key that stands for all of its addresses. The
store derives the addresses of the key and reads the balance of each. That
is slow for a large wallet, and a cache saves most of it.

- **Any store answers at once.** No request waits for a job, for a queue or
  for another store. A request is never refused because of its xpub.
- **The cache keeps one thing per xpub:** the balance of each of its
  addresses at one block. Nothing else about the xpub is kept.
- **The pool goes on top for each request.** The transactions and the unspent
  outputs are read from the database.
- **An entry belongs to one block and never changes.** A new block has new
  entries of its own; nothing in the cache is updated in place.
- **A missing entry is made on the spot** by the store that got the
  request, and offered to the cache. After a new block it is made from the
  entry of the block before: only the addresses that the block touched are
  read again.

## Words used here

The shared words (store, fleet, the chain, the pool, the tip, xpub, the
cache) are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **branch** | One of the two rows of addresses of an xpub: receiving (0) and change (1). The code says chain. |
| **gap**, **scan** | The run of unused addresses that ends a branch, and reading a branch in order up to it. |
| **the chain layer**, **entry** | The balances, as they are in the chain at one block, of the addresses that a scan reads. An entry of the cache is the chain layer of one xpub at one block, kept as one field of a Redis hash. |
| **touched** | An address is touched by a block when a transaction of the block pays it or spends a coin of it. Only those addresses have another balance after the block. |
| **priority** | The number by which the cache ranks its entries. The lowest goes first when the cache is full. |
| **level** | A number that the cache keeps, which rises as entries are dropped. It is what makes an entry that nobody asks for fall behind. |

## What is kept

An entry is a function of the key, the gaps and one block, and of nothing
else. So it never changes. It is written once, under the name of its
block, and is never written again: a request that answers from a block
reads the entry of that block, and no later block or transaction of the
pool can change what it reads. This is the same rule as for the database
and the pool: a request sees one state, which stays as it is.

Each entry holds the hash of its block, the two gaps, and, for each branch,
the addresses that a scan read, in order, each with its balance in the
chain.

The entries of one xpub are the fields of one Redis hash, `<prefix>xl:ID`,
where `ID` is a hash of the key, the kind of its addresses and the gaps.
The field named by a block's hash holds the entry of that block. One more
field, `o`, lists the blocks that have an entry, in the order they were
written, each with its height. The cache keeps the entries of the last two
blocks written for each xpub and drops the older ones: two, so that a
request that still answers from the block before the tip finds its entry.

Beside the entry of a block, a second field of the same hash holds the
**heads** of that block: for each address of the entry, its newest
transactions in the chain at that block, at most two, each as the index of
the database has it (its place in the block chain and its hash). Heads are
a function of the key, the gaps and the block, like the entry, so they are
written once too. They are named by the block's hash and one more byte.
Only a request for a page of transactions or of unspent outputs reads or
makes them; a request for balances does not touch them. They go when their
entry goes (trimmed, evicted or deleted). Nothing in RocksDB changed for
them: they are read from the index of the transactions of each address
that the store always had.

Three more keys rank the xpubs: `xli` (a sorted set of the xpubs by
priority), `xlc` (the number of addresses of each) and `xll` (the level).

The code is `Haskoin.Store.XPub.Layer`; one Redis script (`XPub/lua/layer.lua`)
changes the keys in one step.

## How a request is answered

```mermaid
flowchart TD
  req(["request about an xpub"]) --> get["read its entry in Redis"]
  get --> ok{"is there an entry of the block that this request answers from?"}
  ok -- "yes: a hit" --> over
  ok -- "no: a miss" --> base{"is there an entry of a block shortly before it, on the same chain?"}
  base -- "yes" --> delta["take that entry and read again only<br/>the addresses that the blocks between touched"]
  base -- "no" --> scan["scan the key in the database at that block<br/>(from the addresses of another entry, if there is one)"]
  delta --> put["offer the new entry to the cache"]
  scan --> put
  put --> over["lay the pool over the balances"]
  over --> rest["transactions and unspent outputs: read from the database"]
  rest --> answer(["one answer, of one block"])
```

1. The store reads the entry of the xpub for the block that the request
   answers from (the fleet tip), and the list of blocks that have one.
2. If there is none, the store makes it.
   - **From the entry of an earlier block**, when one of the listed blocks
     is before the request's block on the same chain, at most 16 blocks
     back. The store knows which addresses each block touched: it reads
     the block once and remembers the answer for the last 16 blocks. It
     takes the old entry, reads from the database only the balances of
     the addresses that the blocks between touched, and scans again. If
     a payment used an address in the gap, the scan goes on past the old
     entry and reads the new addresses. The result is the entry that a
     full scan makes, byte for byte.
   - **By a full scan**, otherwise: after a restart of the chain of blocks
     (a reorganisation), after a long silence, or the first time. An
     entry of another block still has the addresses of the key, which are
     the dear part (deriving an address costs about ten times what reading
     its balance does), so the store derives nothing and reads the
     balances. With no entry at all it derives the addresses.
3. The store offers the new entry to the cache, which may keep it or not
   ("What the cache keeps"). The answer does not wait for that decision
   and does not depend on it.
4. For each request, the store lays the pool over the balances: it reads
   what the pool does at the addresses of the entry, in one call, and scans
   again over the sums. So the gap is counted from the last address used in
   the chain or in the pool. Only where the pool pays into the gap does the
   scan read past the entry, and those few addresses are read from the
   database. The result is what a scan of the database with the pool on top
   gives, address for address.
5. The transactions and the unspent outputs of the xpub are read from the
   database, with the pool on top, at the used addresses of its balances.
   - **With heads**, when the xpub's entry is in the cache. A page merges
     the transactions of all the addresses, newest first, and the heads
     say where the newest transaction of each address is: the merge does
     not open an address until it reaches that place, so a page of 50
     opens the few addresses that hold the newest transactions and not all
     of them. An address with no more than two transactions is not opened
     at all. The store reads the heads of the request's block from the
     cache; if they are not there it makes them and offers them. It makes
     them from the heads of an earlier block (the same walk as for the
     entry), reading the index again only for the addresses that the
     blocks between touched, or, with none to start from, for every used
     address, in one pass through the index. The result is the same
     either way.
   - **The pool is never in the heads.** An address that the pool pays or
     spends is read without a bound, as before, unless the page starts at
     a transaction in the chain. The same goes for an address that the
     entry does not have.
   - **Unspent outputs** are still read from the database. The heads only
     tell the merge where to start opening addresses: the newest
     transaction of an address is at or after its newest unspent output.
   - **Without the cache** (`--redis-max-xpubs 0`, or an xpub the cache
     refused) there are no heads, and a page is read as it always was.
   - The counts of a page (`accurate-ntx`, `accurate-filtered-ntx`) are
     worked out as before; heads change only which indexes a page opens.

Each new block needs a new entry, since an entry is of one block. The
first request for a key after a block makes it from the entry of the
block before, which costs one read of the old entry, a few reads of the
database and one write. So a wallet that is asked for often is brought
forward once a block, not once a request, and its balances are not read
again in full.

A key whose entry cannot be written (an index with no address, which no
known key has) is scanned each time and not cached.

An xpub's own `n_tx` is the sum of the counts of its addresses: the exact
count needs the whole history, which the store does not keep. With
`--accurate-ntx` the request reads the transaction references of the
xpub's addresses and counts the distinct ones, on each request.

## What the cache keeps

The setting is `--redis-max-xpubs` (`REDIS_MAX_XPUBS`): the most xpubs,
10,000 by default, each with its entries of the last two blocks written.
With 0 the cache keeps none, and every request makes its entry. There is
no least size, no limit in bytes and no expiry.

**Priority** of an entry is the level plus its number of addresses (what
the entry costs to make again). It is set when the entry is put and again
each time a request uses it.

- **A cache with room** takes every entry offered.
- **A full cache** drops the entry of the lowest priority to make room, and
  raises the level to that priority. It refuses the newcomer only when every
  entry there has a strictly higher priority.
- **An entry that is not used** keeps the priority it had, while the level
  rises with each drop. So it falls behind, and it goes in the end, large as
  it may be. An entry that is used is as fresh as a new one.

So large and recently used entries stay, and small entries that nobody asks
for again go first.

`DELETE /xpub/:xpub` takes the entries of the key out. The next request makes
it again.

## What it costs Redis

An entry takes about 22 bytes for each address that was never used and 62
for each used one (heads add up to about 80 more for each used address,
since each of its two transactions is kept with its 32-byte hash, when a
page has asked for them), plus its keys: its field in the hash of the xpub and
the xpub's place in the three keys that rank them. A wallet of 100 used
addresses with a gap of 32 in each branch has some 164 addresses, and an
entry of it takes about 8 KB. With two entries kept for each xpub, a cache
of 10,000 such wallets takes up to about 160 MB.

The limit is a count, not a size, so a few very large wallets take more.
When Redis is at its `maxmemory`, the write of an entry fails and the store
goes on: the request is answered, and nothing is cached.

## What is not done

- **Nothing stops many stores from making the same entry at once.** There is
  no lock, lease or queue. When a block comes and a popular wallet is
  asked for on every store, each store that misses makes the entry and
  offers it. They make the same bytes, and the cache takes the first and
  leaves it, so the result is right; the work is done more than once.
  The price is some work of the database and Redis, and it is the choice
  that keeps the design this small.
- **No store waits for another**, and none is told that another has the job.
- **No pre-building.** A key is made when it is asked for, and not before.

## Measuring it

The metrics are `fleet.cache.hits`, `fleet.cache.misses` and
`fleet.cache.advanced` (README, "Metrics"): requests about a key that the
cache answered, requests that it did not, which the store made on the spot,
and, among those, the ones made from the entry of an earlier block.

## Settings that are gone

Earlier versions had a background indexer, a queue and a wait for the xpub
that a request asked for, set by `XPUB_WORKERS`, `XPUB_WAIT`,
`XPUB_HORIZON` and `XPUB_QUEUE`. They are still accepted, so that a unit
file that sets them goes on working. They do nothing, and the store says
so once in its log at start.
