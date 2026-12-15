# Xpubs: answered at once, from a cache of balances

A wallet asks about one extended public key (xpub) that stands for all of its addresses. The store derives the
addresses of the key and reads the balance of each, which is slow for a large wallet. This page says how a cache
saves most of that work, for whoever runs or changes it. The architecture around it is in
[one-fleet.md](one-fleet.md).

## In short

- **Any store answers at once.** No request waits for a job, for a queue or for another store, and none is refused
  because of its xpub.
- **The cache keeps one thing per xpub:** the balance of each of its addresses at one block. Nothing else about
  the xpub is kept.
- **The pool goes on top for each request.** The transactions and the unspent outputs are read from the database.
- **An entry belongs to one block and never changes.** A new block has new entries of its own; nothing in the
  cache is updated in place.
- **A missing entry is made on the spot** by the store that got the request, and offered to the cache. After a
  new block it is made from the entry of the block before: only the addresses that the block touched are read
  again.

## Words used here

The shared words (store, fleet, the chain, the pool, the tip, xpub, the cache) are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **branch** | One of the two rows of addresses of an xpub: receiving (0) and change (1). The code says chain. |
| **gap**, **scan** | The run of unused addresses that ends a branch, and reading a branch in order up to it. |
| **the chain layer**, **entry** | The balances, as they are in the chain at one block, of the addresses that a scan reads. An entry of the cache is the chain layer of one xpub at one block, kept as one string. |
| **touched** | An address is touched by a block when a transaction of the block pays it or spends a coin of it. Only those addresses have another balance after the block. |
| **priority** | The number by which the cache ranks its entries. The lowest goes first when the cache is full. |
| **level** | A number that the cache keeps, which rises as entries are dropped. It makes an entry that nobody asks for fall behind. |

## What is kept

An entry is a function of the key, the gaps and one block, and of nothing else, so it never changes. It is
written once, under the name of its block: a request that answers from a block reads the entry of that block, and
no later block or transaction of the pool can change what it reads. This is the rule of the database and the
pool: a request sees one state, which stays as it is.

Each entry holds the hash of its block, the two gaps, and, for each branch, the addresses that a scan read, in
order, each with its balance in the chain.

The entries of one xpub are the fields of one Redis hash, `<prefix>xl:ID`, where `ID` is a hash of the key, the
kind of its addresses and the gaps. The field named by a block's hash holds the entry of that block. One more
field, `o`, lists the blocks that have an entry, in the order they were written, each with its height. The cache
keeps the entries of the last two blocks written for each xpub and drops the older ones: two, so that a request
that still answers from the block before the tip finds its entry.

A second field of the same hash holds the **heads** of that block: for each address of the entry, its newest
transactions in the chain at that block, at most two, each as the place (height and position in the block) that
the index of the database gives it. Heads are a function of the key, the gaps and the block, so they are written
once too, under the block's hash and one more byte. Only a request for a page of transactions or of unspent
outputs reads or makes them. They go when their entry goes, and take about 10
bytes for each used address.

Every entry has an expiry of 30 days, set again each time a layer is written, which is the first request for
the xpub after each block. A wallet that is in use is renewed about once a block. The expiry is the mark that tells
Redis that the key may be evicted when memory is short, and no other key of the store has one. The code is
`Haskoin.Store.XPub.Layer`; one Redis script (`XPub/lua/layer.lua`) writes a layer, drops the layers beyond the
last two, and sets the expiry in one step.

## How a request is answered

```mermaid
flowchart TD
  req(["request about an xpub"]) --> get["read its entry in Redis"]
  get --> ok{"is there an entry of the block that this request answers from?"}
  ok -- "yes: a hit" --> over
  ok -- "no: a miss" --> base{"is there an entry of a block shortly<br/>before it, on the same chain?"}
  base -- "yes" --> delta["take that entry and read again only<br/>the addresses that the blocks<br/>between touched"]
  base -- "no" --> scan
  scan["scan the key in the database at that block<br/>(from the addresses of another entry, if there is one)"]
  delta --> put["offer the new entry to the cache"]
  scan --> put
  put --> over["lay the pool over the balances"]
  over --> rest["transactions and unspent outputs: read from the database"]
  rest --> answer(["one answer, of one block"])
```

1. The store reads the entry of the xpub for the block that the request answers from (the fleet tip), and the
   list of blocks that have one.
2. If there is none, the store makes it.
   - **From the entry of an earlier block**, when one of the listed blocks is before the request's block on the
     same chain, at most 16 blocks back. The store knows which addresses each block touched: it reads the block
     once and remembers the answer for the last 16 blocks. It takes the old entry, reads from the database only
     the balances of the addresses that the blocks between touched, and scans again. If a payment used an
     address in the gap, the scan goes on past the old entry and reads the new addresses. The result is the entry
     that a full scan makes, byte for byte.
   - **By a full scan**, otherwise: after a reorganisation, after a long silence, or the first time. An entry of
     another block still has the addresses of the key, the dear part (deriving an address costs about ten times
     what reading its balance does), so the store derives nothing and reads the balances. With no entry at all it
     derives the addresses.
3. The store offers the new entry to the cache, which may keep it or not ("What the cache keeps"). The answer
   neither waits for that decision nor depends on it.
4. For each request, the store lays the pool over the balances: it reads what the pool does at the addresses of
   the entry, in one call, and scans again over the sums, so the gap is counted from the last address used in the
   chain or in the pool. Only where the pool pays into the gap does the scan read past the entry, and those few
   addresses are read from the database. The result is what a scan of the database with the pool on top gives.
5. The transactions and the unspent outputs of the xpub are read from the database, with the pool on top, at the
   used addresses of its balances.
   - **With heads**, when the xpub's entry is in the cache. A page merges the transactions of all the addresses,
     newest first, and the heads say where the newest transaction of each address is: the merge opens an address
     only when it reaches that place, so a page of 50 opens the few addresses that hold the newest transactions.
     The store reads the heads of the request's block from the cache; if they are not there it makes and offers
     them, from the heads of an earlier block (the same walk as for the entry) or, with none, for every used
     address in one pass through the index. The result is the same either way.
   - **The pool is never in the heads.** An address that the pool pays or spends is read without a bound, unless
     the page starts at a transaction in the chain. The same goes for an address that the entry does not have.
   - **Unspent outputs** are read from the database. The heads only tell the merge where to start opening
     addresses: the newest transaction of an address is at or after its newest unspent output.
   - **Without the cache** (`--no-xpub-cache`, or an xpub the cache refused) there are no heads, and a page is
     read in full.

Each new block needs a new entry. The first request for a key after a block makes it from the entry of the block
before: one read of the old entry, a few reads of the database and one write. A wallet that is asked for often is
brought forward once a block, not once a request. A key whose entry cannot be written (an index with no address,
which no known key has) is scanned each time and not cached.

An xpub's own `n_tx` is the sum of the counts of its addresses: the exact count needs the whole history, which
the store does not keep.

## What the cache keeps

Redis decides, by memory. The store sets no count and no priority. A Redis with a `maxmemory` and a `volatile-`
policy (`volatile-lru`, in what the pod and the NixOS module ship) evicts keys that have an expiry when a write
needs room: the entries, and nothing else ([configuration.md](configuration.md#redis-the-fleet)). So the pool
always wins over the cache, and the cache takes all the memory that the pool leaves. Redis chooses which entries
go: with `volatile-lru`, one that was not read or written for the longest time. A read does not renew the expiry:
Redis notes each read of a key by itself, and a hit is one round trip.

- **An entry that went** is made again from the database at the next request. An entry that goes in the middle of
  a request does no harm: every read of the cache is a layer or none, and layers never change.
- **An entry that nobody asked about for 30 days** goes, even when memory is free.
- **A flood of the mempool** can shrink the cache to nothing. Requests then make their entries from the database:
  slower, and right.
- **With no entry left to evict**, a new entry is refused and the store goes on, nothing cached.

`--no-xpub-cache` makes a store read and write none of the entries; its requests are made from the database.

## What it costs Redis

An entry takes about 22 bytes for each address that was never used and 62 for each used one (heads add up to
about 10 more for each used address, when a page has asked for them), plus its key and its field in the hash of the
xpub. A wallet of 100 used addresses with a gap of 32 in each branch has some 164 addresses, and an entry of it
takes about 8 KB. With two entries kept for each xpub, 10,000 such wallets take up to about 160 MB.

Redis ignores size when it chooses: a large wallet, which costs more to make again, goes as any other does once it
is the least recently used.

## What it does not do

- **Many stores may make the same entry at once.** There is no lock, lease or queue. When a block comes and a
  popular wallet is asked for on every store, each store that misses makes the entry and offers it. They make the
  same bytes, and the cache keeps the first, so only the work is repeated.
- **No pre-building.** A key is made when it is asked for, not before.

## Measuring it

`haskoin-store-bench xpub-load` and `xpub-depth` measure it (the header of `bench/Main.hs` says how). The metrics
are `fleet.cache.hits`, `fleet.cache.misses` and `fleet.cache.advanced`
([monitoring.md](monitoring.md#statsd)): requests about a key that the cache answered, requests that it did not,
and, among those, the ones made from the entry of an earlier block.
