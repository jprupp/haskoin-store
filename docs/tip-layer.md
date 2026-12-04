# The tip layer

What is in the database once the history is in flat files, and how is an
answer made from both?

## In short

A bootstrap writes the history of the chain into flat files, the settled
files ([bootstrap.md](bootstrap.md)). They are fast to write and to read,
and a block cannot change them.

So the database keeps what changes:

- the unspent outputs of the whole chain;
- the indexes of the last thousand blocks or so, the **tip layer**;
- the tokens, the block index, and a few numbers.

An answer about an address, a transaction or an output is made from both:
the settled files, with the tip layer on top. Once a day the oldest blocks
of the tip layer are moved into the files: a **fold**.

This page says what each key of the database means, the rules that a
reader follows to join the two, and what the import, the revert and the
fold write. The rules are pure functions,
`Haskoin.Store.TipLayer.Rules`, and the code that writes the database
follows them.

**Status.** Each part says whether it is written. "What is not written"
lists the rest.

## Words used here

| Word | What it means here |
| --- | --- |
| **settled files** | The flat files with the history up to the fold height. |
| **fold height** | The height of the last block that the settled files hold. `F` below. |
| **settled block** | A block at or below the fold height. |
| **tip block** | A block above the fold height, on the store's chain. |
| **tip layer** | The keys of the database that tip blocks wrote. |
| **overlay** | A key of the tip layer that changes what the settled files say: a spender of a settled output, a difference to a settled balance. |
| **delta** | The difference that the tip blocks make to a balance. |
| **fold** | Moving the oldest tip blocks into the settled files. |
| **generation** | One state of the settled files: a number, a fold height and the files that hold the history up to it. Each fold makes the next one. |
| **fold depth** | How many blocks the tip layer always keeps: 144 by default, 100 at least (`D`). |
| **view** | The database as it was at one block ([concurrency.md](concurrency.md)). |

## Starting from a bootstrap

Written (`Haskoin.Store.TipLayer.Start`), and tested against Bitcoin Core
and Bitcoin Cash Node (`TipLayer.StartSpec`): the hash of the coins that
the store carries, and the coins of its database, are the node's after
spends of settled outputs and a reorganisation.

A bootstrap leaves no best block in the database. The first start of a
store sees that, and the hand-over file in the folder of the settled
files (`DIR/NET/settled`), and **takes over** in one batch:

1. The best block is the block of the end height, `S`.
2. The record of that block is written, from `blocks.dat` and the block
   files. The store reads it to know its own height.
3. `SettledKey` says: generation 0, fold height `S`.
4. The state that the rules carry after `S` is written. On Bitcoin there
   is none. On Bitcoin Cash it is the state of the adaptive block size
   limit, worked out from the size of every settled block.
5. The running hash of the coins after `S` is written, from the file
   `coinhash` that the bootstrap now leaves beside the hand-over. The
   commitment of the hand-over is what that hash comes to, and cannot be
   carried on.

Then the store waits until its node has synced the headers up to `S`
(`awaitsHeaders` in the block store). Before that it asks no peer for a
block and reverts nothing: it could not tell whether `S` is on the best
chain. The headers are not written by the bootstrap or by the take-over:
the header database belongs to haskoin-node, which syncs it from its
peers.

The blocks above `S` that the block files already hold are connected
from the files, and the others come from the peers. Each goes through
the validated import, as any block.

A store that follows a node (`--node-rpc`) waits for no headers: it walks
from `S` along the node's best chain ([node.md](node.md)). A store that
shares the node's files takes each block above `S` from them, and
records its places there; the bootstrap named the places of the blocks
up to `S` only, since the node had not flushed the others
([shared-files.md](shared-files.md)).

A hand-over whose block is not on the best chain of headers is a
reorganisation below the fold height: see "Reorganisations".

## Which layer holds what

A block is settled when its height is at or below `F`. The block **at**
`F` is settled.

| Fact | Where it is |
| --- | --- |
| A transaction, with its inputs and outputs | the layer of its block |
| An entry of the history of an address | the layer of the block of the transaction |
| The spender of an output | the layer of the block of the **spending** transaction |
| An unspent output, for validation (`UnspentKey`) | always the database |
| An unspent output, in the list of its address | the layer of the block that **made** it |
| A balance | the settled files, plus a delta in the database |
| A block (`BlockKey`, `HeightKey`) | the layer of the block; the block at `F` is in both |

## The keys of the database

| Key | Before | Now |
| --- | --- | --- |
| `UnspentKey` | every unspent output | every coin of the nodes: not an output that can never be spent, nor one of the genesis block, as a bootstrap writes them. The value holds the height of the block that made the output, the position of the transaction in that block, the amount and the script. |
| `TxKey` | every transaction | the transactions of tip blocks |
| `AddrTxKey` | every transaction of every address | those of tip blocks |
| `AddrOutKey` | every unspent output of every address | the unspent outputs that tip blocks **made** |
| `SpenderKey` | the spender of every spent output | the spenders that are in tip blocks, whatever block made the output |
| `BalKey` | the balance of an address | its delta since `F` |
| `SpentKey` (new) | | each output that a tip block spends, as it was: the place of the transaction that made it |
| `SettledKey` (new) | | the generation, the fold height and its block |
| `BlockKey`, `HeightKey` | every block | the blocks from `F` up |
| token keys | everything | everything: tokens are not folded |

## The five rules of a reader

These are what the API follows (`balanceOf`, `unspentOf`, `historyOf`,
`spenderOf`).

1. **One generation.** A request takes its view of the database, reads
   `SettledKey` **from that view**, and reads the files of that
   generation and no other. The fold height of the answer is the one of
   that key.

2. **Spenders: the tip layer first.** The spender of an output is the one
   under `SpenderKey` if there is one. Otherwise it is the one of
   `spenders.dat`, if its number is below the count of transactions of
   the generation (`settledSpender`). Otherwise there is none. A spend of
   a settled output by a tip block is only in the database: the settled
   entry of that output is never deleted and never changed by an import.

3. **Balances: settled plus delta.** Each of the five numbers of a balance
   is the settled number plus the number under `BalKey`, modulo 2^64
   (`mergedBalance`). An address without a settled record counts from
   zero. An address without a key has a delta of zero. A delta can be
   "negative": an address that only lost coins since `F` has the two's
   complement of what it lost. The sum is never negative.

4. **Unspent outputs of an address.** Newest first: the entries of
   `AddrOutKey`, then the unspent outputs of the settled record
   **without** those that have a spender under `SpenderKey`
   (`mergedUnspent`). The same test, cheaper when the outpoint is known:
   the output is still under `UnspentKey`. The count of the list needs no
   read of it: it is the `utxo` of the balance.

5. **History of an address.** Newest first: the entries of `AddrTxKey`,
   then the history of the settled record (`mergedHistory`). No
   transaction is in both. The order is by height, then by position in
   the block, on both sides: every tip entry is above every settled one.
   A page that starts in the tip layer goes on in the files.

A transaction is read from the layer of its block: `TxKey` first, then
the files. The spenders of its outputs follow rule 2 in both cases.

How this is known: sampled. `Haskoin.Store.TipLayer.RulesSpec` builds a
random chain, a naive index of all of it, and the two layers for a random
fold height, with random reverts and folds on the way. The balance, the
unspent outputs and the history of every address, and the spender of
every output, must be those of the naive index.

## What the import writes

`Haskoin.Store.Logic.acceptBlock`, for a block above `F` (`connectTx`).
For each transaction:

- Each output that it makes: `UnspentKey` if it is a coin of the nodes
  (`storeCoin`), `AddrOutKey`, and a merge to `BalKey` (amount, one
  unspent output, amount received). An output that can never be spent
  has no address, so it has no `AddrOutKey` either.

  How this is known: tested. A store that took over from a bootstrap and
  imported the blocks above it has `UnspentKey` key for key, value for
  value, as a store that imported the whole chain (`TipLayer.FoldSpec`).
- Each output that it spends, read from `UnspentKey`:
  - `UnspentKey` is deleted;
  - `SpenderKey` gets the spender (a merge);
  - `SpentKey` keeps the place where the output was made;
  - `AddrOutKey` is deleted **only if a tip block made the output**: the
    height in the value of `UnspentKey` says so. A settled output has no
    such key, and its entry in the files stays;
  - `BalKey` gets a merge: less the amount, one unspent output less.
- Each address that it touches: `AddrTxKey`, and a merge of one
  transaction to `BalKey`.
- `TxKey`, with the outputs that it spends as before.

The import reads nothing else. It never reads the record of a transaction
of an earlier block, so it needs none below `F`.

## What the revert writes

`Haskoin.Store.Logic.disconnectBlock`, for the best block when it is above
`F` (`disconnectTx`). It is the import backwards:

- The outputs that the block spent come back under `UnspentKey` from the
  record of the spending transaction (amount and script) and from
  `SpentKey` (the place). The record of the transaction that made them is
  not read: it may be settled.
- `AddrOutKey` comes back only for an output that a tip block made.
- `SpenderKey` and `SpentKey` of those outputs are deleted.
- Each `BalKey` is read, gets the negation of what the import merged,
  modulo 2^64, and is written whole, or deleted when all five numbers
  are zero.

The revert of the block at `F` is refused (`BelowFold`): see
"Reorganisations".

## The fold

**Written**: the pure rule (`foldTo`), the files
(`Haskoin.Store.Settled.Fold`, adapted from haskoin-indexer), the batch
of the database (`Haskoin.Store.TipLayer.Fold`), and the call from the
block store after each block that it connects (`foldIfDue`).

How it is known: tested.

- A database folded from one height to another has the bytes, in every
  column family of the chain, of a database taken over at the second,
  for every pair of heights of a small chain (`TipLayer.LogicSpec`).
- A store that took over from a bootstrap of a regtest chain and folded
  105 blocks, with 289 payments, has `blocks.dat`, `txs.dat` and
  `spenders.dat` byte for byte as a bootstrap to the new fold height,
  the same ids, and for each address a record that joins to the base
  record of that bootstrap (`TipLayer.FoldSpec`).
- On the files of Bitcoin Core and of Bitcoin Cash Node, two folds one
  on the other give the files of bootstraps to the two heights, the
  second with the recent files of the first merged in. After the second,
  the spenders that it wrote in place in the first generation's part of
  `spenders.dat` read as none for a reader of the first (the same spec).
- A fold stopped after each of its six steps leaves, after the clean-up
  of a start, the files of before, and folds again to the same result.
  A fold stopped after its batch and before the deletion of the journal
  leaves, after a start, the files of the new generation (the same
  spec).
- A running store folds while it follows Bitcoin Core and Bitcoin Cash
  Node over 1,200 blocks, and its coins are still the node's
  (`TipLayer.StartSpec`).

**Measured** on a made-up chain (`bootstrap-chain FOLDER 450 3000`, then
`bootstrap-chain fold-prepare` and `bootstrap-chain fold STORE 144`, in
`bench-bootstrap/`): a fold of 144 blocks of 3,000 transactions each,
432,000 transactions, 864,000 inputs and 1.3 million outputs, each to an
address of its own, took 197 seconds with a release build, on the
development machine under a load of other builds. The process peaked at
4.3 GB resident; the heap of Haskell at 1.45 GB live and 3.1 GB in use,
and 35% of its time was the collector. The batch and the facts of the
fold are held in memory whole.

Folds of 6 blocks in a row (`bootstrap-chain fold STORE 6`, one process
each, on the same chain from the same fold height): 5.5 to 10.4 seconds
each, 0.36 to 0.45 GB resident at the peak. The recent files grew by
2 MB a fold, to 27 MB after twelve, with no growth in the time that the
noise of the machine shows: the cost of a fold is in its blocks, about
1.3 seconds a block of 3,000 transactions, as for 144. A join of 63 MB
of base and 27 MB of recent files (`bootstrap-chain join STORE`) took
2.9 seconds and 0.73 GB; the folds after it took as long as before.

**Extrapolated, not measured**: a fold of 6 blocks of mainnet Bitcoin
takes about 8 to 10 seconds and half a gigabyte, beside the block store,
plus the writing of up to 256 MiB of recent files. A join on mainnet
reads and writes the 67 GB of base files; haskoin-indexer measured one to
two minutes for the same code, and this store has not measured it at
that size.

**Extrapolated, not measured**: a fold of 144 blocks of mainnet Bitcoin
has about as many transactions, inputs and outputs, and fewer addresses,
so about three to four minutes and 4 GB, plus the reads of a database
that does not fit in memory, which this chain's did. A store on a machine
of 8 GB has little room left: writing the batch in parts, or the facts as
they are made, is the next step if that is a problem.

A fold is due when `min(own best, fleet tip) - F >= D + N`. It moves
the blocks `F+1 .. F+N`. So the tip layer holds between `D` and `D + N - 1`
blocks, and a view that a request can hold is never of a block that a
fold moves.

A store that shares its node's files folds a block only once the node
has flushed its places: until then the node may write other blocks over
them after a crash, and a settled place is never mended. A fold that is
due and finds such a block waits, says so in the log, and is weighed
again after the next block; the tip layer holds the blocks of one
interval between the node's flushes more, about an hour
([shared-files.md](shared-files.md)). How this is known: tested on both
nodes (`SharedNodeSpec`).

Both are options of the store (`SettledConfig`, `settledConfig`):

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--fold-depth` | `FOLD_DEPTH` | 144 | `D`: the deepest reorganisation that the store follows. 100 at least: a store refuses to start with less. |
| `--fold-every` | `FOLD_EVERY` | 6 | `N`: the blocks that one fold moves, so a fold about every hour. 1 at least. |

Why 144 and 6: a reorganisation of more than a day of Bitcoin is an
event that warrants stopping the store and making a new bootstrap; a
small tip layer is a small database, and a fold of 6 blocks is short.
Why 100 at least: a reorganisation of 100 blocks must be followed.
How this is known: tested (`TipLayer.FoldSpec` for the check of the
options; `TipLayer.StartSpec` for a reorganisation of `D` blocks
followed and one of `D + 1` refused, with `D` = 100 and `N` = 10).

**The block store does not wait for a fold.** Steps 1 to 5, and the
plan of the batch of step 6 (`planFold`), run in a thread of their own
(`prepareFold`): they read only blocks a fold depth below the tip, which
no import and no revert changes. The block store goes on importing
blocks, and requests go on being answered from their views. When that
thread is done, the block store writes the batch at its next block or
clock tick (`finishFold`, which reads each balance as it is then), and
steps 6 and 7 take a few seconds of its loop. A generation above the
current one is never retired while its files are being made.

In this order, from generation `G` to `G+1`:

1. Write a journal: `G+1`, and the settled outputs whose spender step 3
   writes in place.
2. Add the records of the blocks at the end of `blocks.dat`, `txs.dat`
   and `spenders.dat`, past the counts of generation `G`.
3. Write in `spenders.dat`, in place, the spender of each settled output
   that the folded blocks spend. `SpentKey` gives the place of each.
4. Write the recent files of `G+1` (`txids`, `addresses`) under new
   names.
5. Write the manifest of `G+1` under its own name, and sync everything.
6. **One batch of the database**, then a flush of the database: delete the tip keys of the
   folded blocks, write each `BalKey` less what the folded blocks added
   (or delete it), and write `SettledKey` = `G+1`.
7. Delete the journal. The files of `G` go when no view names `G`.

**Why a crash is safe.** The generation in the database is the truth, and
step 6 is one atomic write.

- Before step 6 the database says `G`, with every tip key. The files of
  `G` are whole: steps 2 to 5 wrote past its counts or under new names.
  The one write in place, step 3, put numbers at or above the count of
  transactions of `G`, which a reader of `G` takes as "no spender"
  (`settledSpender`), and that reader finds the true spender under
  `SpenderKey` anyway. The next start sees a journal for a generation
  that the database does not name: it puts those spenders back to
  "none", cuts the flat files to the counts of `G`, and deletes the files
  of `G+1`.
- After step 6 the database says `G+1` without the tip keys, and the
  files of `G+1` were synced before. The next start deletes the journal
  and the files of `G`.

The journal is deleted only after the write of step 6 is on the drive.

## The join

Each fold writes the recent files again whole: the ids and the address
records of every block folded since the base. With a fold every hour,
that would grow all day and every day. The join writes the base and the
recent files into a new base, and the recent files are empty again
(`Haskoin.Store.Settled.Join`, from haskoin-indexer).

- It is due when the recent files of the current generation hold
  `joinAt` bytes: 256 MiB by default (`SettledConfig.joinAt`). On
  mainnet they grow by about 22 MB a day, so a join comes every week or
  two, and a fold writes at most 256 MiB of recent files.
- It runs beside the block store, as the files of a fold do, and never
  at the same time as a fold: both make the next generation.
- Its files are the base files that a bootstrap to the same height
  writes, byte for byte, under names of the new generation
  (`txids-base-gG`, `addresses-base-gG`), and the manifest of that
  generation names them and no recent file.
- The block store then names the new generation, at the same fold
  height, in one batch (`finishJoin`). The files of the generation
  before, its base and recent files, go when no view names it, as after
  a fold.
- A stop before the batch leaves the files that the database names; the
  next start deletes the others.

How this is known: tested. A store folds five times in a row, then
joins: the base files are those of a bootstrap to the same height, byte
for byte, and once the generations before are retired, their files are
gone and the new one opens (`TipLayer.FoldSpec`). A running store with
a small `joinAt` joins while it follows the node (`TipLayer.StartSpec`).

## Generations and views

A view is a snapshot of the database at a block. It names one generation:
the `SettledKey` that the snapshot holds. `Haskoin.Store.Database.Views`
counts, for each generation, the views that name it
(`namedGenerations`). The files of a generation that is not the current
one are deleted when that count is zero (`retiredGenerations`).

How this is known: sampled. The properties of
`Views.ReadersSpec` run random takes, reads and folds: no generation is
retired while a request reads a view of it, none twice, never the
current one, and once every view is gone only the current one is left.
The block store deletes them after each block (`removeGeneration`).

Every reader of the settled files is a view: the queries of a request
(`layeredRead`) are made inside `withViewAt`, the cache of xpubs builds
its entries inside a view too, and the readers outside a request
(`chainRead`) read the database alone, no settled file. So the count of
views is the count of readers. The generations that requests opened are
kept open by `Haskoin.Store.Settled.Generations`, a later one on the
tables of the base files of the one before; the block store closes a
generation there when it retires it (`forgetGeneration`), then deletes
its files. How this is known: by construction for the list of readers
(the callers of `layeredRead`); tested for the opening of generation 1
beside generation 0, and the closing and deletion of 0
(`TipLayer.FoldSpec`).

**What a generation holds in memory, and how many are open.** An open
generation holds its table of blocks: 180 bytes a block, with the hash
of each and an index of the hashes, some 228 bytes a block of the whole
chain (77 MiB on the testnet4 of Bitcoin Cash, 0.22 GB on mainnet). A
generation is opened by whatever reads through a view first: a request
that is not light (`/health`, `/peers` and `/events` take no view), the
filters of `/events` that name an xpub, a build of the cache of xpubs,
and the join of the block store. It stays open until it is retired. The
views that the member keeps (those of its last 6 blocks, of its last
report and of the fleet tip) and those that a request is reading name
two generations after most folds, three at times, and one more for each
request still reading the view of an older one.

A later generation lays its table on the table of the newest generation
open, of the same file: it shares the part read whole, the base, and
holds only the records above it, the blocks of the folds since
(`blocksOnTop`). `blocks.dat` is only appended to, and a fold that
stopped is cut back to the last settled block of its generation, so the
base is what the file says. Past 16,384 records above the base
(`shareLimit`, 3.7 MB), a generation reads its table whole and is the
base of those after it: once in some 2,700 folds, every four months on
mainnet. So each open generation but the base costs 3.7 MB at most, and
two bases are open at once only from such a read until the generations
on the old base retire. Before, each generation read its table whole:
the live heap of a store grew by one chain's worth at each fold that a
reader saw while the views kept the one before, three units on the
testnet servers, and a client that kept requests reading old views kept
one unit for each generation that they named.

Two other designs were weighed. A table not held in the heap, a map of
`blocks.dat` into memory, would leave only the hashes and their index on
the heap (48 bytes a block) and let the kernel share the pages between
generations; it needs a binding of `mmap` with a finalizer, a byte
string over memory that the program does not own, and care for a file
cut under the map, and the pages are in the memory of the process all
the same while requests read them. Reads of the file at each lookup
would cost a system call for every block that a request names. Sharing
the table keeps the reads as they were, with no new code outside
Haskell; the map of the base remains possible on top of it. The first
generation is still opened by its first reader, which waits for the read
of the whole table: under a second on mainnet.

How this is known: tested. `TipLayer.FoldSpec` opens the generations
of five folds in turn and checks that each holds only the blocks of its
folds, and answers as the same generation opened alone;
`Files.BlocksSpec` lays tables on tables of the regtest chain, and
refuses records that do not follow the base.

**`spenders.dat` is shared by every generation, and written in place.**
A reader of generation `G` that runs during or after a fold to `G+1` can
read an entry that the fold wrote. It gets the right answer:

- the number written is at or above the count of transactions of `G`, so
  rule 2 takes it as no spender;
- the true spender, which is in a block that was a tip block for `G`, is
  under `SpenderKey` in the reader's view.

The first half is sampled by the property of `settledSpender`. The same
holds for a read that sees a write half done: the four bytes were
`ffffffff`, and any mix with the new number is at or above it.

## Reorganisations

| Depth | What happens | State |
| --- | --- | --- |
| up to the tip layer (`D` blocks at least) | each block is reverted as above, and the new blocks imported | written |
| deeper: the chain leaves the block at `F` | refused: the store follows no block and goes on answering from its own chain | written |

A fold leaves the fold depth of blocks above the new fold height: it is
due only when `min(own best, fleet tip)` is `D + N` above `F` (`foldDue`).
So a reorganisation of up to `D` blocks never reaches a settled block.

A deeper one would need the settled files carried back. The store does
not do it. The block store asks, before it reverts or asks for a block,
whether the block at `F` is on the chain that it follows
(`awaitsHeaders`). When the header chain has that block on a branch that
the followed chain left, the store:

1. logs once, as an error, the tip of the new chain, the fold height,
   and what an operator must do: a new bootstrap from a node on the new
   chain;
2. reverts nothing and asks for no block;
3. goes on answering every request from the chain that it has, which
   stays one consistent state.

Should the followed chain come back to the block at `F`, it follows it
again. The same test makes a store that took over wait for the headers
of its block.

How this is known: tested against both nodes (`TipLayer.StartSpec`). A
store with `D` = 100 folds until its tip layer holds 100 blocks exactly.
The node then leaves the block at `F`, a reorganisation of 101 blocks:
the store logs the refusal and keeps its best block, its fold height and
the hash of its coins. The node comes back to the store's chain, and the
store follows it again. Then a reorganisation of 100 blocks is followed.

The revert of the block at `F` is still refused in
`Haskoin.Store.Logic` (`BelowFold`), as a second guard.

A partial rebuild, which was designed and is not written: revert the
tip layer down to `F`; carry the unspent outputs back to the fork point
`B` with the undo records of the block files; wait until no view
names the current generation; cut the flat files to the counts at `B`,
put back to "none" the spenders at or above the count of transactions
at `B`, write the recent files again, and name the new generation with
fold height `B` in one batch; import the new chain from `B+1`.

## What is not written

- The partial rebuild. A store whose chain leaves the settled blocks
  refuses the new chain and needs a new bootstrap.
- The batch of a fold is held in memory whole (see "The fold").

## Tokens

The bootstrap fills the four token indexes (`cat-tx`, `cat-out`,
`tok-bal`, `holder`) with what the import of every block would have left
(`Haskoin.Store.Bootstrap.Tokens`). They are database keys, for settled
blocks and tip blocks alike, and **no fold touches them**: `planFold`
and `applyFold` delete only the keys of the tables above, and a join
writes no key but `SettledKey`. So the tokens are whole in the database
forever, and the frequency of the folds changes nothing for them. A
revert takes a tip block's tokens out as before.

How this is known: tested end to end on Bitcoin Cash Node
(`EndToEndSpec`): a store on a bootstrap answers every token route, for
categories made below and above the end height, as a store synced over
P2P.

See also the status of each part above.
