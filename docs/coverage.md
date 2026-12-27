# What must never happen, and what holds it

This page is for a developer who changes a rule of the store and wants to know what keeps it from breaking.
For each part of the store that holds a rule of its own, it says what must never happen there, and what holds
it: a type that cannot hold the bad value, a property that the tests sample, both, or neither. It also says
how to measure which lines the tests run. [testing.md](testing.md) says how to run the tests.

## In short

- No tool checks these rules by itself. Each statement is held by a **type** (by
  construction), or stated as a **property** of QuickCheck that the test
  suite samples, or both.
- Most rules of the fleet are **sampled**, **checked** in small worlds or
  **tested**: against a real Redis and against real nodes.
- A few things are held by **neither**, or by a type that no test
  strains: the sums that the combine functions make, the sums of a
  page that the store reads from several places, and the bound of the
  queue between the link to the node and the mirror.
- `scripts/coverage.sh` measures which lines the tests run.

## Words used here

| Word | What it means here |
| --- | --- |
| **invariant** | Something that must be true of a part of the store at every moment, such as "no count is below zero". |
| **type** | The invariant is held by the types: the bad value cannot be written, or the one function that everything goes through leaves no other way. "By construction" in the words of [README.md](README.md). |
| **property** | A statement about public functions that QuickCheck tries on ten random cases at each run of the tests (the default of the suite, in `test/Main.hs`) unless the row says how many, "sampled" in the words of [README.md](README.md). Its edges are tried beside it as examples or as every small case. |
| **by reading** | Nothing but a person reading the code says it. It is the weakest, and named so that it is not taken for more. |
| **coverage** | The share of the expressions of a module that the tests run at least once. |
| **a view** | The database at one block: the files of one manifest and the recent layer at that block, which never change ([one-fleet.md](one-fleet.md)). |
| **doomed** | A view that was let go while a request read it: the last of its readers releases it. |
| **wrap around** | What a number of fixed width does when it is given more than it holds: it keeps its low bits. 2^32 in 32 bits is 0. |

## How to measure the tests

```sh
scripts/coverage.sh            # build, run every test, report
scripts/coverage.sh --report   # report again from the last run
```

It builds the store with coverage in a work folder of its own,
`.stack-work/coverage-build`, runs the tests in six processes, each with a file of
counts of its own, adds the counts, and prints the share of each module.
The report for each line is in `.stack-work/coverage-build/coverage/html`. It runs
under a memory cap of 8 GB and runs every test against a node, so it is
slow: a step of a release, not part of the gate before a push ([testing.md](testing.md)).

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
| The count of readers of a view goes below zero | type | `Database.Views.Readers`: the count is a `Natural`, made one less only under a match that it is above zero. |
| A doomed view has no reader left to release it, so that the files and layer it holds are kept for ever | type | `Readers`: a view is `Live` or `Doomed`, and a doomed view holds the number of its readers beyond the first. |
| A held view is released while a request reads it | both | type: a held view comes back only from `letGo` of a view with no reader or `leave` of the last reader of a doomed one; property: `ReadersSpec`, random runs of takes, prunes, enters and leaves, and "one view". Tested with a real folder (`ViewsSpec`). |
| `enter` counts other than one more, or `leave` other than one less | property | `ReadersSpec`, "one view", and the counts of each run compared with the requests that read |
| A held view is released twice, or never | both | type: each function gives the views and what to release together, in one transaction; property: `ReadersSpec` |
| A balance with the pool on top is below zero | by reading | every subtraction in `Query.Pooled.applySummary` and `tokenBalance` stops at zero |
| A sum of the combine functions wraps around | neither | The combines (`Haskoin.Store.Database.Records`) add modulo 2^64 on purpose, so that a difference is a sum. That the result is right is tested (`CombineSpec`). |
| Paging that merges several sources returns too few items | tested | `CommonSpec`. `deOffset` adds the limit and the offset in 32 bits; with the defaults the sum stays far below 2^32. By reading only beyond that. |
| **The mirror of the node's mempool** | | |
| A list of the mirror is never emptied | by reading, tested | each list of `Mirror` ends with an event of its own ([mempool-mirror.md](mempool-mirror.md), "What it remembers"); `MirrorSpec`, "what the machine holds", and `MirrorNodeSpec`, nothing held once the store has the node's mempool |
| A question of the mirror is asked on a clock, or a question stays unanswered (M1) | both | type: `Input` of `Mirror` has no time; checked: no cycle in any world of `scripts/check-mirror.sh`; property: `MirrorSpec`, from any state reached by random inputs the questions end |
| The pool of a store is not the node's mempool once the node is quiet (M2, M3) | checked, sampled, tested | the worlds of `Mirror.Model` in every state at rest; `MirrorSpec`, 300 random scripts on each node; `MirrorNodeSpec` and `MempoolSpec`, against real nodes in Podman |
| The queue of what the node published between the link and the mirror grows without bound | type | `heard` of `Mirror.Run` is a `TBQueue` of 10,000: the link waits when it is full, and the node's counter shows what it dropped. No test fills it. |
| A transaction is judged by the store, and not by the node | by reading | `Web.Publish` gives every transaction to the node and answers what the node said; `PublishSpec` holds each answer to it. The store has no rules of its own to break, but one: with `protect=true` it refuses key exposure before the node sees the transaction (next row). |
| Key exposure refused under `protect=true`: rules 1 to 5, the kinds of address, exempt, the order of the rules, one verdict for a request answered twice, the limits | example and property | `ExposureSpec` (the rules on transactions made in the test), `PublishSpec` ("publishing with protection"), `WebSpec` (the parameters, and that the route turns long), `IntegrationSpec` ("refuses under protect=true a payment that shows a key", and the caps of `capsTest`) on both chains |
| **The fleet** | | |
| A decision sees its own writes otherwise than the model of Redis does | property | for one cell: `CellsSpec`, the cell after any writes, whether it holds something, and that the writes to other cells change nothing for it; for the rest: sampled and tested ([concurrency.md](concurrency.md)) |
| A decision of the pool drops a transaction that it must keep, or keeps one that it must drop | tested | against the model of the fleet in a Valkey (`RedisSpec`), and against Bitcoin Core and Bitcoin Cash Node (`MempoolSpec`, `MirrorNodeSpec`) |
| The tip moves to another block than the keeper's newest, or the fleet goes back to an older state | checked, tested | the move of the tip against a model in a Valkey (`RedisSpec`); property (g) of the checker of the keeping ([keeper.md](keeper.md#what-was-checked-and-how-far)) |
| A store that does not keep the pool moves the tip | tested | `RedisSpec`: a move under another tenure is `NotKeeping`; `CacheSpec`: only the keeper's turn moves the tip, and a keeper's turn that reports no block renews the keeping |
| A store answers from another block than the tip | tested | the environments of `IntegrationSpec` |
| An answer for an xpub differs from the chain at the tip with the pool on top | property | `CacheSpec`; tested across a start of the pool again |

The model checker, `scripts/check-mirror.sh`, is a program in Haskell
that goes through every order of events of small worlds.

## What differs by node

A test that starts a real node in Podman runs on both nodes only where
what it checks is something that the nodes do differently and that the
store has code for. Everything else runs on Bitcoin Core. Each difference keeps at
least one test against the node that it concerns:

| What differs | The test against a real node that keeps it | Node |
| --- | --- | --- |
| The topics heard: `hashblock` and `sequence`, or `hashblock`, `hashtx` and `hashds` | `MempoolSpec`, "A store that follows its node, on Bitcoin Cash Node" (`alone`), and "from no chain at all" (`fromNoChain`) on Bitcoin Core | both |
| `sequence`: removals, numbers, the first message of a subscription, a lost message | `MirrorNodeSpec`, "when a message of ZeroMQ is lost", "when transactions expire" | Bitcoin Core |
| `hashtx`: every transaction of a block connected or taken back, its coinbase too, with a counter | `NodeAxiomsSpec`, "publishes over ZeroMQ"; `MempoolSpec`, `busy` and `staleCoinbase`; `MirrorNodeSpec`, "when a message of ZeroMQ is lost" | Bitcoin Cash Node |
| The sign of a block taken back: `D` on `sequence`, or the coinbase on `hashtx` | `NodeAxiomsSpec`, "told to forget a block of a coinbase alone" (`forgets`), with a store that follows the node | both |
| No word of what leaves the mempool: a sweep at each block, and an expiry seen there | `MirrorNodeSpec`, "at a block" and "when transactions expire" | both |
| The reading of the mempool: `getrawmempool` with its sequence number or without, and the fetch | `NodeAxiomsSpec`, "asked for its mempool over its RPC" | both |
| The answers of the RPC for blocks, transactions and addresses | `IntegrationSpec`, "answers the address, block and transaction endpoints like the node" | both |
| The methods of the RPC that each node is asked for (`getchainstates`, `getdsprooflist`), under the README's whitelist | `NodeAxiomsSpec`, "asked for its mempool over its RPC" (`overRpc`); every store of the tests | both |
| Double-spend proofs | `MirrorNodeSpec`, "with a double-spend proof" | Bitcoin Cash Node |
| Replacement by fee, eviction for room, descendants dropped after a reorganisation | `MirrorNodeSpec`, "through replacements", "when the node evicts for room", "when a reorganisation passes the limits of a chain" | Bitcoin Core |
| A payment that the node forgot, which Bitcoin Cash Node does not announce as gone | `IntegrationSpec`, "lets go of a payment that its node forgot" | both |
| The node's words for what it has already, in its mempool or in its chain (`nodeSaid`), and the longest body of each chain | `IntegrationSpec`, "gives what it is posted to its node, and answers what the node said" | both |
| The block and undo files: the key of Bitcoin Core, tokens in the undo records of Bitcoin Cash Node | `SharedNodeSpec`, "A store that shares the folder of a running node"; `IntegrationSpec`, "records where the node's files hold each block" | both |
| What a node writes after `SIGKILL`, across block files | `SharedNodeSpec`, "killed with SIGKILL", with a watch of the node's files beside the store | Bitcoin Core (the same in the sources of both) |
| Addresses: CashAddr and one kind of address of an xpub on Bitcoin Cash, the kinds of SegWit on Bitcoin | `IntegrationSpec`: the endpoints, "takes the kind of address of an xpub and ignores it", "derives native and nested SegWit addresses", the client, the trials of the reference, the corpus of refusals | each where it applies |
| CashTokens | `IntegrationSpec`, "publishes transactions that make and spend tokens", the fleet test | Bitcoin Cash Node |
| The multisig of each chain: Taproot, or the old form signed with Schnorr | `IntegrationSpec`, "publishes spends of a multisig" | both |
| The user's node found, its network decided by its answers, its files and configuration read | `StartSpec`, "the user's BitcoinCore with its index of coin statistics", "the user's BitcoinCashNode with its index of coin statistics" | both |
| The bootstrap from each node's files and index of coin statistics | `StartSpec`, "the user's ... with its index of coin statistics", "builds the database of an empty store by the bootstrap" | both |

## What remains

- **The queue of `Mirror.Run`** is bounded by its type, and no test fills
  it. A test needs a way to fill it without a running machine; `Runner` is
  not built by a test.
- **The move of the tip** (`advance` of `Haskoin.Store.Fleet.Pool.Decide`)
  is held to the model of the fleet tip in `Haskoin.Store.Fleet.RedisSpec`
  by random steps against a Valkey: sampled only.
- **Sums of fixed width** (`Word64` balances, the combine functions of `Haskoin.Store.Database.Records`)
  are not held free of wrapping around by any type.
