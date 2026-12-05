# What must never happen, and what holds it

For each part of the store that holds a rule of its own, this page says
what must never happen there, and what holds it: a type
that cannot hold the bad value, a property that the tests sample, both,
or neither. It also says how to measure which lines the tests run.

## In short

- Nothing is proved by a tool any more. Liquid Haskell was taken out of
  the store: it cost more than it gave. Each statement that it proved is
  now held by a **type** (by construction), or stated as a **property**
  of QuickCheck that the test suite samples, or both.
- Most rules of the fleet are **sampled**, **checked** in small worlds or
  **tested**: against a real Redis, against the old Lua scripts, and
  against real nodes.
- A few things are held by **neither**, or by a type that no test
  strains: the sums that the merge operators make in C, the sums of a
  page that the store reads from several places, and the bound of the
  queue between the link to the node and the mirror.
- `scripts/coverage.sh` measures which lines the tests run.

## Words used here

| Word | What it means here |
| --- | --- |
| **invariant** | Something that must be true of a part of the store at every moment, such as "no count is below zero". |
| **type** | The invariant is held by the types: the bad value cannot be written, or the one function that everything goes through leaves no other way. "By construction" in the words of [README.md](README.md). |
| **property** | A statement about public functions that QuickCheck tries on a hundred random cases at each run of the tests, "sampled" in the words of [README.md](README.md). |
| **by reading** | Nothing but a person reading the code says it. It is the weakest, and named so that it is not taken for more. |
| **coverage** | The share of the expressions of a module that the tests run at least once. |
| **a view** | A RocksDB snapshot of the database at one block ([one-fleet.md](one-fleet.md)). |
| **doomed** | A view that was let go while a request read it: the last of its readers releases it. |
| **wrap around** | What a number of fixed width does when it is given more than it holds: it keeps its low bits. 2^32 in 32 bits is 0. |

## How to measure the tests

```sh
scripts/coverage.sh            # build, run every test, report
scripts/coverage.sh --report   # report again from the last run
```

It builds the store with coverage in a work folder of its own,
`.stack-work-cov`, runs the tests in six processes, each with a file of
counts of its own, adds the counts, and prints the share of each module.
The report for each line is in `.stack-work-cov/coverage/html`. It runs
under a memory cap of 8 GB, and takes about 45 minutes, since every test
against a node runs.

## The map

| Invariant | Held by | Where |
| --- | --- | --- |
| **The web server** | | |
| A limit or an offset wraps around when it is made a number of 32 bits | type | `Web.Paging`: no conversion that keeps the low bits is written; `fits` (`toIntegralSized`) is the only narrowing, and gives `Nothing` for a number too large. Also tested through the server (`IntegrationSpec`, `strictTest`): `offset=4294967296` once passed the maximum as 0. |
| A page has more items than the maximum of the server, or none by mistake when there is a maximum | property | `PagingSpec`, "the bounds of a page" |
| A limit without a maximum is other than what was asked, when 32 bits hold it | property | `PagingSpec` |
| A count of Blockchain.info is above what was asked or above the maximum | property | `PagingSpec` |
| An offset past the maximum is taken, or one taken differs from the one asked | property | `PagingSpec`, and examples at each bound |
| A parameter that an endpoint does not know, or cannot read, is ignored | tested | `strictTest`, `wireTest` |
| More long requests run at once than the limit, or the line in front of them grows without bound | tested | `AdmissionSpec` |
| A slow client of `/events` makes the server keep events without bound | tested | `EventsSpec` |
| **The views of the database** | | |
| The count of readers of a view goes below zero | type | `Database.Views.Readers`: the count is a `Natural`, made one less only under a match that it is above zero. The code before counted minus one for a reader that left without entering. |
| A doomed view has no reader left to release it, so that its snapshot is kept for ever | type | `Readers`: a view is `Live` or `Doomed`, and a doomed view holds the number of its readers beyond the first. |
| A snapshot is released while a request reads it | both | type: a snapshot comes back only from `letGo` of a view with no reader or `leave` of the last reader of a doomed one; property: `ReadersSpec`, random runs of takes, prunes, enters and leaves, and "one view". Tested with RocksDB (`ViewsSpec`). |
| `enter` counts other than one more, or `leave` other than one less | property | `ReadersSpec`, "one view", and the counts of each run compared with the requests that read |
| A snapshot is released twice, or never | both | type: each function gives the views and what to release together, in one transaction; property: `ReadersSpec` |
| A balance with the pool on top is below zero | by reading | every subtraction in `Query.Pooled.applySummary` and `tokenBalance` stops at zero |
| A sum of the merge operators wraps around | neither | The operators are C (`cbits/`); they add modulo 2^64 on purpose, so that a difference is a sum. That the result is right is tested (`MergeSpec`). |
| Paging that merges several sources returns too few items | tested | `CommonSpec`. `deOffset` adds the limit and the offset in 32 bits; with the defaults the sum stays far below 2^32. By reading only beyond that. |
| **The mirror of the node's mempool** | | |
| The mirror holds more ids than its room (M1) | both | type: every growing part is a `Mirror.Capped`, whose only insert refuses when full; property: `MirrorSpec`, "the bound", and every state of the worlds of `Mirror.Model` ([mempool-mirror.md](mempool-mirror.md)) |
| A question of the mirror is asked on a clock, or a question stays unanswered (M2) | both | type: `Input` of `Mirror` has no time; checked: no cycle in any world of `scripts/check-mirror.sh`; property: `MirrorSpec`, from any state reached by random inputs the questions end |
| The pool of a store is not the node's mempool once the node is quiet (M3, M4) | checked, sampled, tested | the worlds of `Mirror.Model` in every state at rest; `MirrorSpec`, 300 random scripts on each node; `MirrorNodeSpec` and `PoolKeptSpec`, against real nodes in Podman |
| A mempool larger than the room is not taken whole, or takes more readings than rooms (M8) | property | `MirrorSpec`, "a node's mempool larger than the room"; `MirrorNodeSpec` counts the readings of a store against nodes of up to twenty rooms |
| The queue of what the node published between the link and the mirror grows without bound | type | `heard` of `Mirror.Run` is a `TBQueue` of 10,000: the link waits when it is full, and the node's counter shows what it dropped. No test fills it. |
| A transaction is judged by the store, and not by the node | by reading | `Web.Publish` gives every transaction to the node and answers what the node said; `PublishSpec` holds each answer to it. The store has no rules of its own to break. |
| **The fleet** | | |
| A decision sees its own writes otherwise than the model of Redis does | property | for one cell: `CellsSpec`, the cell after any writes, whether it holds something, and that the writes to other cells change nothing for it; for the rest: sampled and tested ([concurrency.md](concurrency.md)) |
| Taking transactions out of the pool in one order leaves another pool than in another order | checked | in the small worlds of `scripts/check-pool.sh` ([tip-first.md](tip-first.md)); sampled against a Valkey (`DecideSpec`) |
| A decision of the pool drops a transaction that it must keep, or keeps one that it must drop | property | 300 random sequences against the old Lua script (`DecideSpec`); tested against Bitcoin Core and Bitcoin Cash Node (`MempoolSpec`) |
| The tip moves to a block that some live store has not reported, or a store behind pulls it back | tested | `FleetSpec` on the model, and the reports and the move of the tip against the model in a Valkey (`RedisSpec`) |
| Two stores that move the tip at once move it twice | tested | `FleetSpec`, "moves once": the move is a compare and set |
| A store answers from another block than the tip | tested | `FleetSpec`, the environments of `IntegrationSpec` |
| A cached entry of an xpub differs from the chain at the tip with the pool on top | property | `CacheSpec`, `XPubDecideSpec` against the old script; tested across reorganisations and a Redis that lost its data |
| A request waits past its patience for the job of another store, or is told to come back in no time | tested | `XPub.ServiceSpec` |
| The queue of the indexer takes more jobs of requests than its room | tested | `IndexerSpec` |

The two model checkers, `scripts/check-mirror.sh` and
`scripts/check-pool.sh`, are programs in Haskell that go through every
order of events of small worlds. They were never Liquid Haskell, and
stay.

## Coverage of the tests

The share of the expressions of each module that stays that the whole
test suite runs, before and after the paging and readers cores came (`scripts/coverage.sh`).
The low share of `Fleet.Atomic.Cells` was measured when it still held
the lemmas of the proofs of Liquid Haskell, which no test runs; those
lemmas are gone. `Fleet.Pool` and `Fleet.Pool.Order`, a pure model of
the pool that only the tests used, are gone too.

| Module (`Haskoin.Store.`) | Before | After |
| --- | --- | --- |
| `Common` | 78% (606/772) | 78% (606/772) |
| `Database.Merge` | 100% (8/8) | 100% (8/8) |
| `Database.Query.Pooled` | 74% (1158/1560) | 74% (1158/1560) |
| `Database.Views` | 97% (200/205) | 98% (105/107) |
| `Database.Views.Readers` | new | 96% (126/131) |
| `Fleet` | 100% (113/113) | 100% (113/113) |
| `Fleet.Atomic` | 92% (1372/1487) | 92% (1372/1487) |
| `Fleet.Atomic.Cells` | 22% (59/261) | 22% (59/261) |
| `Fleet.Atomic.Keys` | 87% (235/270) | 87% (235/270) |
| `Fleet.Atomic.Redis` | 86% (921/1063) | 86% (922/1063) |
| `Fleet.Member` | 88% (3018/3424) | 88% (3029/3424) |
| `Fleet.Pool.Decide` | 99% (2894/2918) | 99% (2894/2918) |
| `Fleet.Pool.Types` | 100% (17/17) | 100% (17/17) |
| `Fleet.Redis` | 91% (388/422) | 92% (389/422) |
| `Fleet.Script` | 93% (43/46) | 93% (43/46) |
| `Fleet.XPub` | 90% (1241/1372) | 90% (1243/1372) |
| `Fleet.XPub.Decide` | 100% (798/798) | 100% (798/798) |
| `Web` | 64% (5798/9010) | 64% (5795/8977) |
| `Web.Admission` | 72% (643/889) | 72% (643/889) |
| `Web.Congestion` | 96% (505/521) | 96% (505/521) |
| `Web.Docs` | 100% (47/47) | 100% (47/47) |
| `Web.Events` | 98% (532/540) | 98% (532/540) |
| `Web.Paging` | new | 100% (73/73) |
| `Web.Pieces` | 96% (236/244) | 96% (236/244) |
| `Web.Router` | 89% (200/223) | 89% (200/223) |
| `XPub` | 41% (32/78) | 41% (32/78) |
| `XPub.Indexer` | 90% (1688/1873) | 90% (1688/1873) |
| `XPub.Lock` | 90% (216/238) | 91% (218/238) |
| `XPub.Service` | 64% (109/170) | 78% (133/170) |

Runs vary by a few expressions where a test races a node or a timer
(`Fleet.Member`). `Mirror`, `Mirror.Run` and `Web.Publish` have no figure
here: `scripts/coverage.sh` measures them.

## What remains

- **The queue of `Mirror.Run`** is bounded by its type, and no test fills
  it. A test needs a way to fill it without a running machine; `Runner` is
  not built by a test.
- **The move of the tip** (`advance` of `Haskoin.Store.Fleet.Pool.Decide`)
  is held to its model (`Haskoin.Store.Fleet`) by random steps against a
  Valkey (`RedisSpec`): sampled, not proved.
- **Sums of fixed width** (`Word64` balances, the merge operators in C)
  are not held free of wrapping around by any type.
