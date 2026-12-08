# CashTokens

How the store reads, indexes and serves the tokens of Bitcoin Cash
(CHIP-2022-02).

## In short

Since May 2023 (block 792,772), an output on Bitcoin Cash can hold
tokens as well as coins. A store that does not know tokens gives such an
output no address, so its coins are missing from every balance. Now the
store reads the tokens of every output, files the output under the
address of its script, keeps a token balance for each address, and
indexes each kind of token. Four endpoints serve this, and they count
the mempool, as an address's balance does. The cost: each token balance
is written twice, and every store of a fleet must run the same version.

## Words used here

The shared words (store, fleet, the chain, the pool) are in
[README.md](README.md). Merge records and merge operators are in
[block-import.md](block-import.md).

| Word | What it means here |
| --- | --- |
| **locking script** | The script of an output that says who may spend it. |
| **token prefix** | Bytes at the front of an output's script field, before the locking script. They start with `0xef` and say which tokens the output holds. |
| **category** | One kind of token. Its name is the id of the transaction whose output 0 created it. An output holds tokens of one category. |
| **fungible** | Said of tokens that are all alike. An output holds an amount of them. |
| **non-fungible token** | A single token that is a thing of its own. |
| **capability** | What the holder of a non-fungible token can do: `none`, `mutable` (change its commitment) or `minting` (make new tokens of the category). |
| **commitment** | The bytes that a non-fungible token carries. |
| **token balance** | What one address has of one category: the fungible amount, the number of non-fungible tokens, the number of unspent outputs that hold the category, the number of transactions that moved it, and the amount received. |
| **amount received** | Every fungible token of the category that ever came to the address, counted again each time it comes back. Exact up to 2^64 − 1, then a lower bound ("The amount received" below). |
| **holder** | An address that holds some of a category now: fungible tokens or a non-fungible token, confirmed or unconfirmed ("Who is a holder" below). |
| **past holder** | An address that held a category once and holds none of it now. The store keeps its token balance. |
| **column family** | A table of its own inside RocksDB. |
| **free**, **spent** | The two ways in which the pool counts an output that holds tokens ("The shared mempool" below). |

## What the store did before

haskoin-core 2.0 did not know the token prefix. An output with tokens
starts with the byte `0xef`, which matches no script template. So it had
no address, and the store kept it as an output without one. It was in no
address's history, balance or unspent outputs. For example, transaction
e3abdbdc…f5a809 of block 978,089 had no address for four of its five
outputs.

## What changes

haskoin-core 3.0 takes the prefix off before it matches the templates,
on the Bitcoin Cash networks only. An output with tokens now has the
address of its locking script, in the plain CashAddr form (type 0 or 1),
as Bitcoin Cash Node shows it. So the coins of one script stay under one
address, with or without tokens.

On top of that, the store does three things:

1. **It shows the tokens of every output.** Outputs, inputs (the output
   they spend) and unspent outputs get an optional `token` field. It has
   the category, the fungible amount, and the non-fungible token with
   its capability and commitment. The JSON is that of the CashTokens
   test vectors and of Bitcoin Cash Node's RPC, with the amount as a
   string. The `script` field keeps the whole script field, prefix
   included, as it is in the transaction.
2. **It keeps token balances.** For each address and category: the
   fungible amount, confirmed and unconfirmed, the number of
   non-fungible tokens, and the number of unspent outputs that hold the
   category. The balance in satoshis does not change. It still counts
   the coins of every output, with or without tokens.
3. **It indexes categories.** For each category: its transactions, its
   unspent outputs, and the token balance of every address that holds or
   once held it.

## API

The new endpoints are on every network. On Bitcoin they answer with
nothing.

| Endpoint | Answer |
| --- | --- |
| `GET /address/{address}/tokens` | the token balances of an address, one per category |
| `GET /token/{category}/holders` | the token balances of the holders of a category, one per address, with `limit` and `offset` ("Who is a holder" below) |
| `GET /token/{category}/unspent` | the unspent outputs that hold the category, newest first, with `limit` and `height`/`time` |
| `GET /token/{category}/transactions` | the transactions that create, move or burn tokens of the category, newest first, like an address's |

**The JSON gets a field.** `StoreOutput`, `StoreInput` and `Unspent` get
the `token` field on the Bitcoin Cash networks. On Bitcoin it is not
there, and the JSON is as it was. A client that does not know the field
ignores it.

**The Haskell types do not.** The tokens are in the script field, which
the types carry already, and `scriptTokens` of `Haskoin.Store.Data`
(haskoin-core) reads them. So the types keep their binary encoding, which the store
writes in its database and its caches. Nothing that builds them changes.

The new `TokenBalance` type and the requests of the new endpoints are in
`Haskoin.Store.Data` and `Haskoin.Store.WebClient` too.

## Who is a holder

`/token/{category}/holders` lists the addresses that hold some of the
category now. The test is the token balance that the endpoint gives for
the address, the chain and the pool together ("What a request gets"
below). An address is a holder when one of these is above zero:

- `confirmed`, the fungible tokens of the chain that the pool does not
  use up;
- `unconfirmed`, the fungible tokens of outputs that the pool makes and
  does not use up;
- `nfts`, the non-fungible tokens of the same outputs, of the chain and
  of the pool.

So a holder is an address with something that a wallet can spend now, or
will be able to spend once the mempool confirms:

| The address | Listed |
| --- | --- |
| gave all its tokens away in a block | no |
| gave some of them away | yes |
| burned all its tokens | no |
| holds a non-fungible token and no fungible one | yes |
| holds tokens only in a transaction of the mempool | yes |
| holds tokens in the chain that the mempool spends, all of them, with nothing coming back | no |

**No part cancels another.** Each part is zero or more. `confirmed` is
the chain's amount minus what the pool uses up, and the pool never uses
up more than the chain has: a balance that would go below zero fails the
request (`tokenBalance` of `Haskoin.Store.Database.Query.Pooled`). The
number of outputs (`utxo`), the transactions (`txs`) and the amount
received (`received`) are not part of the test: they say what the
address did, not what it holds.

**A past holder keeps its balance.** The database keeps the token balance
of an address when it falls to nothing, and never deletes it ("Database"
below). The endpoint leaves it out when it reads. The address's own
endpoint, `/address/{address}/tokens`, still gives it, with its `txs`
and `received`.

**Pages count holders.** The holders come in the order of their
addresses' bytes, the chain's and the pool's together. `offset` and
`limit` count the holders listed, not the balances read. The balances of
past holders between them are read and skipped, so a page is full unless
the list ends.

**A page reads at most 250,000 balances of the chain.** That is the
largest offset and the largest page together (`maxListOffset` and
`maxListItems` of `Haskoin.Store.Web.State`). A category without past
holders never reaches it. A page that needs more is refused with HTTP 400
and a message that says so. It is never cut short, which a client would
take for the end of the list. A page that fills within the bound is
answered, however many balances follow it.

**The cost.** The worst page reads 250,000 balances of the `holder`
column family, as many as the deepest and largest page of a category
without past holders. The pool's part is the fold of the category, which
every request of the category reads whole and which the pool keeps once
it is made ("The shared mempool" below). Neither is measured for this
endpoint.

How it is known:

- **Tested**: each case of the table above, on a chain of the database
  with a pool laid over it, and pages of two across the balances of past
  holders, with the bound at the record that a page needs and one below
  it ("the holders of a category" in `LogicSpec`). The holders with the
  pool of a fleet in Valkey, an address whose every token the pool moves
  away among them (`tokenTest` of `Fleet.CacheSpec`).
- **Sampled**: the walk against a model of the chain and the pool, with
  many past holders and pools that move all that an address holds, 1,000
  random cases, a fifth of them past the bound (`holdersPage` in
  `LogicSpec`).

## Database

Four column families hold the tokens. They came with version 24 of the
layout, which the store has left behind (it runs on version 30) with the
families unchanged:

| Column family | Key | Value |
| --- | --- | --- |
| `tok-bal` | address, category | token balance, with a merge operator of its own (below) |
| `holder` | category, address | the same token balance, written with the same merge records; kept, as the one of `tok-bal`, when it falls to nothing |
| `cat-tx` | category, block position, transaction | nothing; `addr-tx` has no transaction id since version 30 |
| `cat-out` | category, block position, outpoint | the output, as `addr-out` |

**Each token balance is written twice.** The holders of a category are
read through the second key, category then address. Writing a balance
twice costs little next to scanning every address for a category. The
balances of past holders are among them, and the endpoint skips them
when it reads ("Who is a holder" above), so an existing database
answers at once, without a rebuild.

**The tokens of an output are not stored apart.** They are read from its
script whenever they are needed. The script is already in the
transaction.

### The amount received

The amounts that an address holds cannot pass 64 bits: they are never
more than the supply of the category, at most 2^63 − 1 tokens. The
amount received can. It counts the tokens each time they come: the whole
supply that comes to an address three times is more than 2^64 − 1.

So that sum stops at 2^64 − 1, the ceiling, instead of wrapping around to
a small number:

1. Below the ceiling, it is exact.
2. At the ceiling, it means "at least this much".
3. A reorganisation that takes back blocks takes their tokens off, down
   to zero at most. Before the ceiling, that is exact again. After it, the
   figure ends below the true sum, still a lower bound, and never fails
   the store.

Neither the database nor the API changes: the number keeps its 64 bits.
A flag or a wider number would change both, for amounts that no real
category has moved.

Every sum of it stops at the ceiling (`addReceived` of
`Haskoin.Store.Database.Types`): the import of a block, the bootstrap,
the pool, and the answer with the pool on top. The merge records of the
token balances have the format of those of `balance`, and their own merge
operator in C (`tokenOperator` of `Haskoin.Store.Database.Merge`), which
adds as the one of `balance` does but for the amount received. RocksDB
may add merge records in any grouping and order. No record takes from
the amount received, as a revert reads the value and writes it whole, so
every number added is zero or more, and then a sum that stops at a
ceiling is the same in any grouping and order: the smaller of the true
sum and the ceiling. It is tested by `Haskoin.Store.Database.MergeSpec`
at the ceiling (2^64 - 1 reached from 2^64 - 2 and 1, passed from
2^64 - 1 and 1, and 2^63 - 1 twice) and in every order of three writes
of a key in a database, sampled by its properties, ten random cases
each, some of them grouped at random, and tested with the whole supply
received three times
through the import, the bootstrap and the pool (`LogicSpec`,
`Bootstrap.EqualSpec`).

## The shared mempool

The token endpoints count the mempool, as an address's balance does. The
pool keeps the tokens as it keeps coins, in postings
([fleet-mempool.md](fleet-mempool.md), "What Redis holds"):

- the postings of each address (`pool:addr`) carry the token outputs that
  the transaction makes there and those that it uses up;
- the postings of each category (`pool:cat`) say what each transaction
  of the pool does to it: the outputs that hold it, made or used up, with
  their address, value and script.

The sums are made when they are read, at the version of the pool that
the request took (`tokenTotals` and `categoryTotals` of
`Haskoin.Store.Fleet.Pool.Layout`): the token balance of an address from
its postings, the holders and the summary of a category from those of
the category. The store sends the tokens of every output that a
transaction makes or uses up, with the transaction's other entries. So
nothing in Redis ever reads a prefix. Until 3.0.0 the pool kept seven
keys for each category and each address that held one, with sums that
each put and each move edited.

On the bench of the pool (`haskoin-store-bench pool-reads`, README), a
category moved by 5,000 transactions of the pool among 500 holders has
its summary and its holders folded in 18 to 21 ms each: every posting of
the category is read and folded, as for an address with as many
transactions in the pool. A fold is made once for each change of the
category in the pool and kept, and the other requests read it in 0.06 ms
([fleet-mempool.md](fleet-mempool.md), "Folds kept for each change"); the
token balances of a busy address are kept the same way. Its newest 100
transactions take 0.3 ms, and the tokens of one of its holders 0.12 ms.

### Free and spent, not paid and spent

For coins, the pool's summary of an address adds up what the pool pays
and what it spends, and takes off what it does both to. Token sums
cannot work that way.

For example, a category has 2^63 − 1 tokens, all in one output. One
transaction of the pool moves them, and a second moves them again. A sum
of what was paid would be twice 2^63 − 1. That is more than the 64 bits
of an amount of the API hold.

So each output that holds tokens counts once at most, and the sums
are made the same way from postings:

| Counted as | When |
| --- | --- |
| **free** | the pool makes the output and does not use it up |
| **spent** | the chain made the output and the pool uses it up |

Each sum is then the tokens of outputs that exist together, never more
than the supply. Only the amount received counts every output, as it
does in the chain, and stops at 2^64 − 1 as it does there ("The amount
received" above).

### Amounts are added in Haskell

The sums are made by the store, with numbers of 64 bits, and no
script adds an amount. Until 3.0.0 the pool kept each amount in two
parts, the digits above the last nine and the last nine, added apart,
because the numbers of Lua are exact only up to 2^53.

### What a request gets

| Answer | How the chain and the pool are put together |
| --- | --- |
| Token balance | `confirmed` is the chain's amount minus the spent. `unconfirmed` is the free amount. |
| Holders of a category | the chain's and the pool's together, in the order of their addresses, those whose token balance holds something |
| Transactions, unspent outputs | the pool's first, as an address's do |

## Where it stands

All of it ships in **haskoin-store 2.0.0** and later. The types and the
client were then in a package of their own; they are in haskoin-core from
its version 4.0.0:

- **The JSON and the types**: the `token` field, `TokenBalance` and the
  requests of the new endpoints, in `Haskoin.Store.Data` and
  `Haskoin.Store.WebClient`.
- **The database**: the four column families. The import of a
  block writes them and a revert takes them out
  (`Haskoin.Store.Logic`). The four endpoints read them.
- **The shared mempool**: the token entries of the pool, their reads,
  and the endpoints with the pool on top. Two tests cover it. The test
  of the pool holds the sums made from its postings to sums worked out
  again from its transactions, over random histories (`RedisSpec`). An
  integration test on a regtest chain of Bitcoin Cash Node asks the four
  endpoints through the client of haskoin-core, with the
  transactions in the mempool and then confirmed.

## Not done

- **Token metadata** (BCMR names, symbols, decimals and icons). It lives
  off the chain, and a client can fetch it by category.
- **Token totals per category**, such as the supply. A supply needs to
  know which outputs can still mint, which the holders' balances already
  show.
