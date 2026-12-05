# The API over the settled files

Where does each answer of the API come from once the history is in flat
files, and what can they not answer yet?

## In short

After a bootstrap, the database holds nothing of the chain below the end
height ([bootstrap.md](bootstrap.md)). The history is in the settled
files. The blocks above the fold height are in the database, the tip
layer ([tip-layer.md](tip-layer.md)). The mempool is in Redis, as before
([mempool-mirror.md](mempool-mirror.md)).

The API does not change. Every answer is made from three layers, oldest
first:

1. **the settled files**, up to the fold height;
2. **the tip layer**, the blocks above it, in RocksDB;
3. **the pool**, in Redis.

The web server reads through one record of functions,
`StoreRead` (`Haskoin.Store.Common`). The record that joins the three
layers is `settledRead` (`Haskoin.Store.Database.Query.Settled`). So
`Web.hs` does not know which layer an answer came from.

**Status.** Written and used: requests (`answeringCached` of
`Haskoin.Store.Fleet.Member`) and the cache of xpubs read through
`layeredRead`; `Web.hs` is unchanged. See "How it is known" and "What is
not written".

## Words used here

| Word | What it means here |
| --- | --- |
| **settled files** | The flat files with the history up to the fold height: `blocks.dat`, `txs.dat`, `spenders.dat`, `txids`, `addresses`, the manifest. |
| **generation** | One state of the settled files, named by a manifest. A request reads one generation, the one that its view of the database names. |
| **fold height** | The height of the last block of a generation. |
| **tip layer** | The keys of the database that the blocks above the fold height wrote. |
| **the pool** | The mempool of the fleet, in Redis. |
| **key of an address** | The first 12 bytes of the SHA-256 of its script: the name of its record in `addresses`. |
| **shared record** | A record of `addresses` that two scripts with the same key write into. |
| **exact path** | Reading a whole record, every transaction with what it spends, and keeping what belongs to the address asked. |

## How a question is answered

| Question | Settled files | Tip layer | Pool |
| --- | --- | --- | --- |
| A block | `blocks.dat` in memory; the coinbase from the node's block files | `BlockKey`, `HeightKey` | |
| A raw block | the node's block files, one read | the node's block files, one read | |
| A transaction | `txids` (8 bytes), `txs.dat`, the node's block files; the whole id compared | `TxKey` | the pool first |
| What it spends | the undo record of its block | `TxKey` | |
| Who spends its outputs | `SpenderKey` first, then `spenders.dat` (rule 2) | `SpenderKey` | the pool, after the chain |
| A balance | the start of the record | plus the delta of `BalKey` (rule 3) | the summary of the pool |
| Unspent outputs | the record, without those spent at the tip (rule 4) | `AddrOutKey`, first | first |
| History | the numbers of the record; ids for the page only | `AddrTxKey`, first | first |
| A count of transactions | the count of the record, or of the distinct numbers of several | `AddrTxKey` | |

A list is newest first. The pool comes first, then the tip layer, then
the settled files. Every tip entry is above every settled one, so a page
of a history that starts in the tip layer goes on in the settled files:
they are asked for what is left of the page, after the part of the
offset that the newer layers did not hold (`settledRest` of
`Haskoin.Store.Database.Query.Settled`). A list of unspent outputs asks
the settled files for as many entries as the offset and the limit
together, and is cut once, after the join.

## The routes

The source of each route, with the function of `StoreRead` that it calls.
"Merged" means the three layers above.

### Blocks

| Route | Source | Through |
| --- | --- | --- |
| `/block/best`, `/block/best/raw` | tip layer (the best block is always in it) | `getBestBlock`, `getBlock`, `getBlockBytes` |
| `/block/{block}`, `/block/{block}/raw` | merged: settled files below the fold, tip layer above | `getBlock`, `getBlockBytes` |
| `/blocks`, `/block/heights`, `/block/height/{height}`, `.../raw` | merged | `getBlocksAtHeight`, `getBlock` |
| `/block/latest` | merged | `getBestBlock`, `getBlock` |
| `/block/time/{time}`, `/block/mtp/{time}`, `.../raw` | merged: a search over the headers of both, then the block found (below) | `layeredHeader`, then `getBlock` |
| `/transactions/block/{block}`, `.../raw` | merged: the block, then its transactions, each block read once (below) | `getBlock`, `getBlockTransactions`, `getBlockTxBytes` |

A block of another branch at a height (`main = false`) is known only if
the tip layer has it: the settled files hold the main chain only. See
"What the settled files cannot answer".

### The searches by time

`/block/time`, `/block/mtp`, the `start=<time>` of the lists of an
address, `/blockchain/blocks/{milliseconds}` and the bounds of
`/blockchain/export-history` find a block by its time: a search by
halves on the heights of the chain (`storeChainView` of
`Haskoin.Store.Follower`). Each step of a search by time reads the
headers of three heights; each step of a search by median time past
reads the eleven headers up to each of them.

A header comes from the table of blocks, in memory, below the fold
height, and from `BlockKey` from the fold height up
(`layeredHeader` of `Haskoin.Store.Database.Query.Settled`). Only the
block found is read whole, once, for the answer. Each step used to read
its blocks whole: below the fold height, each block from the node's
files, with its merkle root checked, some 660 blocks for one search by
median time past.

Measured with `haskoin-store-bench settled-reads measure STORE 5`
(`bench/SettledReads.hs`), release build, `+RTS -N4`, on a made-up chain
of regtest (`bootstrap-chain NODE 1500 200`, bootstrapped with a margin
of 10, then `fold-prepare`): 1,491 settled blocks of up to 200
transactions, about 80 kB each, and 9 in the tip layer. The median of
five rounds, with the files in the memory of the system; the read calls
are those of the process in the first round (`syscr` of
`/proc/self/io`); a question to the pool is a round trip to Redis in a
store. The searches are for the time of block 496.

| Read | Before | After |
| --- | --- | --- |
| `/block/time` (`lastAtOrBefore`) | 2.11 ms, 16 read calls | 0.14 ms, 2 read calls |
| `firstAtOrAfter` | 1.88 ms, 15 read calls | 0.14 ms, 2 read calls |
| `/block/mtp` (`firstMtpAtOrAfter`) | 50.7 ms, 363 read calls | 1.79 ms, 14 read calls |
| `ancestor` | 0.14 ms, 3 read calls | 0.01 ms, 2 read calls |
| 932 settled transactions by id | 69.5 ms, 5,933 read calls, 933 questions to the pool | 64.0 ms, 5,930 read calls, 1 question |
| the same, raw | 33.1 ms, 2,802 read calls | 11.5 ms, 2,800 read calls |
| 1,000 balances | 15.0 ms, 1,010 read calls | 7.1 ms, 1,010 read calls |
| unspent outputs of 100 addresses | 3.0 ms, 282 read calls | 2.5 ms, 282 read calls |
| 100 short ids | 0.7 ms, nothing answered | 25.5 ms, 784 read calls, all answered |

A block of a real chain is 1 to 2 MB, not 80 kB: a search below the fold
height read that much for each block that it read whole. The read calls
left in a search are those of the database (the settled key, the best
block). The reads by id gain little time here, where the pool is in
memory: what they save is the round trips to Redis.

How it is known: tested. `Haskoin.Store.SettledReadsSpec` holds the
searches to the old ones, which it keeps: on 300 made-up chains whose
times are in no order, some with heights missing, where a search by
median time past fails, for times around those of every block and any
height; and on a bootstrapped store with a tip layer, for every time of
its chain and the seconds around it. There the searches answer the same
with the node's files moved away, where the old ones fail.

### The transactions of a block

A route that answers with every transaction of a block used to read them
as it reads any list of transactions: a hundred at a time, each by its
id. For a settled transaction, that is a lookup of its id, a read of the
transaction, a read and a decoding of the whole undo data of its block, a
read of its spenders, and a question to the database and one to the
pool. The undo data of the block is decoded again for each of its
transactions, so the cost grows with the square of their number.

Now the block is read once, and its transactions are cut out of it:

| Block | Read once from | Then, for the whole block at once |
| --- | --- | --- |
| settled | the settled files: the block, its undo data and its spenders, with the merkle root checked (`Haskoin.Store.Settled.Read.blockTransactions`) | the spenders of the tip layer, one multi-get (`chainSpendersOf`), and of the pool, a question for each thousand ids; laid over as rule 2 says |
| of the tip layer, main chain | the node's block files: the block and its undo data | the spenders of the tip layer and of the pool, the same way |
| raw, settled or tip | the block, cut where each transaction starts and ends | nothing: the bytes of a confirmed transaction are those of its block |

The ids come from the record of the block, so no hash is computed. A
block of the tip layer has all of a transaction that the database keeps
but its spenders: its place, the time of its block, and the outputs that
it spends, in the undo data. The answer is written a hundred
transactions at a time, as before, so the first bytes still leave early.

A block is read by key, as before, when it is not of the main chain,
when the block files do not hold it or its undo data, when the pool has
the body of one of its transactions (never, for a pool of unconfirmed
transactions), and for the four blocks of Bitcoin whose coinbase has the
id of another (BIP 30: 91,722 and 91,880, 91,812 and 91,842), where a
read by id finds the other block's.

The price is memory. The whole block is held, decoded, until its last
piece is written: up to 32 MB of block on Bitcoin Cash, several times
that decoded. Read by key, a response held a few pieces.

Measured with `bootstrap-chain block-read STORE 3` (`bench-bootstrap/`),
release build, on a made-up chain of regtest (`bootstrap-chain FOLDER
200 6000`, bootstrapped with `--margin 10`, then `fold-prepare`): the
largest settled block and the largest block of the tip layer, 6,001
transactions each, 2.45 MB. The median of three rounds, with the files
in the memory of the system; the read calls are those of the process
for one round (`syscr` of `/proc/self/io`). JSON includes its encoding.

| Block | Answer | By key | Read once |
| --- | --- | --- | --- |
| settled | JSON | 22,087 ms, 32,281 read calls | 224 ms, 293 read calls |
| settled | raw | 147 ms, 18,023 read calls | 7 ms, 4 read calls |
| tip layer | JSON | 169 ms, 4,448 read calls | 161 ms, 24 read calls |
| tip layer | raw | 22 ms | 4 ms |

At the tip, most of the time of JSON is its encoding, which did not
change: what changed is the reads.

How it is known: tested. `Haskoin.Store.BlockReadSpec` holds both reads
to each other, byte for byte (the JSON of the store and of
Blockchain.info, the raw bytes, the pieces), for every settled block of
the regtest chain and for blocks of a tip layer: blocks with only a
coinbase, a block of more than two pieces, and outputs spent in the tip
layer and in the pool.

### Transactions read by id

`/transactions?txids=` and the `full` lists of an address or an xpub
read settled transactions by their ids
(`Haskoin.Store.Settled.Read.txDataMany`). Their raw form reads only the
bytes of each, and no undo data. Each transaction costs a few
small reads of its own: its id, its place, its bytes, its spenders. The
undo data of a block, which gives the outputs that its transactions
spend, is read and decoded once for all the transactions of that block
in the request (`prevsMany`). Read for each transaction, it made a
request for many transactions of one block cost their count times the
size of the block.

What the tip layer and the pool add to them is read once for the whole
request too. The one question to the pool that every list of ids asks
(`knownAndSpent` of `Haskoin.Store.Database.Query.Pooled`) also says
which outputs of the transactions that it does not have the pool
spends: no settled transaction asks the pool again. The spenders of the
tip layer of all of them are one multi-get (`chainSpendersOf`). Each
settled transaction asked the pool once more and scanned the database
once more, on its own. The raw form looks the transactions up several
at once (`rawTxs`), where it looked them up one after the other.

Measured as above, with `bootstrap-chain block-read STORE 3`, for ids of
the settled block of 6,001 transactions:

| Ids | Undo data for each transaction | Once for each block |
| --- | --- | --- |
| 1,000 | 3,900 ms, 5,386 read calls | 72 ms, 4,010 read calls |
| 6,000 | 22,325 ms, 32,282 read calls | 375 ms, 24,045 read calls |

How it is known: tested. `Haskoin.Store.BlockReadSpec` holds the read of
many to the read of each alone and to the read of its whole block, for
every settled transaction of the regtest chain at once and for random
lists with repeats, unknown ids and ids of the tip layer. The same
test holds the reads of a request, data and raw, to the reads of before,
which it keeps, for such lists, and counts one question to the pool for
any count of settled transactions.

### Short ids

Blockchain.info names a transaction by a number too (`txidindex`): the
first 53 bits of its id, 6 bytes and the 5 high bits of the seventh
(48 and 5: the low 53 bits of the number, `decodeTxKey`). Several transactions may share one; the routes answer
with all of them, in the order of their ids.

The file `txids` is sorted by the first 8 bytes of each id, so the
settled transactions of a short id are the records of one range of
those 8 bytes: the 7th from the masked byte to it with its 3 low bits
set, the 8th any. The table of first keys gives the blocks of the range,
one or two, in one read (`candidatesIn` of
`Haskoin.Store.Settled.Files.Txids`). Each candidate is then read as a
transaction by id is, its whole id hashed, and of two with one id the
later is kept (`shortIdTxs`). The pool and the tip layer answer first,
as they did; the settled ones that neither has get the spenders of the
tip layer and of the pool laid over them, as a transaction read by id.

How it is known: tested. `Haskoin.Store.SettledReadsSpec` reads the
short id of every transaction of 60 blocks of the tip layer, folds them
into the settled files, and reads them again: the answers are the same,
spenders of the pool included; a settled transaction answers what a read
by its id answers. `Haskoin.Store.Settled.Files.TxidsSpec` holds the
search of a range to a filter of every record, over random files whose
ids share their first bytes, with one read at most.

### The history of an address

A history in the settled files is a list of transaction numbers in the
record of the address, newest first. A number is the rank of its
transaction in the chain, so the order of the numbers is the order of
the store: by height, newest first, and by place in the block, last
first. The reader skips the offset on the numbers and reads only the
transactions of the page, for their ids
(`Haskoin.Store.Settled.Read.addressTxs`). One address skips by rank,
with the table of the blocks of its record. Several addresses join
their histories on the numbers, a piece of 4,096 numbers of each at a
time, and give each number once
(`Haskoin.Store.Settled.Read.History`): what the join holds is a piece
of each history, not the histories. The count of the transactions of
one address is the count in its record, with nothing read; of several,
the count of the distinct numbers of the join, with no transaction read
(`addressTxCount`). The tip layer adds its part to both, as before.

The reader used to give an id to every transaction of the offset, of
each address, then sort them all: a page at offset 50,000 read 50,100
transactions, and a count read every transaction of every address. A
key of the exact path ("Two scripts with one key") still reads its whole
record.

Measured with `bootstrap-chain address-read STORE 3`
(`bench-bootstrap/`), release build, on a made-up chain of regtest
(`bootstrap-chain busy FOLDER 310 5000`, bootstrapped with a margin of 1
block): one address has a transaction of every one of the chain, 1.55
million, and ten addresses share them, each paid by about a fifth. The
mean of three rounds, the files in the memory of the system, through
the queries of a request; the read calls are those of the process for
one round (`syscr` of `/proc/self/io`). The answers of both are the
same, compared by a digest of each.

| Question | One address, before | One address, now | Ten addresses, before | Ten addresses, now |
| --- | --- | --- | --- | --- |
| 100 at offset 0 | 2.0 ms, 205 | 2.1 ms, 207 | 30.1 ms, 2,026 | 6.2 ms, 244 |
| 100 at offset 1,000 | 21.8 ms, 2,206 | 2.0 ms, 208 | 408 ms, 22,055 | 7.1 ms, 242 |
| 100 at offset 10,000 | 199 ms, 20,230 | 2.1 ms, 208 | 4,826 ms, 202,459 | 7.4 ms, 243 |
| 100 at offset 50,000 | 1,021 ms, 100,354 | 2.1 ms, 208 | 16,004 ms, 1,003,050 | 24.8 ms, 285 |
| the count | 38,684 ms, 2,094,051 | 0.0 ms, 5 | 65,599 ms, 4,186,584 | 353 ms, 1,099 |

The whole run held 438 MB at most before.

How it is known: tested. `Haskoin.Store.Settled.ReadSpec` holds the
pages and the counts to a model of the history (every transaction of
the chain, its outputs and what it spends), on random chains whose
addresses share transactions, with keys listed for the exact path at
random, every offset and limit, zero and past the end included, starts
at and between transactions, one and several addresses with repeats,
and pieces of the join of 1 to 7 numbers so that short histories end
pieces. `Haskoin.Store.Settled.Read.HistorySpec` holds the join to a
sort, and `Haskoin.Store.Database.Query.SettledSpec` the cut of a page
between the layers to the cut of the joined list.

### Transactions

| Route | Source | Through |
| --- | --- | --- |
| `/transaction/{txid}`, `/transactions` | merged: pool, tip layer, settled files; spenders by rule 2 | `getTxData`, `getManyTxData` |
| `/transaction/{txid}/raw`, `/transactions/raw` | merged; settled ones from the node's block files, one read | `getManyTxBytes` |
| `/transaction/{txid}/after/{height}` | merged | `getTxData`, `getSpender` |
| `POST /transactions` | the pool and the nodes | not a read of the chain |

### Addresses

| Route | Source | Through |
| --- | --- | --- |
| `/address/{address}/balance`, `/address/balances` | merged: settled start plus delta, then the pool | `getBalance`, `getBalances` |
| `/address/{address}/unspent`, `/address/unspent` | merged (rule 4) | `getAddressUnspents`, `getAddressesUnspents` |
| `/address/{address}/transactions`, `/address/transactions`, `.../full` | merged (rule 5); `full` then reads each transaction | `getAddressTxs`, `getAddressesTxs`, `getManyTxData` |

The balances of many addresses (`/address/balances`, the Blockchain.info
balances, the balances of an xpub) look the settled ones up several at
once, read the deltas of the tip layer in one multi-get (`getBalances`
of `Haskoin.Store.Database.Query`) and ask the pool once. A list of
unspent outputs asks whether the tip layer spent its settled outputs in
one multi-get of `UnspentKey` (`getUnspents`). Both read one address, or
one output, after the other before. How it is known: tested.
`Haskoin.Store.SettledReadsSpec` holds the balances of random lists of
addresses, settled, of the tip layer, of both and of none, to the
balance of each alone, and the multi-get of unspent outputs to the read
of each.

### Extended public keys

| Route | Source | Through |
| --- | --- | --- |
| `/xpub/{xpub}`, `/xpub/{xpub}/balances` | merged balances of each derived address, behind the cache of Redis | `xPubBals` |
| `/xpub/{xpub}/unspent`, `/xpub/{xpub}/transactions`, `.../full` | merged lists of the used addresses | `xPubUnspents`, `xPubTxs` |
| `DELETE /xpub/{xpub}` | Redis | |

### Tokens (Bitcoin Cash)

| Route | Source | Through |
| --- | --- | --- |
| `/address/{address}/tokens` | the token indexes of the database, whole: the bootstrap fills them and no fold touches them ([tip-layer.md](tip-layer.md), "Tokens") | `getAddressTokens` |
| `/token/{category}/holders` | the same | `getTokenHolders` |
| `/token/{category}/unspent` | the same | `getTokenUnspents` |
| `/token/{category}/transactions` | the same | `getTokenTxs` |

### Blockchain.info

| Route | Source | Through |
| --- | --- | --- |
| `/blockchain/balance`, `/blockchain/multiaddr`, `/blockchain/rawaddr/{address}`, `/blockchain/unspent`, `/blockchain/export-history` | merged: the same functions as the routes of addresses and xpubs | `getBalances`, `getAddressesTxs`, `getAddressesUnspents`, `getManyTxData` |
| `/blockchain/rawblock/{block}`, `/blockchain/block-height/{height}` | merged; each block read once | `getBlock`, `getBlocksAtHeight`, `getBlockTransactions` |
| `/blockchain/latestblock`, `/blockchain/blocks/{milliseconds}` | merged | `getBlock`, `getBlocksAtHeight`, `getManyTxData` |
| `/blockchain/rawtx/{txid}`, `/blockchain/q/tx*` | merged, short ids too ("Short ids", above) | `getTxData`, `getNumTxData` |
| `/blockchain/q/getreceivedbyaddress`, `getsentbyaddress`, `addressbalance` | merged balances | `getBalance` |
| `/blockchain/q/addressfirstseen/{address}` | merged history, read to its oldest entry | `getAddressTxs` |
| `/blockchain/q/getblockcount`, `latesthash`, `bcperblock` | tip layer | `getBestBlock` |
| `/blockchain/unconfirmed-transactions` | the pool | `getMempool` |
| `/blockchain/q/addresstohash`, `hashtoaddress`, `addrpubkey`, `pubkeyaddr`, `hashpubkey` | none: computed from the request | |

### The others

| Route | Source |
| --- | --- |
| `/mempool` | the pool (`getMempoolPage`) |
| `/events` | Redis and memory |
| `/dsproof`, `/dsproof/{id}` | the double-spend proofs of the pool, in Redis, as the node shows them (`Haskoin.Store.Fleet.Proofs`) |
| `/health` | memory |
| `/dbstats` | RocksDB only: it says nothing of the settled files |
| `/`, `/swagger.yaml`, `/openapi.json` | the endpoint values of haskoin-core, from which warpy-server generates them |

### The counts

Of the 70 paths of the API reference (counted from the hand-written
`swagger.yaml` that the package had until the reference was generated):

| Source | Paths |
| --- | --- |
| merged: settled files, tip layer and pool | 49: 8 of addresses, 11 of blocks, 7 of transactions, 5 of xpubs, 18 of Blockchain.info |
| tip layer alone | 5: `/block/best` and its raw form, `getblockcount`, `latesthash`, `bcperblock` |
| the pool alone | 2: `/mempool`, `/blockchain/unconfirmed-transactions` |
| the double-spend proofs of the pool | 2: `/dsproof`, `/dsproof/{id}` |
| no read of the chain | 8: `/health`, `/events`, `/dbstats`, and 5 of `/blockchain/q` that compute from the request |
| the token indexes of the database | 4: the routes of tokens |

Of the 49 merged paths, one kind has a gap: the routes of blocks at a
height, which do not list blocks of other branches below the fold.

## What the settled files cannot answer

| What | Why | What is needed |
| --- | --- | --- |
| A block of another branch at a settled height | The settled files hold the main chain only (`main = true`). | Nothing, if the store accepts it: a store that imported every block from the genesis block saw the stale blocks its node had; a bootstrapped one did not. The block index of the database has every block of the files, stale ones included, but not their `BlockData`. |
| A transaction that was deleted or replaced before the end height | Neither the files nor the database keep them. | Nothing: since database version 22 no store keeps them; `getReplaced` comes from the pool, for 2,016 blocks. |
| `/dbstats` | It reports RocksDB. | A line for the settled files, if wanted. |
| An exact balance of a shared record | The start of a record is the sum of every script that writes into it. | See "Two scripts with one key". |

## Two scripts with one key

A record of `addresses` is named by 12 bytes of the SHA-256 of a script.
Nobody can find a second script for the key of a given one: 2^96
attempts. But anyone can make two scripts of his own that share a key:
2^48 attempts, a birthday search. Such two scripts share a record, whose
totals and lists are those of both.

**The keys of the exact path.** Every generation lists, in its manifest,
the keys whose record is not the history of one script (`exact-keys`,
`Haskoin.Store.Settled.Files.Manifest`):

- the keys that two scripts of the settled blocks share. The scan keeps
  the rest of the SHA-256 of each script, 20 bytes, beside its key in
  each funding record, and the address step compares them within each
  key (`Haskoin.Store.Settled.Files.Address.Pack`);
- the keys whose record holds a transaction whose id another
  transaction has (BIP 30, two pairs on Bitcoin): the history of an
  address gives an id once, and the count of the record counts both.

Every producer of a generation keeps the list. The bootstrap writes it
(above). A fold adds the keys that its blocks make shared: for each key
that its new outputs pay, it compares the hashes of the scripts of its
blocks with each other, and with the script of one output of the record
that the key already has, read in the files of the generation before it
(`sharedBy` of `Haskoin.Store.Settled.Read`; one transaction read for
each such key). A join keeps the list of the generation that it joins. A
key, once listed, stays listed.

**The rule** (`Haskoin.Store.Settled.Read`, "Two scripts with one key"):

1. A listed key is answered on the exact path from the start: every
   transaction of the record, with what it spends, and only what pays or
   spends the address asked. Its history, its count, its balance and its
   unspent outputs are counted from what is kept.
2. The record of any other key is the history of one script. Its history
   and its count are those of the record, once one of its outputs shows
   that the script is the address asked (`recordWitness`): an address
   that no settled block pays can have the key of one that a block pays,
   and then has no history.
3. A list of unspent outputs compares each output with the address asked,
   by its address and not by its key, and an output that pays another
   address sends the answer to the exact path.
4. The balance of a key that is not listed is the start of the record,
   with no transaction read.

How this is known: tested. A test joins the records of two addresses of
the regtest chain under one key, with a key function in which their
scripts collide, and lists the key: the history, the count, the balance
and the unspent outputs of each, and of both together, are those of the
naive index. The random chains of "The history of an address" list keys
at random, so every path meets every kind of history. The build lists a
key of two scripts and a key of two transactions of one id
(`PackSpec`, `AddressesSpec`), and `sharedBy` lists a key that new
outputs share, and one whose record is of another script.

What is left:

- The balance of an address that no settled block pays, with the key of
  one that a block pays, is the balance of the other, as before: rule 4
  reads no transaction.
- A fold lists no key for a transaction of its blocks that has the id of
  a settled one. Since BIP 34 no chain makes one: a coinbase holds its
  height, and BIP 30 refuses an id whose outputs are not all spent. A
  chain without BIP 34, such as a regtest that turned it off, could.

## What comes from haskoin-indexer

haskoin-indexer (MIT, the same authors) wrote these readers for its own
server. Taken as they are, with their module names changed:

| Store | haskoin-indexer | Change |
| --- | --- | --- |
| `Haskoin.Store.Settled.Read.Index` | `Haskoin.Indexer.Settled.Index` | none |
| `Haskoin.Store.Settled.Read.Confirmed` | `Haskoin.Indexer.Settled.Confirmed` | none |
| `Haskoin.Store.Settled.Read.Txs` | `Haskoin.Indexer.Settled.Txs` | undo data decoded by `decodeUndo` of `Haskoin.Store.NodeFiles` |
| `Haskoin.Store.Settled.Read.Blocks` | `Haskoin.Indexer.Settled.Blocks` | none |
| `Haskoin.Store.Settled.Read.Addresses` | `Haskoin.Indexer.Settled.Addresses` | outputs compared by address, the key function a parameter |
| `Haskoin.Store.Settled.Read` | `Haskoin.Indexer.Answers` | without its tip layer and its mempool; a `Want` instead of its limits; the exact path |

The files they read were taken by the bootstrap
(`Haskoin.Store.Settled.Files.*`). The places of `blocks.dat` name the
node's block files, which the readers open where they are, as
haskoin-indexer opens a node's.

## How it is known

| Claim | How |
| --- | --- |
| The readers give what a naive index of the chain gives | tested on the regtest chain of the test data, every block, transaction, output and address, and sampled for 100 random pages of 1 to 3 addresses (`Haskoin.Store.Settled.ReadSpec`, 5 seconds) |
| Every route of a bootstrapped store answers as a store that imported every block from the genesis block | tested against both nodes, with three blocks in the tip layer (`Haskoin.Store.SettledApiSpec`). `expectedDifference` of the spec still excuses the routes `/token/{category}/...` and `/address/{address}/tokens` on Bitcoin Cash Node, a rule of a time when the bootstrap wrote no tokens: the bootstrap fills the token indexes now, and the excuse has not been tested to be needless |
| A store that took over from a bootstrap, then followed a spend of a settled output and a reorganisation, answers as a store that imported every block | tested against both nodes (`Haskoin.Store.EndToEndSpec`) |
| A shared record is answered as the rule says | tested, see "Two scripts with one key" |
| A page of a history and a count of transactions are what the store gave when it read every transaction | tested, see "The history of an address" |

The routes compared are those of the blocks, transactions and addresses
of the chain of the node (every one of each), with pages that cross the
fold height, and the routes of Blockchain.info, of the mempool and of the
token categories. Not compared: the xpub routes (the chain has no wallet
of an xpub), `/events`, `/health`, `/dbstats` (not answers of
the chain), and `POST` routes.

## What is not written

- The readers outside of a request (`chainRead`, used by the importer
  and by the web server before it has a view of the fleet tip) read the
  database alone.
