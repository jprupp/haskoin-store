# What is proved, and what is only tested

For each part of the store that stays as the store becomes a full node,
this page says what must never happen there, and how sure we are that it
does not. It also says how to run the proofs and how to measure which
lines the tests run.

## In short

- Seven things are **proved** by Liquid Haskell, for every state and
  every input. Two of them are new: the limits of a page of the API, and
  the count of the readers of a view of the database.
- Most rules of the fleet are **sampled** or **tested**: against a real
  Redis, against the old Lua scripts, and against real nodes.
- A few things are **neither**: the queue of events of the path into the
  pool, the sums that the merge operators make in C, and the sums of a
  page that the store reads from several places.
- One command runs every proof: `scripts/liquid.sh`. Another measures
  the tests: `scripts/coverage.sh`.

## Words used here

| Word | What it means here |
| --- | --- |
| **invariant** | Something that must be true of a part of the store at every moment, such as "no count is below zero". |
| **proved, checked, sampled, tested, by construction** | How a claim is known: the five words of [README.md](README.md), "How sure we are". |
| **by reading** | Nothing but a person reading the code says it. It is the weakest, and named so that it is not taken for more. |
| **coverage** | The share of the expressions of a module that the tests run at least once. A line that no test runs is a line that no test can find a fault in. |
| **a view** | A RocksDB snapshot of the database at one block ([one-fleet.md](one-fleet.md)). |
| **doomed** | A view that was let go while a request read it: the last of its readers releases it. |
| **wrap around** | What a number of fixed width does when it is given more than it holds: it keeps its low bits. 2^32 in 32 bits is 0. |

## How to run the proofs

```sh
scripts/liquid.sh
```

It builds `proofs/` with GHCup's GHC 9.12.4 and z3, compiles every
module again so that every module is proved again, and prints:

```
Liquid Haskell: modules proved SAFE (6 of 6):
  Haskoin.Store.Database.Views.Readers  (28 constraints checked)
  Haskoin.Store.Fleet.Atomic.Cells  (64 constraints checked)
  Haskoin.Store.Fleet.Pool.Order  (25 constraints checked)
  Haskoin.Store.Ingest  (218201 constraints checked)
  Haskoin.Store.Ingest.Ledger  (1573 constraints checked)
  Haskoin.Store.Web.Paging  (381 constraints checked)
Time: 266 s; peak memory of one process: 1759 MB
```

That run was on a machine that other builds kept busy; alone, the four
modules of before took 167 s and 1.6 GB. Nearly all of the time and
memory is `Haskoin.Store.Ingest`; the two new modules take a few seconds. The script caps the heap of GHC at 4 GB and,
where systemd can, the whole build at 6 GB with no swap: Liquid Haskell
once took 19 GiB on one module. A run that the cap stops is a failure to
look into. It exits with an error if a module is not proved. CI runs the
same script, without the scope of systemd (`Liquid Haskell` in
`.github/workflows/ci.yml`).

What Liquid Haskell cannot read here, it cannot prove:

- **Numbers of fixed width.** It takes `Int`, `Word32` and `Word64` for
  numbers without bounds, and a conversion between them for no change.
  So it would accept a sum that wraps around. A module that has to say
  something about the size of a number computes in `Integer`, and
  converts to a fixed width only a number that it proved fits
  (`Haskoin.Store.Web.Paging`).
- **The dot of a record field** (`x.field`) of a name that several
  records share crashes it. A module that it checks reads its records by
  matching on them.
- **Concurrency.** It proves pure functions. What threads or stores do
  at the same time is a pure machine (it is proved or checked), a
  decision in one Redis call ([concurrency.md](concurrency.md)), or
  tested.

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
against a node runs: with coverage the program is slower, and the
processes are fewer than those of `haskell-dev test`.

## The map

Each row is something that must never happen, in plain words, and how we
know it does not. "Proved" rows are machine-checked for every input;
nothing else is called proved.

### The fleet

| Must never happen | How it is known |
| --- | --- |
| A decision that sees its own writes otherwise than the model of Redis does | **Proved** for the cells (`Fleet.Atomic.Cells`), sampled and tested for the rest ([concurrency.md](concurrency.md)). |
| Taking transactions out of the pool in one order leaves another pool than in another order | **Proved** for the pool as a pure value (`Fleet.Pool.Order`), **checked** in the small worlds of `scripts/check-pool.sh` ([tip-first.md](tip-first.md)). |
| A decision of the pool drops a transaction that it must keep, or keeps one that it must drop | **Sampled**: 300 random sequences against the old Lua script (`DecideSpec`); **tested** against Bitcoin Core and Bitcoin Cash Node (`MempoolSpec`). Not proved. |
| The tip moves to a block that some live store has not reported, or a store behind pulls it back | **Tested** on the model (`FleetSpec`: "never to a block that no store has", "keeps a store that is behind from pulling the tip back"), and the Lua of the move against the model in a Valkey (`RedisSpec`). Not proved: the move runs in Lua. |
| Two stores that move the tip at once move it twice | **Tested** (`FleetSpec`, "moves once"): the move is a compare and set. |
| A store answers from another block than the tip | **Tested** (`FleetSpec`, "answers from the tip ... or not at all"; the environments of `IntegrationSpec`). |
| A cached entry of an xpub differs from the chain at the tip with the pool on top | **Sampled** (`CacheSpec`, "keeps every cached entry equal", `XPubDecideSpec` against the old script) and **tested** across reorganisations and a Redis that lost its data. |
| Two stores read the same xpub at once for one burst | **Tested** (`CacheSpec`, "builds a key once for a burst on two members"). It is for speed, not for the safety of the cache. |
| A request waits past its patience for the job of another store, or is told to come back in no time | **Tested** (`XPub.ServiceSpec`, new): refused at once past the wait, a second at least to come back. |
| The queue of the indexer takes more jobs of requests than its room | **Tested** (`IndexerSpec`, the decision for every holder and estimate, and a queue of room one). |

### The path into the pool

| Must never happen | How it is known |
| --- | --- |
| A transaction id leaves the machine without a word (T1) | **Proved** (`Ingest.Ledger`), **checked** in 27 worlds ([mempool-ingestion.md](mempool-ingestion.md)). |
| The machine holds more ids, or more transactions, than its room (T2) | **Proved** (`Ingest.Ledger`). |
| A step of the machine fails or never ends, in a state that it cannot leave | **Proved**: `step` is total and ends (`Ingest`). That every run ends with the pool holding the mempool of every source (T3) is **checked**, not proved. |
| The queue of events between the reader of the node and the machine grows without bound | **By reading** only. Events of peers past 20,000 are dropped and the machine is told to read its sources again (`bulk` and the loop of `Ingest.Run`). No test fills the queue: coverage shows that the branch that drops never runs. |

### The web server

| Must never happen | How it is known |
| --- | --- |
| A page has more items than the maximum of the server | **Proved** (`Web.Paging`, new), for every request and every setting. |
| A limit or an offset wraps around when it is made a number of 32 bits | **Proved** (`Web.Paging`, new). It did, before: `offset=4294967296` passed the maximum as 0. **Tested** too, through the server (`IntegrationSpec`, `strictTest`). |
| An offset past the maximum is taken | **Proved** (`Web.Paging`): an accepted offset is the one asked, and at most the maximum. |
| A parameter that an endpoint does not know, or cannot read, is ignored | **Tested** (`strictTest`, `RouterSpec`). |
| More long requests run at once than the limit, or the line in front of them grows without bound | **Tested** (`AdmissionSpec`: "runs no more than its slots", "refuses a request that finds the line full"). |
| A slow client of `/events` makes the server keep events without bound | **Tested** (`EventsSpec`: the log forgets the oldest events, and by bytes). |

### The database, as the web server reads it

| Must never happen | How it is known |
| --- | --- |
| The count of readers of a view goes below zero | **Proved** (`Database.Views.Readers`, new). The code before counted minus one for a reader that left without entering. |
| A doomed view has no reader left to release it, so that its snapshot is kept for ever | **Proved** (`Database.Views.Readers`). |
| A snapshot is released while a request reads it | **Proved** for each view: a snapshot is handed back only by a view that nobody reads, or by its last reader. **Sampled** for the map of views: random runs of takes, prunes, enters and leaves (`ReadersSpec`). **Tested** with RocksDB (`ViewsSpec`). |
| A snapshot is released twice, or never | **By construction**: each function gives the views and what to release together, in one transaction. **Sampled** (`ReadersSpec`). |
| A balance with the pool on top is below zero | **By construction**: every subtraction in `Query.Pooled.applySummary` and `tokenBalance` stops at zero. Not proved. |
| A sum of the merge operators wraps around | **Neither.** The operators are C (`cbits/`); they add modulo 2^64 on purpose, so that a difference is a sum. That the result is right is **tested** (`MergeSpec`). |
| Paging that merges several sources returns too few items | **Tested** (`CommonSpec`). `deOffset` adds the limit and the offset in 32 bits; with the defaults the sum stays far below 2^32, and with no maximum offset a sum that wraps gives an empty page where there are fewer than 2^32 items anyway. By reading only. |

## The new proofs

| Module | Statement | What it means |
| --- | --- | --- |
| `Web.Paging` (`pageLimit`, `limitOf`) | The limit is at most 4,294,967,295 before it is made 32 bits; with a maximum, it is between 1 and the maximum; without one, it is what was asked if that fits. | No page is larger than the server allows, none is empty by mistake, and no limit wraps around. |
| `Web.Paging` (`countLimit`, `countOf`) | The count is at most what was asked, at most the maximum, and fits in 32 bits. | The same for the lists of the API of Blockchain.info, where 0 is no item. |
| `Web.Paging` (`pageOffset`, `offsetOf`) | An accepted offset is the one asked, at most the maximum, and fits in 32 bits; a refusal names a bound below what was asked. | No offset past the maximum is taken, and none wraps around. |
| `Database.Views.Readers` (the type `View`) | The count of readers is never below zero, and a doomed view has at least one reader. | No count drifts below zero, and no doomed view is stranded. |
| `Database.Views.Readers` (`doom`, `part`) | A snapshot is handed back by `doom` only if the view has no reader, and by `part` only for its last reader. | Nothing is released while it is read. |
| `Database.Views.Readers` (`join`, `part`, `revived`) | A reader that enters adds exactly one; one that leaves takes away exactly one, or releases. | The count is the number of readers. |

Every function of the two modules is also proved total and to end.

### What they assume

Two facts of the libraries of Haskell, each an `assume` line in
`Web.Paging`:

- `toInteger` of a `Word32` is between 0 and 4,294,967,295 (`wide`);
- `toInteger` of a `Natural` is not below zero (`whole`).

`Database.Views.Readers` assumes nothing. It does not look into
"Data.Map": what it proves is a property of the type of a view, so it
holds of every view in the map, whatever the map did.

### How the proofs were tested

Each key statement was broken once, and Liquid Haskell had to reject it:

| Break | Result |
| --- | --- |
| `doom` dooms a view that nobody reads, instead of releasing it | UNSAFE |
| `part` counts a reader that leaves a view with none (the old code) | UNSAFE |
| `join` forgets to count the reader | UNSAFE |
| `part` releases a doomed view that two requests read | UNSAFE |
| `offsetOf` without the bound of 32 bits | UNSAFE |
| `limitOf` without the bound of 32 bits, with no maximum | UNSAFE |
| `limitOf` gives 0 for a request of 0, with a maximum | UNSAFE |
| `countOf` without the maximum | UNSAFE |

## Coverage of the tests

The share of the expressions of each module that stays that the whole
test suite runs, before and after this change (`scripts/coverage.sh`).
A low share in a proved module (`Fleet.Atomic.Cells`, `Fleet.Pool.Order`)
is the lemmas of the proof, which only Liquid Haskell reads.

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
| `Fleet.Pool` | 99% (705/710) | 99% (705/710) |
| `Fleet.Pool.Decide` | 99% (2894/2918) | 99% (2894/2918) |
| `Fleet.Pool.Order` | 11% (32/284) | 11% (32/284) |
| `Fleet.Pool.Types` | 100% (17/17) | 100% (17/17) |
| `Fleet.Redis` | 91% (388/422) | 92% (389/422) |
| `Fleet.Script` | 93% (43/46) | 93% (43/46) |
| `Fleet.XPub` | 90% (1241/1372) | 90% (1243/1372) |
| `Fleet.XPub.Decide` | 100% (798/798) | 100% (798/798) |
| `Ingest` | 95% (2136/2234) | 95% (2137/2234) |
| `Ingest.Ledger` | 76% (158/207) | 76% (158/207) |
| `Ingest.Run` | 73% (950/1299) | 72% (943/1299) |
| `Web` | 64% (5798/9010) | 64% (5795/8977) |
| `Web.Admission` | 72% (643/889) | 72% (643/889) |
| `Web.Congestion` | 96% (505/521) | 96% (505/521) |
| `Web.Docs` | 100% (47/47) | 100% (47/47) |
| `Web.Events` | 98% (532/540) | 98% (532/540) |
| `Web.Paging` | new | 100% (73/73) |
| `Web.Pieces` | 96% (236/244) | 96% (236/244) |
| `Web.Publish` | 93% (532/567) | 93% (532/567) |
| `Web.Router` | 89% (200/223) | 89% (200/223) |
| `XPub` | 41% (32/78) | 41% (32/78) |
| `XPub.Indexer` | 90% (1688/1873) | 90% (1688/1873) |
| `XPub.Lock` | 90% (216/238) | 91% (218/238) |
| `XPub.Service` | 64% (109/170) | 78% (133/170) |

Runs vary by a few expressions where a test races a node or a timer
(`Ingest.Run`, `Fleet.Member`). The modules that the store is replacing
(`Logic`, `BlockStore`, `Database.Writer` and the schema of the chain)
are left out.

## What remains

- **The queue of events of `Ingest.Run`** is bounded by reading only. A
  test needs a way to fill it without a running machine; `Ingester` is
  abstract.
- **`ingestFeed` of `Ingest.Run` is never called.** Nothing starts a feed:
  the store takes everything from the node of its RPC as a peer
  ([node-peer.md](node-peer.md)). Coverage shows none of it runs.
- **The move of the tip** runs in Lua (`move.lua`); its model
  (`Haskoin.Store.Fleet`) is tested, not proved. A proof of the model
  would say that a moved tip is in every live report.
- **The decisions of the pool and of the cache** are sampled against the
  old scripts and tested against nodes; they read through
  `OverloadedRecordDot` everywhere and are too large for Liquid Haskell
  as they are.
- **Sums of fixed width** (`Word64` balances, the merge operators in C)
  are not proved free of wrapping around; Liquid Haskell cannot say it.
