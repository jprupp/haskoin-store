# The store as a full node

What the store checks of a block and of a transaction before it takes
them, what it does not check, and how it says so. The code is
`Haskoin.Store.Validate` and the modules under it, `acceptBlock` of
`Haskoin.Store.Logic`, and the block store. This page describes the
code; it is not part of the package.

## In short

A store used to index whatever its peer sent. A block was written as it
came, on the word of the node that sent it, and a transaction entered the
mempool after a light look. A store was only as honest as its node.

Now the store judges for itself. Before a block changes the database, the
store runs the rules of the network on it, against its own coins. Before
a transaction enters the mempool, the store runs the relay rules and the
scripts on it. The rules are those of haskoin-core, which are those of
Bitcoin Core 32.1 on Bitcoin and of Bitcoin Cash Node 29.2.0 on Bitcoin
Cash, with the reject strings of those nodes. A block that fails writes
nothing, is marked for good, and the peer that sent it is disconnected.

Two things are traded for speed, both by a rule of the owner called
**hybrid validation**: the scripts of a block are not run when the block
is below the anchor of its network, or under more than 100 blocks of
valid proof of work. A third is traded by another rule of the owner:
**the node of the operator is trusted**. A store that follows a node
through its RPC (`--node-rpc`) takes its blocks with no validation at
all, and a transaction enters the pool with only what the pool needs
([below](#what-the-node-of-the-operator-sends)).

## Words used here

The shared words (store, node, peer, the chain, the pool, the tip) are in
[README.md](README.md).

| Word | What it means here |
| --- | --- |
| **coin** | An output that can still be spent, with the height of its block and whether a coinbase made it. The nodes call the set of them the UTXO set. |
| **rule** | Something that a block or a transaction must satisfy. A **script** is the small program that locks a coin: running the scripts of a block is most of the work of validating it. |
| **reject string** | The short name that a node gives the rule that a block or a transaction breaks, such as `bad-cb-amount`. |
| **header chain** | The headers of the blocks, which the node of the store (haskoin-node) downloads first and checks for proof of work. |
| **anchor** | The first block of a network that was mined under the rules of today. haskoin-core has only those rules. |
| **buried** | Under more than 100 blocks of the best valid header chain. |
| **level** | How much of a block was checked: its **coins** only, every **rule** but the scripts, or every rule with the **scripts**. |
| **state of the rules** | What the rules of one block need from the block before it, besides the coins. On Bitcoin Cash it is the state of the block size limit; on Bitcoin nothing. |
| **script cache** | The transactions whose scripts the store ran already, when they came to the mempool. |
| **mark** | The note in the database that a block failed. A marked block is never followed again, nor a block that builds on it. |
| **followed tip** | The tip that the store syncs to: the best header chain with no marked block. |

## What is validated, and when

| What arrives | What is checked | When |
| --- | --- | --- |
| A header | Its proof of work, its difficulty, its place in the chain, the anchor. | By haskoin-node, before any block. Unchanged. |
| A block, as bytes | That its transactions are those of its header (the Merkle root), and on Bitcoin the witness commitment. | By haskoin-node, before the store sees it. Unchanged. |
| A block within 100 of the followed tip | Every rule of the node, the script of every input included. | Before anything is written. |
| A block buried under more than 100 | Every rule that runs no script: sizes, the coinbase and what it claims, lock times, amounts and fees, the order of transactions and the tokens on Bitcoin Cash, and that every input spends a coin that is there. | Before anything is written. |
| A block below the anchor | The Merkle root, and that every input spends a coin that is there. | Before anything is written. |
| A block of the node that the store follows (`--node-rpc`), at any height | Only that its bytes hash to the block asked for, that it builds on the best block, and that every input spends a coin that is there ([node.md](node.md)). | Before anything is written. |
| A transaction for the mempool | The relay rules of the node and the script of every input. | Before it is offered to the pool. |
| A transaction whose body the node of `--node-rpc` gave | Only what keeps the pool whole: its coins, its conflicts, its lock times, its fee and size, the limits of the pool. | When the keeper judges it. |
| A block taken out in a reorganisation | That the coins it gives back are those that validation said it spent. | While it is taken out. |

On a regtest and on the fourth test network of Bitcoin the anchor is the
genesis block, so nothing is below it. On the main network of Bitcoin
it is block 709,632, and on that of Bitcoin Cash block 951,145.

## The hybrid rule, and what it trades

**No script is run for a block that is buried.** The count is of blocks
on top: with the followed tip 100 above a block, the block gets every
rule; with 101, no script. The height that counts is that of the header
chain that haskoin-node checked for work, less the marked blocks. It is
never a height that a peer claims.

What it buys: a store that syncs a chain runs the scripts of its last 100
blocks, not of a million. The scripts are nearly all the time of a block
(see [What it costs](#what-it-costs)).

What it trades: a block with a script that fails is accepted when 101
blocks of valid work are already on top of it. To make one, miners with
most of the work of the network must build those blocks on a block that
every full node refuses, and lose the reward of each. A store sees such a
chain as valid, where a full node does not, until a valid chain has more
work. This is tested on purpose, against a real node of each chain: the
node refuses the block, and the store takes it and says that it did not
run its scripts.

A buried block still cannot make coins from nothing, spend a coin twice,
or pay its miner too much: those rules run no script.

On Bitcoin Cash, the limits on signature checks are counted while the
scripts run, so a buried block is not held to them either.

## What the node of the operator sends

**A block that comes from the node of the operator through its RPC is
trusted**, by a decision of the owner: "Do not run the script
interpreter or do full validation on blocks and transactions from
JSON-RPC and ZMQ. Trust them." The node validated the block before it
offered it; a store that has the RPC of a node is the operator's own
window on that node.

A store that follows a node ([node.md](node.md)) has no validation:
`Haskoin.Store.Follower` imports each block of the node with what
importing it needs and nothing more, that its bytes are the block asked
for, that it builds on the best block, and that every coin that it
spends is there. A block that lacks a coin stops the store for good.

A store of peers can still mark a block as the node's. Such a block
(`FromOwnNode`, `trustBlock` of `Haskoin.Store.Validate`), which no peer
sends since the node became no peer, gets what a block below the anchor
gets, at any height:

- its transactions must be those of its header: the Merkle root, which
  haskoin-node checks of every block anyway, and on Bitcoin Cash that the
  tree is not mutated;
- it must build on the best block of the store, as every block must;
- every input must spend a coin of the store or of the block: the import
  cannot write a block whose coins it does not have;
- on Bitcoin Cash, the state of the block size limit goes on from its
  size, which the next block needs;
- for a store that carries the hash of its coin set, the hash goes on,
  and is held to a commitment that the network pins at its height: that
  is the store's check of its own coins, which no word of a node
  replaces.

Nothing else: no script, not the sizes, the coinbase and what it claims,
the lock times, the amounts or the fees. A block that fails what is
left is refused and marked as any other, and the node is disconnected
and connected again.

**How it fits the hybrid rule.** The two rules do not meet: the hybrid
rule says how much of a block of the network is checked, from where it
is in the chain; this one says that a block of the node of the operator
is not checked, wherever it is. A block of the node 50 blocks from the
tip is not checked; the same block from a peer gets every rule. The
rule is of the source of a block, so it cannot be fooled by a chain:
only the operator's own node is trusted, by the RPC and its password
that the operator gave the store. A block taken out in a reorganisation
and put back from the store's own block files has no node to vouch for
it, and gets the hybrid rule.

What it trades: a store follows its node. A node that takes a bad block,
by a fault of its own or of its operator, has a store that takes it too,
where before the store refused it. The cost of a block of the node is
that of a block below the anchor.

**A transaction that comes from the node of the operator through its
RPC is trusted too**, by the same decision. Its id may come from the
node's ZMQ socket or from a reading of its mempool; its body always
comes from the RPC (`getrawtransaction`), as the node that is a peer
of the store or as a feed. The path into the pool remembers which
bodies the RPC gave, by their witness ids, and offers those as trusted
(`memberOfferFromNode`). The keeper gives them to the mempool of the
node as `FromNode`, with the trusted path of the mempools of
haskoin-core.

| Checked for a transaction from the RPC | Not checked |
| --- | --- |
| That it is not in the pool, that every coin it spends is a coin of the store or of the pool, that a conflict is a replacement (on Bitcoin; Bitcoin Cash takes none), and that it does not spend what it replaces | The scripts |
| The transaction alone: no input twice, amounts in range; its lock time and relative lock times at the next block | The standard rules of the node |
| Its fee, from its coins, and its size, as the entry of the pool counts them | The minimum relay fee and the fee of a full pool |
| The limits of clusters and of TRUC transactions on Bitcoin, and the size of the pool, which may evict it | On Bitcoin, the fee rules of a replacement; on Bitcoin Cash, the rules of tokens, and the signature checks, counted as none |

Everything else is judged in full: what a peer sends, even a node of
the operator over the peer-to-peer protocol, which is not
authenticated, and what a client submits. A body of the same id but
another witness than the one the RPC gave is not trusted.

What it trades: the pool follows its node. A transaction that the node
took by a fault, or under options that the store does not have, enters
the pool of the store too; one whose coins the store does not have yet
is still an orphan, as before. This is tested in
`Haskoin.Store.KeeperSpec`, on both chains: a transaction with a bad
signature enters from the node and is refused from a peer.

The store counts the blocks that it took so in `blocks-trusted` of
`since-start` (not in `blocks-buried`). Their level in `validated-from`
is that of the coins: after such a block, `rules` and `scripts` are
`null`.

## A block, step by step

The import of a block had four stages ([block-import.md](block-import.md)).
Validation is a fifth, before any change is made (`acceptBlock`).

1. **Prepare**, as before: the id and the size of each transaction.
2. **Read ahead**, as before: the coins that the block spends. Where the
   node checks that no transaction overwrites a coin (BIP 30: every block
   of a regtest of Bitcoin, none of its main network above the anchor),
   the outputs that the block makes are read too.
3. **Validate.** The store gives haskoin-core:
   - a view of those coins. An unspent output of the database has all
     that a coin has: its amount and script, the height of its block,
     and its place in the block, the coinbase being first;
   - where the chain stands for the block: its height, and the median
     time of the eleven blocks before it, from the header chain;
   - the state of the rules after its parent, from the database;
   - the height of the followed tip, which says whether the block is
     buried.

   The script checks are spread over the cores. Those of a transaction
   of the script cache are not run. A block that fails stops here: the
   batch of the block has no change yet, and writes none.
4. **Apply**, as before, but with the coins of validation. The import
   takes a coin of an earlier block from what validation says the block
   spends, never from a read of its own. Afterwards the list that it
   spent is compared with that of validation. So what was judged and
   what is written are one set of coins: by construction.
5. **Keep** the block and its undo record in the block files
   ([block-files.md](block-files.md)). The undo record is made from the
   changes of validation.
6. **Write.** With the batch of the block go the state of the rules after
   it, and from which height the database validated its chain.

The genesis block is not validated, as in the nodes.

`importBlock`, the import without validation, is still there, for a tool
or a test that makes its own blocks. A store never calls it for a block
of a peer.

## When a block fails

Nothing of it is written. The block store logs the reject string of the
node, and then does what the nodes do, which depends on the kind of
failure.

| Kind | Examples | The block | The peer that sent it |
| --- | --- | --- | --- |
| It breaks a rule | `bad-cb-amount`, `bad-txns-inputs-missingorspent`, a script that fails | marked invalid for good | disconnected |
| What came is not what the header commits to | `bad-txnmrklroot`, `bad-witness-merkle-match` | not marked: the block of that header may be good, and is asked for again | disconnected |
| The store's own check of its coin set fails | `utxo-commitment-mismatch` | none: the block store stops | nothing: no fault of the peer |

The second kind never reaches the block store today: haskoin-node checks
the Merkle root and the witness commitment of every block, and
disconnects the peer first. The block store handles it all the same.

A block from the store's own block files that fails is treated the same
way, with no peer to disconnect.

### A refused block fails the health check

A block of the first kind has the work of a miner: its header passed
the proof of work, and the node took it as a header. Miners make valid
blocks, since an invalid one costs them its reward. So when the store
refuses one, something went badly wrong: a miner's software is broken,
the network split, or Haskoin itself disagrees with the nodes. The store
may then no longer follow the chain that the network follows.

So the health check fails (`consensus` in `/health`, below) from that
refusal until a later block arrives, passes every check, and is
connected. Every check means the scripts too, from a peer of the
network: a block that the hybrid rule spares its scripts, or a block of
the node of `--node-rpc` taken on its word, does not clear it, since it
does not show that the store and the network agree on every rule.

What counts, and what does not:

| Case | Fails the health |
| --- | --- |
| A block that breaks a rule, at the tip, under the anchor or deeper than 100 blocks (in the checks that run there) | yes |
| A block of the node of `--node-rpc` that fails the checks that the store still runs | yes |
| A block that leaves a block that the network pins | yes |
| A header that fails its proof of work | no: the node turns it away, and anybody can send one for free |
| A block that is not what its header commits to | no: the block of that header may come whole from another peer |
| A block that is slow or missing | no |
| A block of the block files that passes again after a reorganisation | does not clear it: it did not arrive |

The state is kept in the database (`Haskoin.Store.Consensus`), under
one key of the default column family, `0x47`: the last refusal, with
its hash, height, reason and time, and whether a block cleared it.

1. When a block is refused, the store writes the refusal, unresolved.
2. When a later block clears it, the store writes it again, cleared.
3. When the store starts, it reads the key. A refusal that no block
   cleared fails the health from the first answer, as it did before the
   restart.

No other block writes the key. A database without it has recorded no
refusal: a new one, or one of a store from before the key. So the key
needed no new version of the database. A key that is there and cannot
be read means a damaged database: the store does not start, and the
error names the key. It does not take a damaged record for no refusal,
which would pass a health check that should fail.

The key is the store's record of itself, like its best block. A fold of
the tip layer and the settling of its files delete the records of
blocks, transactions and coins by their own keys, and never this one. A
bootstrap deletes it when it loads the database, so a bootstrapped store
starts with no refusal.

The refused block also stays marked invalid in the header chain, so the
store does not follow it, and the log says why. That a refusal fails the
health, that a valid block clears it, that a header without the work
does not, and that a refusal, unresolved and then cleared, is the same
after a restart, is tested (`Haskoin.Store.ValidationSpec`, on both
chains). That the record reads back whole after the database is closed
and opened, and that a damaged one stops the start, is tested too
(`Haskoin.Store.ConsensusSpec`).

## The chain that the store follows

haskoin-node keeps the header chain, and since 2.8.0 the marks of the
invalid blocks too, in its own database, as the reference nodes keep
them in their block index. When the store refuses a block for breaking a
rule, it tells the node (`chainMarkInvalid`). From then on:

1. the best header of the node is the tip with the most work of the
   branches that no mark covers, chosen from every tip of its tree of
   headers, so no branch is missed;
2. a header that builds on a marked block is refused, and the peer that
   sent it is judged as the reference node judges it: Bitcoin Core
   discourages it, Bitcoin Cash Node adds 100 to its score;
3. the mark is kept, so a store that starts again knows it.

The followed tip is simply the best header of the node
(`Haskoin.Store.Validate.Chain`). The store keeps the reject string of
each refused block in its totals (`since-start` of `/health`), and in
its log.

### A database of an earlier version

Before 2.8.0 of the node, the store kept the marks itself, in its
database, with the tips it had left (keys `0x41` and `0x43`). The store
deletes them when it starts. The node purges its old headers at the same
time, so the headers they named are not there to be marked. A block that
failed before fails again when a peer offers it, and is marked then: the
cost is one download of it.

## Reorganisations

A store goes to another branch when the followed tip is on it.

1. It takes its blocks out, from the tip down to the fork. For each, the
   coins that come back are compared with the undo record of the block in
   the block files, coin for coin. The undo record is what validation
   said the block spent when it went in.
2. It validates the blocks of the new branch one by one, like any block.
3. If one fails, the node marks it. The followed tip is then the best of
   what is left: often the tip that the store left, which is still a tip
   of the tree of headers of the node. The store takes the
   good blocks of the new branch out again, and puts its old blocks back.
   It reads them from its own block files, with no peer, and validates
   them again.

So the store is never left on a branch with a block that failed: tested,
on both chains, with the coins compared key for key.

The indexes of a block are still taken out with the records of its
transactions, as before. An unspent output of the store needs the place
of its transaction in its block, which the undo data of the nodes does
not hold. The undo record is the check.

The blocks of a branch are asked for a window at a time. So the block
after a bad one may have been asked for before the bad one was judged.
It is then dropped. Once a block is marked, nothing that builds on it is
asked for.

## The state of the rules

On Bitcoin Cash the size limit of a block comes from the sizes of the
blocks before it, and cannot be worked out backwards. So the state after
each block is kept in the database under the hash of that block, 25
bytes (`Haskoin.Store.Validate.State`). A store that starts again reads
the state of its best block. A reorganisation finds the state of the
fork where the import of that block left it.

Where it starts: after the genesis block for a chain that is synced from
the start, and at the anchor from a constant of haskoin-core.

**A database that has blocks and no state**, one that a store wrote
before it validated, needs nothing done to it. The store works the state
out when it validates its next block: it goes down its chain to a block
whose state is known (one that has it, the parent of the anchor, or the
genesis block), and comes back up with the size of each block, which the
database has. On a network whose state at the anchor haskoin-core does
not know, such a database must be synced again.

On Bitcoin the rules carry nothing, and the value is one byte.

## The script cache

Most transactions of a new block were in the mempool minutes before. The
store ran their scripts then. The script cache remembers which, so that
the block does not run them again (`Haskoin.Store.Validate.ScriptCache`).

- **The key** is the witness id of the transaction on Bitcoin, and its
  id on Bitcoin Cash. The witness id covers the witness: a transaction
  whose witness was changed on the way is another entry. The coins need
  no part in the key, since an input names the transaction that made its
  coin, and that id covers the coin's amount and script. The flags are
  those of a block of today for every entry.
- **The value** is the number of signature checks of the transaction,
  which Bitcoin Cash counts against the limit of a block.
- **An entry goes** when a block holds its transaction, as in the nodes;
  when the cache is full, half of it at a time, the older half; and when
  the store stops. Nothing else takes one out. A reorganisation does
  not: a transaction that comes back to the mempool is validated there
  again.
- **Its size** is 200,000 transactions by default, about 20 MB when
  full (`--script-cache`).

An entry is made only by the store's own validation of a transaction.
What a node of the operator vouches for is validated like the rest.

## A transaction for the mempool

Every transaction that the path into the pool offers
([mempool-ingestion.md](mempool-ingestion.md)) is validated first,
whoever named it (`memberOfferJudged`, `checkTransaction`).

- **Its coins** are the unspent outputs of the database at the tip, and
  the outputs of the pool that it spends, which count at the height of
  the next block.
- **The context** is that of the next block: its height, and the median
  time of the tip.
- **The rules** are those of the mempool of the node with no option,
  without the ones that need a mempool: the form of a standard
  transaction, lock times, mature coins, the smallest fee, and the script
  of every input with the flags of relay.

| Verdict | What happens |
| --- | --- |
| Accepted | It is offered to the pool, and enters the script cache. |
| Refused | It is not offered. The log has the reject string. On Bitcoin Cash, a peer that is not a node of the operator is disconnected if the transaction breaks a rule of the chain, as Bitcoin Cash Node does. Bitcoin Core 32.1 holds no transaction against a peer. |
| A coin is missing | It waits for the transaction that makes the coin, as before. |

Before this, a store ran no script. It took the word of a node of its
operator, and held back what a stranger sent if a script locked its
coins. Now the store verifies both itself. So `--foreign-peers` changes
less than it did: a stranger's transaction that passes is taken.

### A transaction with a witness, on Bitcoin Cash

The store reads transactions with one reader for both chains, which takes
the form of Bitcoin with a witness on any network. Bitcoin Cash has no
such form. Its node reads those bytes as a transaction with no input,
and refuses it (`bad-txns-vin-empty`). And the id that the store's reader
gives such a transaction is the id of Bitcoin, which leaves the witness
out: it can be the id of another, good transaction.

So on a network without SegWit nothing is kept, indexed or announced
under the id of a transaction with a witness (`notOfTheNetwork`):

- the path into the pool drops one as it comes from a peer, before the
  machine knows its id;
- an offer of one is refused before anything is looked up by its id;
- `POST /transactions` does not read the form at all, as before;
- a block that holds one is refused by validation, before anything of
  the block is written.

Tested, on a database: the transaction is refused for the mempool with
the words of the node and does not enter the script cache, and a block
with it in the place of the good one writes nothing.

### The policy of the mempool

The rules that need a mempool (replacement by fee, the limits on chains
of unconfirmed transactions, packages, the smallest fee of a full pool,
and on Bitcoin Cash double-spend proofs) are applied by the mempool of
the node that one store of the fleet keeps ([mempool.md](mempool.md)).
That store judges every transaction with it, with the relay rules and
the scripts above; `checkTransaction` judges only when no store keeps
the pool. `PoolPolicy` of `Haskoin.Store.Validate`, the seam that was
left for these rules, is not used by the keeper, and `noPoolPolicy`
still refuses nothing.

## The running commitment

A store can carry a hash of its whole coin set, and check it at the
heights where haskoin-core pins a value (`--utxo-commitment`). It is off
by default: it costs 10 to 18 microseconds for each coin that a block
spends or makes.

The hash is kept in the database for the best block. A block that goes
in adds its coins to it, and one that comes out takes them back. A store
that is told to carry the hash and has none works it out first, from
every coin of its database: about half an hour on the main network of
Bitcoin, once.

A check that fails stops the block store. The block may well be good:
what is wrong is the coin set of the store.

haskoin-core pins values for the two fourth test networks today. On the
others the hash is carried and nothing is checked yet.

## How the store says it

`GET /health` has an object `validation`:

| Field | What it says |
| --- | --- |
| `enabled` | Whether the store validates at all. |
| `anchor` | The height and hash of the anchor. |
| `hybrid-depth` | 100. |
| `validated-from` | From which height this database validated the chain that it holds, up to its best block, at each level: `coins`, `rules`, `scripts`. `null` where the best block did not reach the level. |
| `tip` | The best block of the database: the last that passed. |
| `following` | The followed tip. |
| `invalid-blocks` | How many tips of the tree of headers of the node are on a marked branch, as `getchaintips` lists them `invalid`. |
| `commitment` | Whether the hash of the coin set is carried. |
| `script-cache` | Transactions of the script cache. |
| `since-start` | Blocks connected with and without their scripts, blocks of the node of `--node-rpc` connected on its word (`blocks-trusted`), blocks and transactions refused, scripts run and spared, and the last blocks refused with their reject strings. |

A store that syncs a chain from the start has `rules` at the anchor of
its network, or at 1 where that is the genesis block, and `scripts` at
100 below its tip. A database that an older store wrote has all three
at the height where this store took over. After a buried block, `scripts`
is `null` until a block within 100 of the tip goes in.

None of it is a check of the health of a store.

`GET /health` also has an object `consensus`, which is a check:

| Field | What it says |
| --- | --- |
| `sound` | `true` while the store has no unresolved refusal of a block that has the work of a miner. `false` fails the health: 503, and `ok` is `false`. |
| `last-refusal` | The last such refusal since the store started, with `hash`, `height`, `reason` (the reject string of the node) and `time`; kept after a valid block cleared it. `null` if there was none. |

The log has each refusal, with the reject string. StatsD has
`store.block_validate` and `store.block_scripts` (milliseconds of a
block), `store.scripts_run`, `store.scripts_cached` and
`store.blocks_refused`.

## What it costs

`haskoin-store-bench validate [TXS [CHAIN [DIR]]]` (`bench/Validate.hs`)
imports one full block into a database of its own, in each of six ways.
The block has 7,000 transactions, each with one input and a signature
that verifies, and two outputs. On Bitcoin its coins are locked to a key
in a witness program: 1,557,710 bytes and 3.9 million units of weight.
On Bitcoin Cash they are locked to the hash of a key: 1,578,642 bytes.

Measured once, on four cores of an AMD Ryzen 9 3900X (`+RTS -N4 -A64m`),
built with `stack bench`, the folders on an encrypted SSD, while the
machine was busy with other work (a load of 16 on 24 threads), so the
figures are on the high side. Milliseconds:

| Bitcoin | total | prepare | read | rules | scripts | apply | write | files |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Not validated, as before | 308 | 45 | 14 | | | 64 | 99 | 86 |
| Validated, scripts on threads bound to the cores | 547 | 27 | 29 | 82 | 167 | 68 | 86 | 87 |
| Validated, scripts as sparks | 561 | 26 | 26 | 93 | 195 | 68 | 82 | 70 |
| Validated, scripts in one thread | 818 | 35 | 16 | 111 | 454 | 51 | 79 | 72 |
| Validated, every transaction in the script cache | 448 | 24 | 38 | 139 | 0 | 60 | 84 | 102 |
| Buried: no script | 363 | 32 | 18 | 86 | 0 | 71 | 87 | 69 |

| Bitcoin Cash | total | prepare | read | rules | scripts | apply | write | files |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Not validated, as before | 250 | 21 | 35 | | | 75 | 86 | 34 |
| Validated, scripts on threads bound to the cores | 487 | 16 | 13 | 105 | 134 | 60 | 91 | 68 |
| Validated, scripts as sparks | 541 | 15 | 26 | 107 | 166 | 69 | 85 | 73 |
| Validated, scripts in one thread | 841 | 20 | 44 | 117 | 418 | 80 | 77 | 84 |
| Validated, every transaction in the script cache | 407 | 16 | 28 | 141 | 0 | 61 | 88 | 71 |
| Buried: no script | 410 | 19 | 31 | 124 | 0 | 67 | 82 | 88 |

"Read" is the coins that the block spends. "Rules" is every rule but the
scripts. "Files" is what no stage counts: the block and undo records
with their two syncs, and making the view of the coins.

What the figures say:

- **A full block that the store never saw takes about half a second** on
  four cores: 240 ms more than without validation. Of the 547 ms on
  Bitcoin, the scripts are 31%, the other rules 15%, the coins 5%, the
  indexes 12%, and the batch and the files 32%.
- **A script takes 60 to 65 microseconds** in one thread. Four cores ran
  them 2.7 to 3.1 times faster than one, on a machine that was not idle.
- **Threads bound to the cores were faster than sparks**, by 28 and 33
  ms, so they are what the store uses (`ScriptThreads`).
- **At the tip, most of a block comes from the mempool**, and its scripts
  are not run: 448 ms for the block whose transactions are all in the
  script cache. Looking the transactions up costs some 50 ms of that:
  haskoin-core asks about a transaction by the transaction, so each is
  hashed again to be found.
- **A buried block costs 55 to 160 ms more than before**: the rules that
  run no script.

## Where the store and the nodes differ

Known differences, each small:

- **Scripts of buried blocks**, by the hybrid rule: above.
- **Blocks of the node of `--node-rpc`**, trusted: above.
- **The policy of the mempool**: above.
- **The regtest of Bitcoin Cash.** haskoin-core applies the rules of
  today from block 1 there. Bitcoin Cash Node never asks for the height
  in a coinbase on its regtest, and starts relative lock times and the
  median time past at height 576 and `OP_CHECKLOCKTIMEVERIFY` at 1,351.
  So the store is stricter than the node below those heights. The blocks
  that a node mines pass both, and a store follows a regtest node all the
  same. The tests against a node use no lock time, and leave the height
  of the coinbase out of what they compare.
- **A node with other relay options.** The store applies the relay rules
  of the node with no option. A node of the operator that relays more
  (`-acceptnonstdtxn`, a larger `-datacarriersize`) has transactions in
  its mempool that the store refuses, so the store does not end with the
  whole mempool of that node ([mempool-ingestion.md](mempool-ingestion.md)).
- **BIP 30 on the regtest of Bitcoin Cash.** Bitcoin Cash Node checks
  there that no transaction overwrites a coin; haskoin-core does not,
  as no transaction can since BIP 34 on the networks that have it.

## How it is tested

| Test | What it holds |
| --- | --- |
| `Haskoin.Store.ValidationSpec`, against a node | Tested, on both chains, the node as the oracle (`submitblock`). Each block with one thing wrong is refused by the store with the reject string of the node, to the letter: a bad script, a coin that is not there, a coin spent twice, a coinbase that pays too much, a coinbase spent too early, and on Bitcoin another height in the coinbase and a block of more than a megabyte, on Bitcoin Cash transactions out of order and tokens from nowhere. The store stays where it was, marks the block, and never asks for a block offered on top of it. A bad script under 100 blocks is refused; under 101 it is accepted, which the node refuses. |
| The same, a store that syncs | Tested: a store that syncs the chain of a node validates every block, and runs as many scripts as the last block has inputs. |
| The same, the mempool | Tested, the node as the oracle (`testmempoolaccept`): a transaction that the node takes enters the pool; one with a signature of another key, with dust, with no fee, or that pays more than it has is refused with the string of the node. |
| The same, a reorganisation | Tested, with a peer that the test scripts: a branch with more work whose third block has a bad script. The store ends on the branch that it came from, with every coin as it was, key for key. |
| The same, the import | Tested, on a database: a block of the node of `--node-rpc` with a bad script and a coinbase that pays too much is stored, where the same block from a peer is refused, and one with a missing coin or a bad Merkle root writes nothing (`trusted`); the same blocks with one thing wrong, a bad Merkle root and a bad witness commitment too, write nothing; a block taken out leaves the coins and the hash of the coin set as they were; a database with no state works it out. |
| The same, the pieces | Tested: which outputs are coins, what a block makes the rules look up, the script cache, what the database says that it validated, the choice of the followed tip. |
| Every other spec with a node | Tested: the stores of the integration tests all validate, and sync, reorganise and fill their pools as before. |

What was checked by breaking it: with the call to validation taken out
of the import, the tests of bad blocks fail; with the mark left out, the
tests of what is asked for fail; with the blocks of a branch imported
without validation, the test of the reorganisation fails.

Not tested against a node: a block over the size limit of Bitcoin Cash,
which is 32 MB at least.
