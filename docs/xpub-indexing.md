# Xpubs: answered at once, from a tree of balances

A wallet asks about one extended public key (xpub) that stands for all of its addresses, or about many keys and
loose addresses together. The store derives the addresses of a key and reads the balance of each, which is slow
for a large wallet. This page says how a cache and one join save most of that work, for whoever runs or changes
them. The architecture around it is in [one-fleet.md](one-fleet.md). The rows of the database that the join reads
are in [architecture.md](architecture.md#the-number-of-a-transaction).

## In short

- **Any store answers at once.** No request waits for a job, for a queue or for another store, and none is refused
  because of its xpub.
- **The cache keeps one tree per xpub.** The tree holds the balance and the newest transactions of each address of
  the key at a block, in pages, under nodes that hold the sums of what is below them. A new block rewrites only
  the path to what it touched.
- **The cost of a request follows the size of its answer, not the size of the wallet.** A hit costs two reads of
  Redis, whatever the number of keys and addresses, and then one join that reads from the database only what the
  page shown needs.
- **A tree belongs to one block and never changes.** A new block has a new version of its own; every page and
  node is written once, under the name of its own bytes.
- **A missing tree is made on the spot** by the store that got the request, and offered to the cache. After a new
  block it is made from the tree of the block before: only the addresses that the block touched are read again.
- **The pool goes on top for each request.** The mempool is read from Redis at the version of the request.

## Words used here

The shared words (store, fleet, the chain, the pool, the tip, xpub, the cache) are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **branch** | One of the two rows of addresses of an xpub: receiving (0) and change (1). The code says chain. |
| **gap**, **scan** | The run of unused addresses that ends a branch, and reading a branch in order up to it. |
| **cut** | How many addresses of a branch the scan returns: everything up to the first run of `gap` unused ones, that run included. A key with no use has its first 20 receiving addresses and no change address. |
| **tree** | The entry of the cache for one xpub at one block: what the scan finds, cut in pages under nodes. |
| **page** | 64 addresses of one branch in a row, by index, with the balance of each and its head. The last page of a branch stops at the cut. |
| **node** | Up to 64 children, each a page or a node, each with its name and its summary. |
| **summary** | The sums of confirmed balance, unspent outputs, transactions and amount received below a child, the last used index and the newest transaction number. |
| **root** | The top of a tree: the two branches, each with its cut and its top node, and the ranges of the key once they are built. |
| **range** | The transactions of a key whose numbers share all but their last 16 bits: 65,536 numbers in a row. For each range in which the key has a transaction, the tree counts them, sums what they move, and marks the addresses that they touch. |
| **name** | The first 16 bytes of the SHA-256 of the bytes of a page, node or root. It is also the name of its field. |
| **version** | The field named by the hash of a block, which holds the name of the root of the tree at that block. |
| **address list** | The addresses of a branch, in the order of their indices. They follow from the key alone. |
| **number** | How many transactions come before a transaction in the chain. Histories name transactions by number ([architecture.md](architecture.md#the-number-of-a-transaction)). |
| **head** | The two newest entries of an address in the chain: number and amounts. |
| **touched** | An address is touched by a block when a transaction of the block pays it or spends a coin of it. Only those addresses have another balance after the block. |
| **member** | One address of a wallet, with where it comes from (loose, or key, branch and index). |
| **join** | The one stream of the transactions, or of the unspent outputs, of all the members of a wallet, newest first. |

## What is kept

A tree is a function of the key, the gaps and one block, and of nothing else, so it never changes. It is written
once, and a request that answers from a block reads the tree of that block. No later block or transaction of the
pool can change what it reads. This is the rule of the database and the pool: a request sees one state, which
stays as it is.

The trees of one xpub are the fields of one Redis hash, `<prefix>xt<format>:ID`. `ID` is a hash of the key, the
kind of its addresses and the gaps. `format` is a number that changes whenever the bytes of a tree do, so two
releases that share a Redis never read each other's hashes. The fields are of four kinds.

| Field | What it holds |
| --- | --- |
| `a0`, `a1` | The address list of the receiving and of the change branch, 21 bytes an address (the width of an address). A field is only appended to, and a reader takes it up to the cut of its root, so the bytes that a reader takes never change. |
| `n` and a name | A page, a node, a root or a group of ranges, written once with `HSETNX`. A page starts with its balances and heads; a node and a root hold children, each with its name and summary. |
| a block hash | The version: the name of the root at that block. |
| `o` | The versions that are kept, by height. |

A page holds, at a fixed width, the newest number of each address, then the balance of each in the chain and its
head. It holds no address: the address lists have them. A node holds, for each child, its name and its summary,
at a fixed width, so that a script can read them without decoding a page. One level of nodes is enough for
4,096 addresses in a branch, two for 262,144. The shape follows from the cut alone, so every store that builds
the tree of a key at a block builds the same bytes.

The cache keeps the versions of the two highest blocks of each key, so that a request that still answers from the
block before the tip finds its tree. Every hash has an expiry of 30 days, set again at each put, which is the first
request for the xpub after each block. A wallet in use is renewed about once a block. The expiry is the mark that
tells Redis that the key may be evicted when memory is short, and no other key of the store has one. The code is
`Haskoin.Store.XPub.Tree`; one Redis script (`XPub/lua/tree.lua`) puts a tree, drops what no kept version reaches,
and answers the reads.

**Ranges.** A root holds the ranges of the key, or says that they are not built. For each range in which an
address of the key has a transaction, newest first, it counts the distinct transactions; those that Blockchain.info
counts as received and as sent (the result of the key, and the fee for one that takes from the key, which the
history rows carry); those whose fee no row of the key holds (unknown), which make the range count for no
direction; and it sums what the transactions move (net). It marks the indices of the addresses of each branch
that have a transaction in the range, as a bitmap or as gaps between indices, whichever is shorter. The ranges are
cut in groups of 64, counted from the oldest, each a field of its own named by its hash as a page is; the root
holds, for each group, its name, its counts and its net. So a new block changes only the newest group, and a key with a
long history keeps a small root. The ranges of a root at a block count the transactions of that block and of the
blocks before, and nothing after.

A tree is made without its ranges: a first request does not pay for them. The first request that must skip past
the newest transactions of a key reads the whole history of its addresses (entries only, no transaction), counts
the ranges, and writes them in place of the root of its block (command `ranges` of `tree.lua`, which does it only
if the version still names the root that the request read). An advance keeps them: the touched addresses bring
their entries of the new blocks, which go into the newest range or a new one. If a cut that grows brings in an
address with older transactions, which the old ranges did not count, the advance drops the ranges, and a later
request builds them again.

**In each store's memory.** A store keeps the address lists of the keys that it served last, by key, bounded in
bytes, as it keeps the touched addresses of recent blocks (`Haskoin.Store.XPub.Steps`). A list follows from the key
alone, so it is never wrong. A store that has none reads `a0` and `a1` from Redis, which costs far less than
deriving the addresses.

## How a request is answered

```mermaid
flowchart TD
  req(["request about a wallet"]) --> one["read one: the trees at the block of the request"]
  one --> ok{"is there a tree of that block for each key?"}
  ok -- "yes: a hit" --> two
  ok -- "no" --> base{"a tree of a block shortly before, on the same chain?"}
  base -- "yes: advance" --> delta["take its nodes, read again only<br/>the addresses that the blocks touched"]
  base -- "no: miss" --> scan["derive, read the balances and the heads<br/>in the database at that block"]
  delta --> put["offer the new tree to the cache"]
  scan --> put
  put --> two["read two: what the pool does at the members"]
  two --> join["the join: the transactions or the coins, newest first"]
  join --> answer(["one answer, of one block"])
```

### The two reads of Redis

A request takes the fleet tip and pins the pool, as every request does. After that:

1. **Read one**, for all the keys at once, at the block of the request (command `wallet` of `tree.lua`). For each
   key it returns:
   - the totals from the summaries of the root, and the last used index of each branch;
   - the pages with the newest transactions, each with its 64 addresses cut out of `a0` or `a1`. The script goes
     down the tree by the newest number, and stops when the pages it has hold enough addresses newer than
     everything it left out. It also returns that **bound**: the newest number left out;
   - the **members that the pool touches**: the script takes the addresses of each branch up to the cut and asks
     `pool:addrs`, the set of addresses that have any posting, which of them it has. Only those addresses travel.
     The same pass says which loose addresses of the request belong to a key. The set has no versions, and is only
     sure to hold the addresses of a version that can still be read. So this is a read of the pool like any other:
     the script pins the version, or checks the one that the request has, and if it is gone the request is answered
     again from the state of now.
2. **Read two**, for all the members at once, at the pinned version of the pool: what the pool does at each
   loose address and each member that read one returned, and their postings. A request that took the store's view
   of the pool ([design/pool-view-cache.md](design/pool-view-cache.md)) asks only for the addresses that the view says
   the pool may hold, and makes no call if there are none.

The totals of a key are its root sums plus what the pool does at the few addresses of read two. If the pool pays
an address of the last gap of a branch, that address is used for this request and the scan goes on past the cut,
by the rule of the scan: derive, read, until `gap` unused ones in a row. The tree does not change. So a hit costs
at most two round trips, for any number of keys, addresses and loose addresses.

### The join

One function (`withJoin` of `Haskoin.Store.Database.Query.Pooled`) lists the entries of a set of members, newest
first, as a stream of groups. A group is one transaction with the members it touches and what it does at each.
Every endpoint that lists the transactions of addresses or keys uses it, but for a [short list](#short-lists).

- A member from a page brings its head. The join reads its history only when the page asked for goes below it.
- A loose member brings nothing. In a join of several members, its balance record is read: no transaction means no
  more reads, and otherwise one range read at its newest row. The join of one address reads that range alone.
- A member that the pool touches starts with its postings.
- Above the bound of a key the join knows everything. When it reaches the bound, it asks for the next pages of
  that key. This is a rule on data that cannot change.
- An offset is skipped by adding up the counts of whole rows and the amounts of entries, so that no body of a
  skipped transaction is read. Numbers become places and ids once, for the page shown.
- **An offset into the chain of one key** (`/xpub/X/transactions` past the key's transactions in the pool, with
  no start, and no address of the key past its cuts) passes over whole ranges by their counts. From the range
  where it ends, each range is read alone: the row of that range of each address that it marks, by reads of many keys
  at once, split over the cores, with no join; the rest of the offset passes over its numbers, and older
  ranges are read the same way until the limit is reached. So such a request reads no page and no row outside the
  ranges it shows, whatever the size of the key. A root whose ranges are not built has them built by this
  request, from the whole history of the key, which answers it too; it is the only request at an offset that
  joins the whole history.
- **The lists of Blockchain.info** (`/blockchain/multiaddr`, `/blockchain/rawaddr`) of one key, all shown, pass
  over whole ranges of its chain after its transactions in the pool, at an offset or under a filter other than
  all: by the distinct count, or by the received, sent or moved count of a range with no unknown fee. The running
  balance goes back by the net of each range passed over, and the join starts at the top of the range where the
  offset ends. Wallets of several members, and a range with an unknown fee under a direction filter, are read
  through the join.

The same function over unspent outputs is the join of coins. The script goes down only where the sum of coins is
not zero. Coins have no head, but no coin of an address is newer than its newest transaction, which its page holds:
a funded address that the pool pays nothing is bounded by the place of that transaction, and opened only when the
join comes down to it. So a page of coins opens about as many addresses as it shows.

### Short lists

The join opens a read for each address, takes a few rows of each at a time, and compares the addresses again at
every item. That holds little memory for a list of any length, but costs more than the rows themselves when the
list is short. So a short list of several addresses is read **in hand**, by two functions of
`Haskoin.Store.Database.Query.Pooled` that give the same items in the same order: `coinsPast` for the coins and
`refsPast` for the transactions (`coinPagesOf` and `refPagesOf` in pages).

- Each address is read at once, as one range, by the threads that share lists
  ([concurrency.md](concurrency.md#lists-read-on-several-cores)).
- The coins are put in order once, by one number of 8 bytes: what the key of a coin has after its address
  (`coinOrder`). The transactions are put in order by their numbers, and one that touches several addresses
  counts once.
- What the pool does comes first. A coin that the pool spends is left out as its row is read.

A list is short when the rows that it may need, by the counts in the balances, are at most `rowsInHand` for the
whole request: 16,384 rows, which take about 8 MB. A request with a limit needs at most that many rows of each
address. It still goes through the join if that is many more rows than the join would read: a page of a few items
of a key with many addresses opens only a few of them. So does a list with an address whose balance was not read,
and a list of transactions of a key whose older pages were left out.

| Request | How it reads |
| --- | --- |
| `/xpub/X` | The sums of the root and the pool. No address is read. |
| `/xpub/X/balances` | Every page: every address of the scan, the unused ones of the gap too. |
| `/xpub/X/transactions`, `/address/.../transactions` | In hand if short, else the join. |
| `/xpub/X/unspent`, `/address/.../unspent` | In hand if short, else the join of coins. |
| The lists of Blockchain.info, `/blockchain/unspent` | The join, the join of coins. |

### Making a tree

A tree that read one does not find is made by the store that got the request.

- **A hit**: the version of the request's block is there.
- **An advance**, when the cache has a tree of an earlier block of the same chain, at most 16 blocks back. A script
  call returns the nodes of that version: about one byte for each address, no page and no address. The store
  knows which addresses each block touched: it reads the block once and remembers the answer for the last 16
  blocks. If no block touched the key, the new version points to the same root, which is 16 bytes. Otherwise the
  store fetches the pages of the touched addresses, puts in their balances and heads from its own view of the
  database, rebuilds the nodes above them, and puts those. If a payment used an address in the last gap, the cut
  moves: the scan goes on from the old cut, the last page is rebuilt, pages are added, and the put appends the new
  addresses to `a0` or `a1`. On one branch a used address stays used, so in an advance a cut only grows. The
  result is the tree that a full scan makes, byte for byte.
- **A miss**: the store derives the addresses (or takes them from its memory, or from `a0` and `a1`), reads their
  balances and heads, builds the whole tree, and puts it with both address lists. This is what follows a
  reorganisation, a long silence, and the first request.
  - The cores that have nothing to do derive addresses ahead of the scan, 64 indices at a time.
  - One read asks for the balances of both branches. The reads grow with what the scan went through, so a large
    wallet takes a few of them, not one for each gap. What was read past a cut is dropped.
  - The balances of a read, and the heads of the used addresses, are read with up to 32 reads at the drive at once.
  - Several keys that miss are read together, on the cores that are free.

**The put** is one script, which Redis runs alone.

- A put for a block below both kept versions writes nothing and answers yes: a late put never drops the tip.
- It checks that every page and node that the new root needs is there or comes with the put, and that `a0` and `a1`
  reach the cuts with what the put appends. If not (Redis evicted the hash in between), it writes nothing and
  says so. The store then reads the kept versions again and advances from one that is an ancestor within 16
  blocks, and builds the whole tree only when there is none.
- Otherwise it appends to `a0` and `a1` what they lack, writes the nodes and the version, drops the versions past
  the two highest, and deletes every page and node that no kept root reaches. That walk reads the nodes, which is
  a sixty-fourth of the tree, and is skipped when the root is the same.

**No lock.** Every store builds the same bytes from the same key, gaps and block, so the same names. Two stores
that put at once write the same fields. There is no lock, no lease and no queue, and the keeper has no part. A
reader names a block hash and gets a root, and nothing it reaches is ever edited.

**Something gone in the middle of a request.** Read one is one script call, so it sees a whole tree or none. A
later call for more pages may find the version dropped (two newer blocks came) or the hash evicted, and says so.
The store then builds the tree of that key at its own block in memory, from its view and its address list, and the
join goes on from it. This takes a request that outlives two blocks, or an eviction within its few milliseconds.

An xpub's own `n_tx` is the sum of the counts of its addresses: the exact count needs the whole history, which
the store does not keep. The `n_tx` of a wallet of `multiaddr` is the number of transactions returned.

## What the cache keeps

Redis decides, by memory. The store sets no count and no priority. A Redis with a `maxmemory` and a `volatile-`
policy (`volatile-lru`, in what the pod and the NixOS module ship) evicts keys that have an expiry when a write
needs room: the trees, and nothing else ([configuration.md](configuration.md#redis-the-fleet)). So the pool
always wins over the cache, and the cache takes all the memory that the pool leaves. Redis chooses which hash
goes: with `volatile-lru`, one that was not read or written for the longest time. A read does not renew the
expiry: Redis notes each read of a key by itself.

- **A hash that went** is made again from the database at the next request. A hash that goes in the middle of a
  request does no harm ("Something gone in the middle of a request").
- **A hash that nobody asked about for 30 days** goes, even when memory is free.
- **A flood of the mempool** can shrink the cache to nothing. Requests then make their trees from the database:
  slower, and right.
- **With no hash left to evict**, a new tree is refused and the store goes on, nothing cached.

`--no-xpub-cache` makes a store read and write none of the trees: its requests build each tree in memory, from
the database.

## What it costs Redis

An address that was never used takes 21 bytes in its address list and 10 in its page. A used one takes up to
98 in its page: its newest number (8 bytes), its balance (41) and its head (two entries of 24). The nodes add
about a byte for each address. A wallet of 100 used addresses with a gap of 32 in each branch has some 164
addresses, and its tree takes about 14 KB. A new block that touches one address adds about 10 KB for its path,
and the older version keeps only what the newer one does not share. A block that touches none adds 16 bytes.

Redis ignores size when it chooses: a large wallet, which costs more to make again, goes as any other does once it
is the least recently used.

## What it does not do

- **Many stores may make the same tree at once.** There is no lock, lease or queue. When a block comes and a
  popular wallet is asked for on every store, each store that misses makes the tree and offers it. They make the
  same bytes, so only the work is repeated.
- **No pre-building.** A tree is made when it is asked for, not before.
- **No count of a wallet's transactions.** See `n_tx` above.

## Measuring it

`haskoin-store-bench xpub-load`, `xpub-depth`, `xpub-big` and `wallet-join` measure it (the header of
`bench/Main.hs` says how). The metrics are `fleet.cache.hits`, `fleet.cache.misses` and `fleet.cache.advanced`
([monitoring.md](monitoring.md#statsd)): keys that the cache answered, keys that it did not, and, among those, the
ones made from the tree of an earlier block. `wallet-join` shows, for each request, the pages of trees that it
fetched from Redis (`pagesRead` of `Haskoin.Store.XPub.Tree`).
