# Importing a block in stages

How the store writes a block from its node into its database, and why it does so in four stages. Read it to
change the import or to understand its cost. The code is `Haskoin.Store.Logic` (`importBlock`, and
`revertBlock` for the way back) and `Haskoin.Store.Database.Writer` (the read cache and the reads ahead). The
follower that calls them is in [node.md](node.md).

## In short

Written the simple way, a full block takes many seconds while the disk and half the cores sit idle: the time
goes into tens of thousands of small reads made one at a time. So a block goes through four stages: work out
what the block alone tells, read what it needs many keys at a time, apply the rules in memory, and write every
change at once. Balances and spenders change without being read. The store checks no rule of the network: the
node judged the block, so the indexes read nothing to check it. The cost: a balance that recent blocks changed
takes a few microseconds more to read, and a block that breaks what the node promises is promised only that it
is written whole or not at all.

The database holds the chain and nothing else. The mempool is the pool in Redis
([fleet-mempool.md](fleet-mempool.md)), so the import never meets an unconfirmed transaction. When the tip
moves past a block, the pool gives way to it in the same step ([fleet-mempool.md](fleet-mempool.md), "In one
step").

## Words used here

The shared words (store, node, the chain, the pool, the tip) are in
[README.md](README.md).

| Word | What it means here |
| --- | --- |
| **the rules** | The code that says what a block changes in the database: outputs made and spent, balances, the indexes of addresses. |
| **batch** | All the changes of one block, collected in memory and then written to RocksDB together: all of them or none. |
| **stage** | One of the four steps of an import: prepare, read ahead, apply, write. |
| **multi-get** | One call to RocksDB that reads many keys. |
| **read ahead** | To read with multi-gets, before the rules run, the keys that the rules will ask for. |
| **read cache** | What a batch has read from the database, kept in memory until the batch is written. It remembers "not there" too. |
| **spender** | The transaction and input that spend an output. Each spent output has a key of its own: the place in the chain of its transaction and its number. The value is the place of the spending transaction and the number of its input. |
| **number** | How many transactions come before a transaction in the chain. A block stores the number of its first transaction (`first`). See [architecture.md](architecture.md#the-number-of-a-transaction). |
| **span** | A run of 65,536 numbers. The history of an address is one row for each span. |
| **entry** | One transaction in the history of an address: the low bits of its number and the amounts that it paid to the address and spent from it. |
| **merge record** | A note in RocksDB that says how a value changes ("5,000 more"), not what it becomes. Writing one needs no read. |
| **merge operator** | The function that RocksDB runs to turn a value and its merge records into the new value. |
| **compaction** | RocksDB's own tidying of its files, in the background. |
| **write-ahead log** | The file where RocksDB puts a batch first. A batch that is in it is written. |
| **memtable** | A table that RocksDB keeps in memory, where new keys go before they reach a file. |
| **revert** | To take the newest block out of the database again, as a reorganisation needs. |
| **orphan** | A block that spends an output which the import cannot find. It is refused. |

## The problem

Importing one read at a time is slow: one thread reads, keys already read are read again, and a disk serves
many random reads at once much faster than one at a time. So the design reads less, reads each key once, and
reads many keys at once.

## The stages

### 1. Prepare

The store works out what the block alone tells, on all cores
(`prepareBlock`). For each transaction:

- it serialises the transaction once without its witness, hashes those
  bytes, and keeps their length;
- if the transaction has a witness, it serialises it once more for its
  full length;
- it works out the address of each output.

The number of the first transaction of the block is the `first` of its parent plus the count of the parent
(0 for the genesis block). The import reads the head of the parent for it, and gives each transaction its number
from that, in the order of the block.

The size and weight of the block are sums of those lengths. This stage also works out the order of the
transactions from the hashes: each is applied after those it spends. Bitcoin blocks already come in such an
order. Bitcoin Cash orders them by hash, so they must be sorted.

### 2. Read ahead

What a block reads is known before any rule runs: the outputs that it
spends and does not make itself (`readAheadBlock`). An output that one
transaction of the block makes and another spends is not in the
database. The rules find it in the batch.

The keys are cut in pieces, and each piece is one multi-get. Eight
multi-gets run at a time for each core. A multi-get does not hold a core
while it waits for the disk. So when the disk has to be read, four cores
have 32 reads in flight, where there was one.

The answers go into the read cache, those that say "not there" too.

### 3. Apply

The rules run one transaction after another. When they ask the batch for
an unspent output, the batch looks in three places, in this order:

1. the changes that the batch has made so far;
2. the read cache;
3. the database, and then it remembers the answer.

The changes come first, so the cache can never hide one. A key that was
not read ahead is read when it is asked for. So reading ahead is never
needed to be right: it only moves the reads to where they can be done
together.

The database does not change while a batch is open. The block store is
its only writer, and it writes one batch at a time.

### 4. Write

The batch is one write to RocksDB's write-ahead log. That is what makes
a block all or nothing.

1. The keys and values are serialised on all cores, into buffers of
   256 KiB. Each key gets a header of 17 bytes, then the key, then the
   value.
2. RocksDB is handed one buffer in one call (`writePacked` of the
   RocksDB binding): some forty calls for a block.

The alternative is one call per key. Each call gives up a core of the program and must win one back, which
costs most when the store is busy. Only a batch of fewer than 256 keys is handed over key by key.

## Balances and spenders, without a read

A block changes the balance of every address that it pays or spends
from. It also notes the spender of every output that it spends. Reading
the balances and the spenders only to write them back was most of the
reads of a block on a store of mainnet.

So the block writes how they change, and reads neither.

- **A balance** gets one merge record with the differences. A block that
  pays 5,000 satoshis to an address writes: 5,000 more confirmed, one
  more unspent output, one more transaction. All that a block does to an
  address is summed into that record.
- **A history** gets one merge record for each address and span that the block touches: the entries of the
  block, sorted by number. The writer holds the histories of a batch in a table of two kinds of value, as it
  does the balances. A row that the batch holds whole takes the entry into its value. Otherwise the entry joins
  a list of pending entries, written as one merge record, and nothing is read. The entries of one number are
  summed: a transaction that pays an address twice has one entry.
- **A spender** is a put of the key of its output, which no other spend
  touches: there is nothing to read and nothing to merge.
- **RocksDB works out the balances** when they are read, and when a
  compaction brings the records and the value together. It uses a merge
  operator written in C (`Haskoin.Store.Database.Merge`). The operator of a history puts the records in front of
  the value, and a record is sorted newest first: the numbers of a block are above those of every block before it.
- **A revert reads.** Taking a block out checks that nothing goes below
  zero, and deletes a balance that goes back to nothing. It reads the rows of the histories of the spans of the
  block, one or two for each address, drops the entries at or after the `first` of the block, and writes the
  rows whole (or deletes a row that is empty). It deletes the `number` row of the block.

The cost: a reader pays a few microseconds for a key whose merge records are not compacted yet. The formats
are in the Haddock of `Haskoin.Store.Database.Merge`.

## What the indexes do not check

The store validates nothing. The node that it follows judged the blocks it imports ([node.md](node.md)): no
stage runs the rules of the network, and the store keeps no state of them. So the rules of the indexes can take
it that the transactions of a block are valid:

- every output that the block spends is unspent in the chain, or made by
  a transaction of the block itself;
- no output is spent twice.

An import that checked that itself would read the database for every
input, and blocks whose inputs mostly spend outputs of the same block would
look in the database for outputs that are not there. So:

- **No spender of the chain is read.** A spender is a put of a key of
  its own.
- **An output that the block makes is not read from the database.**
- **Only a coinbase is looked up in the chain**, in case it is confirmed already (two coinbases of 2010 are
  duplicates: the later one takes the place of the earlier). A transaction with an input cannot be confirmed
  twice, since its input is spent.

A block that breaks the assumption is promised one thing: it is written
whole or not at all. It is still refused whenever the import cannot read
what it needs:

- An input that does not exist, that the chain has spent, or that an
  earlier transaction of the block spent, is not there to read. The
  block is an orphan (`Orphan`). For the follower that means that the
  store's coins are not the node's chain: it stops, and only a new
  bootstrap mends them ([node.md](node.md), "What stops the store").
- A transaction that spends one output twice stops the batch when it
  comes to spend what it just spent. That look is in memory.

## What stays

Everything that keeps the store's own data right:

- **The unspent outputs that the block spends** are read. Their values,
  scripts and positions make the balances and the address indexes.
- **The order of the transactions**, as in stage 1.
- **Reverts** check all that they did. A reverted block's transactions
  leave the database. The move of the fleet tip that abandons the block
  takes out of the pool what spends its outputs, and the keeper reads
  its node's mempool again, where the node took them back
  ([fleet-mempool.md, "When the tip moves"](fleet-mempool.md#when-the-tip-moves)).
- **That the block builds on the best block.** This is about the store's
  own chain, not about the block.

## The benchmark

`haskoin-store-bench import` builds a database with a million unspent outputs at half a million addresses,
closes it so RocksDB writes table files, and imports blocks into it as the store does. A block has 3,500
transactions, 7,000 inputs and 7,000 outputs. Some blocks spend outputs spread over the set. Others are
chains, where three inputs in four spend an output of the same block, as on mainnet. It prints the time of each
stage. `haskoin-store-bench merge` measures the cost of reading a balance whose merge records are not
compacted.

## Implementation choices

- **Hash tables.** `Haskoin.Store.Database.Table` hashes the bytes that the keys of a batch already hold,
  instead of using a generic hash.
- **Serialising the batch.** Each core serialises its share into a few large buffers.
- **Threads bound to cores.** Each thread starts on a core of its own: work of a few milliseconds split over
  threads gains little if the threads must find a core.

The specs are `Haskoin.Store.LogicSpec`, `Haskoin.Store.Database.WriterSpec` and
`Haskoin.Store.Database.MergeSpec` ([testing.md](testing.md)). `Haskoin.Store.Database.HistorySpec` checks the
rows of the histories and the cut of a revert.
