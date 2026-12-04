# Following a node

How a store follows a full node of its operator, through the node's RPC
and its ZeroMQ socket (`--node-rpc` with `--node-zmq`), with no
peer-to-peer connection. The code is `Haskoin.Store.Node.Link` (the
link), `Haskoin.Store.Follow` (the plan, pure), `Haskoin.Store.Follower`
(the follower) and `Haskoin.Store.NodeZmq` (the subscriber).

## In short

The store takes the node's best chain and its mempool, and believes
them: the node is the judge of what it takes, and the store checks
nothing of the rules of the chain. It asks the node through its RPC, and
hears what changes through its ZeroMQ socket. It reads nothing on a
clock while all is well.

Both are needed. The store refuses to start with one and not the other,
and says why:

| Given | What the store does |
| --- | --- |
| `--node-rpc` and `--node-zmq` | It follows the node, and has no peers |
| `--node-rpc` alone | It does not start: nothing would say when the node moves, and it asks nothing on a clock |
| `--node-zmq` alone | It does not start: it could ask nothing |
| `--node-rpc` with `--peer` or `--discover` | It does not start: a store that follows a node has no peers |
| neither | It takes blocks and transactions from peers, until every store follows a node |

A store that follows a node serves no peer and asks none. It publishes
transactions through the node's RPC ([publishing.md](publishing.md)).

## Words used here

The shared words (store, node, peer, the pool) are in
[README.md](README.md). This page adds these.

| Word | What it means here |
| --- | --- |
| **RPC** | The interface of a node that answers questions over HTTP, with a password (`--node-rpc`). |
| **ZeroMQ** | A way for a program to publish messages that others subscribe to. Both Bitcoin Core and Bitcoin Cash Node can publish this way. |
| **topic** | The kind of a published message: `hashtx` for a transaction, `hashblock` for a block. |
| **counter** | A number in each published message, one more than in the last of its topic. A gap says that messages were lost. |
| **the tip** | The best block of the store's database. |
| **the link** | The RPC and the subscription together. It is up while the last call of the RPC answered and the subscription is made. |
| **a session** | The time from the link coming up to its going down. |
| **the settled block** | The last block of the settled files, which the store cannot take back ([tip-layer.md](tip-layer.md)). |

## What a node publishes

Each message has a topic, a body and a counter.

| Topic | Body | Bitcoin Core 32 | Bitcoin Cash Node 29 |
| --- | --- | --- | --- |
| `hashtx` | the id of a transaction | yes | yes |
| `hashblock` | the hash of a block | yes | yes |
| `rawtx`, `rawblock` | the transaction or the block itself | yes | yes |
| `sequence` | every change of the mempool and the tip | yes | no |
| `hashds`, `rawds` | a double-spend proof | no | yes |

A transaction is published when the node takes it into its mempool,
again when a block that has it becomes the tip, and a third time when
that block stops being part of the node's chain. The coinbase of such a
block is published too, though no mempool has it: the store never takes
a coinbase into the pool (`staleCoinbase` in
`Haskoin.Store.MempoolSpec`, both nodes).

A block is published when it becomes the tip, once for a whole
reorganisation, and not while the node is in its initial download. The
block and its undo data are written before the message goes out, and
the RPC may show the new tip before the message does.

The store subscribes to `hashtx` and `hashblock`, the two that both
nodes have, and to `sequence`, which Bitcoin Cash Node does not publish.
Of `sequence` the store reads the blocks connected (`C`) and disconnected
(`D`): one message for each block, so a block that the node is told to
forget is said too. The changes of the mempool that it also carries (`A`,
`R`) are handed on as they came, for the mirror of the node's mempool.

## What ZeroMQ does not give

- **Nothing can be asked.** The socket only publishes.
- **Nothing is kept.** A subscriber that connects late hears nothing of
  before, and a node drops what a slow subscriber does not read, a
  thousand messages behind by default.
- **Nothing is checked.** There is no password and no encryption.
  Whoever reaches the socket hears it. Keep it on the machine of the
  node, or on a network that you trust.

So the store takes a gap of a counter, and a subscription made again,
as a loss: it asks the node again for its chain and for its whole
mempool.

## What makes the store ask the node

Nothing on a clock. The follower asks the node where its best chain is
when one of these happens:

1. **The link comes up**: the subscription is made, and the node may have
   moved while nobody listened. This is the first walk of a store too.
2. **`hashblock`**: the node has a new tip.
3. **A gap of a counter**: a `hashblock` may be lost. A node that was
   stopped and started again counts from nothing, which is such a gap.
4. **A block disconnected or connected, on `sequence`** (Bitcoin Core):
   the node moved its chain. A node told to forget blocks
   (`invalidateblock`, `parkblock`) moves it and publishes no
   `hashblock`, since no block becomes its tip.
5. **A transaction that the store has in a block, published as one that
   the node takes into its mempool**: the node took that block back. This
   is how a forced disconnect is heard on Bitcoin Cash Node, which has no
   `sequence`: a node publishes every transaction of a block that it
   disconnects, the coinbase too, so even a block of a coinbase alone is
   heard.
6. **A request of `/health` that finds another best block than the one
   that the follower knows**: how a store follows a node in its initial
   download, which publishes no block.
7. **The end of its own walk**: the follower asks again after each round
   that took a block in or back, so that a block that the node found
   meanwhile is not left behind.

Events that come while it walks are one: the walk that follows asks the
node anew, and sees all that they would.

Every move of the node's chain is covered, a forced one included, on
both nodes: `forgotten` in `Haskoin.Store.MempoolSpec` tells each node to
forget a block of a coinbase alone, and the store takes it back within
the same moment, with no request of `/health`. On Bitcoin Core the store
hears it twice, by `sequence` and by the coinbase; with the second taken
away, Bitcoin Core is still followed at once and Bitcoin Cash Node is
not, which is how each of the two was seen to work.

## How the store walks the node's chain

Each step is decided from fresh answers of the node (`next` of
`Haskoin.Store.Follow`):

1. The node does not have the tip on its best chain (`getblockheader`
   says `confirmations` -1, or does not know the block): take the tip
   back, unless it is the settled block or below it, which stops the
   store (below).
2. The tip is the node's best block (`getbestblockhash`): nothing to do.
3. Otherwise take in the blocks at the next heights, up to a hundred in
   a round: their hashes come in one batch of `getblockhash`, and each
   block from the node's block files, read where the node wrote it, for
   a store that shares them ([shared-files.md](shared-files.md)), or
   from `getblock HASH 0` for a store with files of its own.

Each block is checked before it is imported: its bytes must hash to the
block asked for, and it must build on the tip; a block read in the
node's files must also have the transactions of its Merkle root. A block
that does not build on the tip means that the node moved: the store asks
again. A store that shares the node's files records the places of the
block and of its undo record in the batch of the import, and copies
nothing; a store with files of its own writes the block there, as every
block ([block-files.md](block-files.md)). No rule of the chain is
checked.

A store that shares the node's files also updates its watch of them
before each walk, and checks the places of its tip layer at its first
walk, after each new session of the link and after the node started
again ([shared-files.md](shared-files.md)).

The walk is tested against a model of a node whose best chain moves at
any moment, the walk included (`Haskoin.Store.FollowSpec`): it ends on
the node's best chain, takes every block in on its tip, never takes back
its settled block, and takes nothing of bytes that are not the block
asked for.

## The two waits, and where they come from

Two waits are left, both those of the nodes themselves:

| Wait | Value | Source | What it does |
| --- | --- | --- | --- |
| a call of the RPC | 30 seconds | `DEFAULT_HTTP_SERVER_TIMEOUT` in `src/httpserver.h` of Bitcoin Core and of Bitcoin Cash Node: the default of `-rpcservertimeout` | A call that takes longer marks the RPC down, and ends the session. After it the node itself has given up on the request |
| trying the link again | 1 second | `bitcoin-cli -rpcwait`: `UninterruptibleSleep(1s)` in `ConnectAndCallRPC` of `src/bitcoin-cli.cpp` of Bitcoin Core, `MilliSleep(1000)` in `CommandLineRPC` of `src/bitcoin-cli.cpp` of Bitcoin Cash Node | Only while the link is down; it stops the moment that the link is up. No event says that a node on another machine is back |

Both are fields of `StoreClocks` (`rpcServerTimeout`, `rpcWait`), so
that the tests can shorten them.

## What `/health` says

The peers section counts no peer, and names the two connections in
`nodes`: `{"kind": "json-rpc", "connected": …}` and
`{"kind": "zmq", "connected": …}`. While the RPC is connected no peer is
needed: `min` is 0, and `min-peers` says what `--min-peers` is. While it
is not, `min` is `--min-peers`, and the check of the peers fails.

Each request of `/health` asks the link to look at the node (a call of
`getblockchaininfo`), and is answered without waiting for it, from what
the store knows. So `/health` never waits for the node. A node that
hangs is said to be disconnected by the requests that come once the call
of the first has run out of its 30 seconds. The health that the web
server works out by its own clock asks nothing of the node.

## What stops the store

These stop the following, log an error, and fail `/health` by its
`consensus` section, with why:

| What | Until |
| --- | --- |
| The node's best chain leaves the settled block | a walk finds the node back on it; else a new bootstrap |
| The node gives bytes that do not hash to the block asked for | a walk finds the node right |
| The node's files do not give a block that the node has: its bytes are not the block, or no undo record whose checksum fits it is there (a store that shares them) | a walk finds the files right |
| The node's files were replaced or cut: a settled or durable block moved, a file shrank, or the first block is another network's ([shared-files.md](shared-files.md)) | the store is started again; only a new bootstrap mends it |
| The node is on another network: by its first block (`getblockhash 0`), or by its kind (`/Satoshi:` for Bitcoin, `/Bitcoin Cash Node:` for Bitcoin Cash, in the `subversion` of `getnetworkinfo`) | a session finds it right |
| The node is pruned (`getblockchaininfo`) | a session finds it right |
| An import fails, as when the store lacks a coin that a block spends: its coins are not the node's chain | the store is started again; only a new bootstrap mends it |

A node that cannot be followed is looked at again when a request of
`/health` asks next. The store goes on answering from its own chain all
the while.

## The mempool

The pool of the fleet mirrors the mempool of the node of the store that
keeps it ([mempool-mirror.md](mempool-mirror.md)): what the node takes
enters the pool, and what it lets go leaves it, on Bitcoin Core as the
node says it on `sequence`, on Bitcoin Cash Node, which does not say it,
at the store's next block. The store judges nothing. It reads the node's
mempool when a subscription starts, when a message was lost, after the
first message of a subscription (whose counter cannot show what was lost
before it), when Redis lost the pool, when a block was taken back, and on
Bitcoin Cash Node at each block; never on a clock. After a crash of the node it gives the
node back what it keeps. Its records of the mempool, in its database,
keep the pool across a loss of Redis and a restart of the store.

## Setting it up

Start the node with the topics at one address: on Bitcoin Core,

```
-zmqpubhashtx=tcp://127.0.0.1:28332 -zmqpubhashblock=tcp://127.0.0.1:28332
-zmqpubsequence=tcp://127.0.0.1:28332
```

and on Bitcoin Cash Node the first two and `-zmqpubhashds`, at which
the store reads the node's double-spend proofs. A Bitcoin Core without
`sequence` is followed all the same: the coinbase of a block that it
forgets wakes the store, as on Bitcoin Cash Node; but the mirror of the
node's mempool needs it, and without it the pool takes nothing.

A Unix socket works too, and the two sides write it differently:

| Who | How the address is written |
| --- | --- |
| The store (`--node-zmq`) | `ipc:///run/node/zmq.sock` or `unix:/run/node/zmq.sock`: both mean the same |
| Bitcoin Core 32 (`-zmqpub…`) | `unix:/run/node/zmq.sock`. Given `ipc:///…` it says "Invalid port specified" and does not start |
| Bitcoin Cash Node 29 (`-zmqpub…`) | `ipc:///run/node/zmq.sock` |

This is **tested**: in the tests each node publishes on a Unix socket
that it makes itself, written as above. Neither node listens on a Unix
socket for its RPC, so the tests join a TCP port inside the container to
a socket (`--node-rpc-socket`).

Bitcoin Core has ZeroMQ only if it was built with it (`-DWITH_ZMQ=ON`);
Bitcoin Cash Node has it unless it was built without. The node must not
be pruned.

```
haskoin-store --net btc --node-rpc http://user:password@127.0.0.1:8332/ \
  --node-zmq tcp://127.0.0.1:28332
```

The store speaks the protocol of ZeroMQ itself and needs no library for
it. Blocks come one call each, as hexadecimal in JSON: slower than the
peer-to-peer protocol for the first sync of a chain, which is what the
bootstrap is for ([bootstrap.md](bootstrap.md)).

## How it is known

All of it is **tested** against Bitcoin Core and Bitcoin Cash Node in
Podman, but the walk, which is checked against a model.

| Test | What it shows |
| --- | --- |
| `Haskoin.Store.FollowSpec`, pure | Each step, and the walk against a node that reorganises at any moment, the walk included |
| `publishes` in `Haskoin.Store.NodeAxiomsSpec`, both nodes | The store's own subscriber hears what a node publishes: the id of each transaction, the hash of each block, the counters |
| `alone` in `Haskoin.Store.MempoolSpec`, both nodes | A store with no peer has the node's blocks, its mempool, what the node takes next, its next block, what a block taken back puts back in the mempool, and the new chain; it names the RPC and the socket as connected, and is healthy |
| `noPeerEver`, both nodes | The same from no chain at all, on a chain of more than 2,500 blocks, with three blocks taken back |
| `nodeStops`, both nodes | A node frozen (`SIGSTOP`) is said to be disconnected within the time of a call (three seconds in the test), and the check of the peers fails; it is followed again once it goes on (`SIGCONT`) |
| `nodeRestarts`, both nodes | A node stopped and started again, with no request of `/health` meanwhile, is followed again, with what it took and found once back |
| `readyAtOnce`, both nodes | The mempool is said to be in sync within seconds of a start, and after twenty blocks at once |
| `forgets` in `Haskoin.Store.NodeAxiomsSpec` (F3), both nodes | A node told to forget a block of a coinbase alone publishes no new tip, but the id of the coinbase, and Bitcoin Core the block disconnected on `sequence`, which the store's reader of it reads |
| `forgotten`, both nodes | A node told to forget a block of a coinbase alone is followed at once, with no request of `/health` |
| `staleCoinbase`, both nodes | The coinbase of a block that the node took back is not shown as unconfirmed |
| `hears`, Bitcoin Core | 800 transactions that the node took in seconds are in the store within five seconds of the last |
| `refusesRpcAlone` in `Haskoin.Store.MempoolSpec`, and `Haskoin.Store.CommandLineSpec` | The RPC without the ZeroMQ socket stops the store at once, with why; so do `--peer` and `--discover` with the RPC |
| The peers of the health check in `Haskoin.Store.WebSpec`, pure | The check passes while the RPC is connected and follows `--min-peers` otherwise; `nodes` and `min-peers` are added and nothing is renamed |

Not tested against a real node: a node on another network or pruned, and
bytes that are not the block asked for (the model has those); a first
sync of a real chain this way.
