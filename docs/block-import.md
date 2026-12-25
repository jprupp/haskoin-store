# Importing a block in stages

How the store writes a block from its node into its database, and why it does so in four stages. Read it to
change the import or to understand its cost. The code is `Haskoin.Store.Database.Logic` (`importBlockAt`, and
`takeBack` for the way back) and `Haskoin.Store.Database.Step` (`blockStep`, what a block adds). The follower that
calls them is in [node.md](node.md). The database itself is in
[architecture.md](architecture.md#the-database-a-folder-of-flat-files).

## In short

Written the simple way, a full block takes many seconds while the disk and half the cores sit idle: the time
goes into tens of thousands of small reads made one at a time. So a block goes through four stages: work out
what the block alone tells, find where the outputs that it spends are, apply the rules in memory, and put all
the changes on the database at once. Balances and spenders change without being read. The store checks no rule
of the network: the node judged the block, so the indexes read nothing to check it. The cost: a balance that
recent blocks changed takes a few microseconds more to read, and a block that breaks what the node promises is
promised only that it is written whole or not at all.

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
| **step** | All the changes of one block to every table of the database, made in memory and then put on the recent layer in one move: all of them or none. |
| **stage** | One of the four steps of an import: prepare, find, apply, push. The metrics of [monitoring.md](monitoring.md#statsd) name them `prepare`, `prefetch` and `read_unspents` (find), `apply` and `write` (push). |
| **recent layer** | The newest steps, 100 to 116 at the tip and never more than 232, held in memory over the files of the database ([architecture.md](architecture.md#the-database-a-folder-of-flat-files)). |
| **view** | The database as of one block: the files of one manifest and the layer at that block. It does not change. |
| **spender** | The transaction that spends an output. The `spenders` table has one slot of 8 bytes for each output, by its number, which holds the number of the spending transaction. A slot of all ones is unspent. |
| **number** | How many transactions come before a transaction in the chain. A block stores the number of its first transaction (`first`). See [architecture.md](architecture.md#the-number-of-a-transaction). |
| **span** | A run of 65,536 numbers. The history of an address is one row for each span. |
| **entry** | One transaction in the history of an address: the low bits of its number and the amounts that it paid to the address and spent from it. |
| **combine** | The function that joins two records of one key, the older and the newer, into one: for a balance, the sum ("5,000 more"). A block writes how a value changes, not what it becomes, so it reads nothing. |
| **take back** | To drop the newest block from the database again, as a reorganisation needs. |
| **orphan** | A block that spends an output which the import cannot find, or that is spent already. It is refused. |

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
(0 for the genesis block), and the number of its first output follows in the same way. The import gives each
transaction its number from `first`, in the order of the block.

The size and weight of the block are sums of those lengths. This stage also works out the order of the
transactions from the hashes: each is applied after those it spends. Bitcoin blocks already come in such an
order. Bitcoin Cash orders them by hash, so they must be sorted.

The store then reads the block's undo record in the node's files. It holds the amount, script and address of
every output that the block spends, so no unspent output is read from the database.

### 2. Find

The block spends outputs that it does not make itself. For each, the store finds where it is: the number of the
transaction that made it, and the number of the output (`findSources`). It looks the id up in the `txids` index,
and its record in `txs` confirms it and gives its outputs, in the newest view, on all cores. An output that one
transaction of the block makes and another spends is not looked for: the rules find it in the block.

### 3. Apply

The rules run in memory (`blockStep`). They are given the block, the undo record and the places found, and return
the step. They read nothing and write nothing. Each key comes once in a step: what the block does to it is worked
out first, with the same sums as the combines of the files.

One thread puts each spent output in its place, which is short. The records are most of the work, and all cores
make them. Each core takes some of the transactions and deals what they do to addresses into 64 shards, by the
hash of the address. Then each core takes some of the shards: all that the block does to one address is in one
shard, so no shard needs another.

An input whose output was not found, or whose slot in `spenders` names a spender already, is an orphan.

### 4. Push

The step goes on the recent layer in one move (`pushStep`). That is what makes a block all or nothing. A
reader that holds an earlier view does not see it, and a reader that takes a view later sees all of it. Nothing
is written to a file by the import: the settler thread folds the oldest steps into the files later, off the path
of the import, and each fold ends with a new manifest.

A store that catches up may push faster than the settler thread writes. So `pushStep` waits while the layer
holds 232 steps, twice those that make a fold due, until a fold has taken some. The import holds no view and no
lock while it waits, so requests and the fold go on. A store at the tip comes to it only if one fold or join lasts
for 116 blocks more: about 19 hours at ten minutes a block, and about two hours at one minute (Bitcoin Cash from
May 2027). The time of the wait counts as `store.block_write`. If the settler thread finds a damaged file, the store
stops, and the wait ends with it.

The database does not change while a step is made. The follower's thread is the only writer, and it pushes one
step at a time.

## Balances and spenders, without a read

A block changes the balance of every address that it pays or spends from. It also notes the spender of every
output that it spends. Reading the balances and the spenders only to write them back was most of the reads of a
block on a store of mainnet.

So the block writes how they change, and reads neither.

- **A balance** gets one record with the differences. A block that pays 5,000 satoshis to an address writes:
  5,000 more confirmed, one more unspent output, one more transaction. All that a block does to an address is
  summed into that record. Joining it with an older one is a sum (`Haskoin.Store.Database.Records`).
- **A history** gets one record for each address and span that the block touches: the entries of the block,
  sorted by number. The entries of one number are summed: a transaction that pays an address twice has one
  entry. Joining a newer row with an older one puts the newer entries in front, since the numbers of a block
  are above those of every block before it.
- **A spender** is a fill of the slot of its output, which no other spend touches: there is nothing to read.
  The slots of the outputs a block makes are empty until a later block spends them.
- **The balances are worked out** when they are read, from the record in the files and the records of the steps
  of the layer, and when a fold or a join writes the files anew. The same function does both.

The cost: a reader pays a few microseconds for a key that the layer holds records of.

## What the indexes do not check

The store validates nothing. The node that it follows judged the blocks it imports ([node.md](node.md)): no
stage runs the rules of the network, and the store keeps no state of them. So the rules of the indexes can take
it that the transactions of a block are valid:

- every output that the block spends is unspent in the chain, or made by
  a transaction of the block itself;
- no output is spent twice.

An import that checked that itself would read the database for every input. So:

- **No spender of the chain is read.** A spender is a fill of a slot of its own.
- **An output that the block makes is not looked for in the database.**
- **A coinbase is not looked up in the chain.** Two coinbases of 2010 have the id of an earlier one. A step adds
  them like any transaction, and a lookup of an id takes the highest number, as the bootstrap does. Those blocks
  are deep under every bootstrap, so no import meets them.

A block that breaks the assumption is promised one thing: it is written
whole or not at all. It is still refused whenever the import cannot find
what it needs:

- An input that does not exist, or that the chain or an earlier transaction of the block has spent, gives an
  orphan, and the error names the output (`OrphanInput`). For the follower that means that the store's coins are
  not the node's chain: it stops, and only a new bootstrap mends them ([node.md](node.md), "What stops the store").
- A block whose undo record the node's files do not hold, or that does not fit the block, is refused, and the error
  says what is wrong with it (`UndoNotRead`).

## What stays

Everything that keeps the store's own data right:

- **The coins that the block spends** are read, in the undo record. Their values, scripts and positions make the
  balances and the address indexes.
- **The order of the transactions**, as in stage 1.
- **Taking back** drops a block's step whole. The block's transactions leave the database, and so do the changes
  to balances and histories. It reads no file, not the node's, so it works also when the node has forgotten the
  block. The block is kept in memory, with the ids of its transactions, for the views of the fleet until the
  store stops. The move of the fleet tip that abandons the block takes out of the pool what spends its outputs,
  and the keeper reads its node's mempool again, where the node took them back
  ([fleet-mempool.md, "When the tip moves"](fleet-mempool.md#when-the-tip-moves)). A block more than 100 blocks
  deep cannot be taken back: the store builds its database again ([architecture.md](architecture.md#a-reorganisation)).
- **That the block builds on the best block.** This is about the store's own chain, not about the block.

## The benchmark

`haskoin-store-bench import` (`bench/Import.hs`) imports blocks of 3,500 transactions, 7,000 inputs and 7,000
outputs into a database that already holds a million unspent outputs at half a million addresses, and prints the
time of each stage. Some blocks spend outputs spread over the set. Others are chains, where three inputs in four
spend an output of the same block, as on mainnet.

## Implementation choices

- **Threads bound to cores.** Each thread starts on a core of its own: work of a few milliseconds split over
  threads gains little if the threads must find a core.
- **Reads on all cores.** The reads of stage 2 are split over the cores (`onAllCores`).

The specs are `Haskoin.Store.LogicSpec`, `Haskoin.Store.Database.StepSpec` and `Haskoin.Store.Database.CombineSpec`
([testing.md](testing.md)). `Haskoin.Store.Database.HistorySpec` checks the rows of the histories.
