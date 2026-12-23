# Following a node

How a store follows its full node through the node's RPC and ZeroMQ sockets. Read it to set a node up for a
store, or to learn what the store asks the node, when, and what makes it stop following. The node is the
operator's: given with `--node-rpc`, or found where `bitcoin-cli` finds it. The store never starts one
([pod.md](pod.md) has the image with the nodes). The code is `Haskoin.Store.Node.Link` (the link),
`Haskoin.Store.Follow` (the plan, pure) and `Haskoin.Store.Follower` (the follower), on the clients of
haskoin-core (`Haskoin.Bitcoind.Rpc`, `Haskoin.Bitcoind.Zmq`) and `Haskoin.Store.Node.Rpc`.

## In short

The store takes the node's best chain and mempool as true: it checks no rule of the chain and no transaction.
It asks the node over RPC and hears changes over ZeroMQ. It reads nothing on a clock while all is well. It
takes no part in the peer-to-peer network. It publishes transactions through the node's RPC
([publishing.md](publishing.md)) and keeps its mempool as the node's ([mempool-mirror.md](mempool-mirror.md)).
The node runs on the store's machine, and the store reads its files in place.

The store is given no ZeroMQ address. It asks the node where it publishes each topic (`getzmqnotifications`,
`Haskoin.Store.Node.Topics`) and connects to each address that carries a topic it hears (`hearNode` of
`Haskoin.Store.Node.Link`). A node that lacks a needed topic is refused at the start, with the lines to add
([Setting it up](#setting-it-up)). The start decides which node to follow (`Haskoin.Store.Resolve`, effects in
`Haskoin.Store.Start`; the README, "Running", has the rule):

| Given | What the store does |
| --- | --- |
| `--node-rpc` | It follows that node, on the network the node runs, or refuses a node of another network than `--net` |
| nothing | It follows the node `bitcoin-cli` finds; if none runs there, it does not start and says to give `--node-rpc` |

## Words used here

The shared words (store, node, the pool) are in [README.md](README.md). This page adds these.

| Word | What it means here |
| --- | --- |
| **RPC** | The interface of a node that answers questions over HTTP, with a password (`--node-rpc`). |
| **ZeroMQ** | A way for a program to publish messages that others subscribe to. Both Bitcoin Core and Bitcoin Cash Node can publish this way. |
| **topic** | The kind of a published message: `hashtx` for a transaction, `hashblock` for a block. |
| **counter** | A number in each published message, one more than in the last of its topic. A gap says that messages were lost. |
| **the tip** | On this page: the best block of the store's own database. The fleet tip, which requests are answered from, is another thing ([one-fleet.md](one-fleet.md)). |
| **the link** | The RPC and the subscription together. It is up while the last call of the RPC answered and the subscription is made. |
| **a session** | The time from the link coming up to its going down. |
| **the follower** | The part of the store that follows the node's chain (`Haskoin.Store.Follower`). |
| **a walk** | One round of the follower: it asks the node where its best chain is, and takes blocks in or back until the store's tip is the node's best block, or until it must wait. |
| **behind** | The node does not have the tip, and its best chain does not reach the tip's height: it crashed before it flushed its newest blocks, or is still downloading or connecting blocks. |

## What a node publishes

Each message has a topic, a body and a counter.

| Topic | Body | Bitcoin Core 32 | Bitcoin Cash Node 29 |
| --- | --- | --- | --- |
| `hashtx` | the id of a transaction | yes | yes |
| `hashblock` | the hash of a block | yes | yes |
| `rawtx`, `rawblock` | the transaction or the block itself | yes | yes |
| `sequence` | every change of the mempool and the tip | yes | no |
| `hashds`, `rawds` | a double-spend proof | no | yes |

A transaction is published when the node takes it into its mempool, when a block that has it becomes the tip,
and when that block leaves the node's chain. The coinbase of such a block is published too, though no mempool
has it: the store never puts a coinbase in the pool. A block is published when it becomes the tip, once for a
whole reorganisation, and not during the initial download. The node writes the block and its undo data before
it publishes, and the RPC may show the new tip before the message arrives.

The store subscribes to `hashblock` on both nodes, `hashtx` on Bitcoin Cash Node and `sequence` on Bitcoin
Core. On Bitcoin Core `sequence` says all that `hashtx` would, and `hashtx` would cost a reading of the whole
mempool at most blocks: the node publishes it for every transaction of a block at once and drops what goes past
a thousand messages waiting. A topic the store did not subscribe to is not sent to it. From `sequence` the
store reads the blocks connected (`C`) and disconnected (`D`), one message each, so a block the node is told
to forget is heard too. The mempool changes it carries (`A`, `R`) go to the mirror of the node's mempool.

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

Nothing on a clock. The follower asks the node where its best chain is when one of these happens:

1. **The link comes up.** The node may have moved while nobody listened. This is the store's first walk too.
2. **`hashblock`**: the node has a new tip.
3. **A gap of a counter**: a `hashblock` may be lost. A node restarted counts from nothing, which is such a gap.
4. **A block disconnected or connected on `sequence`** (Bitcoin Core): the node moved its chain. A node told to
   forget blocks (`invalidateblock`, `parkblock`) moves it and publishes no `hashblock`.
5. **A transaction that the store has in a block, published as entering the node's mempool**: the node took
   that block back. This is how Bitcoin Cash Node, which has no `sequence`, shows a forced disconnect: it
   publishes every transaction of a disconnected block, the coinbase too, so even a block of a coinbase alone
   is heard.
6. **A request of `/health` that finds another best block than the follower knows.** This is how a store
   follows a node in its initial download, which publishes no block.
7. **The end of its own walk.** The follower asks again after each round that took a block in or back, so a
   block that the node found meanwhile is not left behind.

Events that come during a walk count as one: the next walk asks the node anew and sees all of them. Every move
of the node's chain is heard on both nodes, forced ones included, with no request of `/health`. Bitcoin Core
shows a forced disconnect twice, by `sequence` and by the coinbase; Bitcoin Cash Node by the coinbase alone.

## How the store walks the node's chain

Each step is decided from fresh answers of the node (`next` of `Haskoin.Store.Follow`):

1. The node does not have the tip on its best chain (`getblockheader` says `confirmations` -1, or does not
   know the block): ask for the block of the node's best chain at the tip's height (`getblockhash`).
   - Another block is there: take the tip back, to a depth of a hundred blocks at most (see "A reorganisation too
     deep" below).
   - No block is there, and the node has the tip off its best chain (it shortened its chain, as with
     `invalidateblock`): take the tip back.
   - No block is there, and the node does not have the tip: the node is behind. Take nothing back and wait for
     the node's next block.
2. The tip is the node's best block (`getbestblockhash`): nothing to do.
3. Otherwise take in the blocks at the next heights, up to a hundred a round: their hashes come in one batch
   of `getblockhash`, and each block from the node's block files ([shared-files.md](shared-files.md)). The
   store asks the node for no block.

The rule: the store takes a block back only when the node says its best chain does not hold it, never because
the node is behind. It takes back one block at a time, reading no file of the node, and decides again after
each. Reorganisations are rare, so the import of a block on the tip, the path that must be fast, pays nothing
for them.

Each block is checked before it is imported: its bytes must hash to the block asked for, it must have the transactions
of its Merkle root, and it must build on the tip. A block that does not build on the tip means the node moved: the
store asks again. The store records the places of the block and its undo record when it imports the block and copies
nothing ([block-files.md](block-files.md)). No rule of the chain is checked. The store updates its watch of the node's
files before each walk, and checks the places of its chain after the node restarted, and at its first walk unless it
did so before in the same run of the node ([shared-files.md](shared-files.md)).

A read that gives wrong bytes, or that the node's files cannot give, ends the walk at once with that problem.
A read of a block that the node forgot since it named it gives nothing, and the walk asks again.

## The two waits

The store has two waits. Both copy the nodes' own and are fields of `StoreClocks` (`rpcServerTimeout`, `rpcWait`), so
tests can shorten them:

| Wait | Value | Source | What it does |
| --- | --- | --- | --- |
| an RPC call | 30 s | default of `-rpcservertimeout` | A longer call marks the RPC down and ends the session |
| retrying the link | 1 s | `bitcoin-cli -rpcwait` | Only while the link is down. No event says the node is back |

`untilAnswered` (`Haskoin.Store.Node.Rpc`) is the one loop that asks the node until it answers: it runs the
call, and while the call says why it has no answer, it tells why, waits `rpcWait` and runs it again. Start,
`Haskoin.Store.Prepare` and the node manager use it. It has no bound of its own.

## What `/health` says

The answer has a check of type `node` (`NodeHealth` of
`Haskoin.Store.Data`, in haskoin-client; `followHealth` of
`Haskoin.Store.Manager.Node` fills it).
Its `data` has these fields ([README](../README.md), "Health", has the
whole format):

| Field | True when |
| --- | --- |
| `rpc` | the node answered its last call of the RPC |
| `zmq` | the subscription to its ZeroMQ messages is connected, and nothing else |
| `synced` | the node says that it is out of its initial block download; always true on regtest, where the flag only says that the last block is more than a day old |
| `following` | the follower has not stopped ([What stops the store](#what-stops-the-store)), and owes no check of the store's chain: none runs, and none is due |
| `stop` | (a text, or `null`) why the follower stopped |
| `checking` | (an object `{"done": N, "total": M}`, or `null`) how far the check of the store's chain has gone: the blocks looked at, of how many. A check that is due and has not begun is `{"done": 0, "total": M}`, M the blocks that the last check looked at |
| `reorganising` | the store takes in a reorganisation of the node's chain |

On regtest the node's own flag is not read: a private chain has no network to be behind, so `synced` is true,
and a store with an empty database starts at once. The check `blocks` has no age limit there unless
`--block-timeout` gives one (`-1` means no limit on any network).

The check fails unless `rpc`, `zmq`, `synced` and `following` are all
true; it is never degraded. `following` is true exactly when `stop` and
`checking` are both `null`. `reorganising` decides nothing.

While the store waits for the node's initial block download to end (`Haskoin.Store.Prepare`), a server of its
own answers `/health` (`Haskoin.Store.Web.Preparing`): 503, with a check `service` and a failing check
`preparation` in place of the others. `preparation` says what the store is doing (`The store is not ready: it
waits for its node's initial block download to end, at block 812 of 925301 headers.`), with the phase and the
heights in its `data`. A downloading node publishes no block until it has the chain, so each request of
`/health` makes the store ask again (`getblockchaininfo`, one call at a time, shared by the requests that come
meanwhile). While it waits, the store logs one warning for each ZeroMQ endpoint that does not speak as a node
(a protocol error: a wrong address), and one line when that ends.

The `text` of the check is a sentence for people. `stop` says why the
follower stopped, in the follower's own words. During the first check of the
store's chain since the store or its node started, `stop` is `null` and
`checking` says how far the check has gone (`{"done": 500, "total": 2100}`);
the `text` then says it as a step of the start (`The store is not following
its node yet: it is checking where the node's files hold the blocks of its
chain, at block 500 of 2100.`, `checkingText` of haskoin-client), and not in
the words of a stop, which are kept for a follower that has stopped.

A check is due from the start of the store, unless the node has not started again since the last one
([shared-files.md](shared-files.md), "What a restart remembers"), and from the moment the link loses a session of
the node, until a walk after the next session has checked. Meanwhile `checking` says so, at block 0, and the store
does not claim to follow its node. A restarted node may hold blocks at other places, and a store that said
`following` before its check began would look healthy and then fail the client's next request (`followerChecking`
of `Haskoin.Store.Follower`).

A gap in the ZeroMQ messages leaves `zmq` true: the mirror reads the node's mempool again and the follower asks
for its best block again. While the repair lasts, `dirty` of the check `mempool` shows it for the pool (it
fails nothing), and the check `blocks` for the chain.

The `ok` of the whole answer is true when no check fails: the node's, and the blocks (the database keeps up with
the node's headers and the best block is recent), as `Health` of
`Haskoin.Store.Data` has it. Each request of `/health` asks the link to look at the node (a call of
`getblockchaininfo`) and is answered at once from what the store knows. A node that hangs is reported
disconnected once the first such call has run out of its 30 seconds.

## What stops the store

The follower (`Haskoin.Store.Follower`) stops following for the causes
below. Each logs an error once for each new reason, makes the check
`node` of `/health` say that the store is not following (`following`
false, and the reason in `stop`), and leaves the
store answering from its own chain all the while. The follower records
how each can end (`StopKind`).

A stop is either for good, until the store is started again, or ended by an event. A walk that finds the
same node and files would do the same work and stop again, so the stopped walk keeps what it saw
(`StopWitness`): the node's best block, and the state of the node's files (`filesWitness` of
`Haskoin.Store.Node.Shared`: the manifests and logs of the block index, and the size and time of each block and
undo file not left for good). At each event the follower looks again, at the cost of one call and the listing
of a folder, and walks only when something changed or a new session of the link began (`walkDue`). The stop
lasts meanwhile, and `/health` says why.

| Cause | Kind | What ends it |
| --- | --- | --- |
| The node is behind the store: it does not have the store's tip, and its best chain is shorter, as after a crash before it flushed its files (`Behind`, naming both heights) | `Walked` | The node's next best block, a change of its files, or a new session of the link |
| The node gives bytes that do not hash to the block asked for (`WrongBytes`) | `Walked` | A change of the node's files or of its best block, or a new session of the link |
| The node's files do not give a block that the node has (`FilesWrong`, `FilesBroken`): its bytes are not the block, or no undo record of the block is there, or a block of the store's chain that the node has is not in them | `Walked` | A change of the node's files, the node's next best block, or a new session of the link. The check of the store's chain (`checkChain` of the follower) is then made again until it passes |
| The node's files or its block index cannot be read (`NodeUnreadable`, `IndexUnreadable`) | `Walked` | The node's next best block, or a new session of the link (a change of the rights on a folder shows nowhere else) |
| The node's files were replaced or cut: a durable block moved, a file shrank, or the first block is another network's (`DurableMoved`, `FileShrank`, `GenesisDiffers`; [shared-files.md](shared-files.md)) | `Lasting` | Nothing: only a new database mends what the store recorded of the files |
| The node is on another network, is not the kind of node that the network needs, or is pruned (`checkNode` of `Haskoin.Store.Node.Link`, `followerRefuse`) | `Unfollowable` | The next session of the link that finds the node right (`followerAccept`); the follower does not walk until then. A request of `/health` makes the link look at the node again |
| An import cannot use the undo record of its block (`UndoNotRead`), as when the node removed the file since the block was found | `Walked` | A change of the node's files, the node's next best block, or a new session of the link |
| An import or a revert fails for another reason (`ImportFailed`), as when the store lacks a coin that a block spends | `Lasting` | Nothing: only a new bootstrap mends the coins |

A stop of kind `Walked` is cleared by the walk that follows the node again. Only the first row comes from a crash of
the node: the others are faults of the node, of its files or of the store's own coins. A walk that fails for another
reason (a call the node did not answer, a node going down) is no stop: the follower logs a warning and walks again at
the next event.

### A reorganisation too deep

The store takes back its newest blocks from memory, and keeps a hundred of them. A reorganisation whose fork is more
than a hundred blocks below the highest block that the store has been at since it started is not a stop of the
follower: the walk ends refused (`TooDeep`), the follower writes a marker of its own (`rebuild`), and the store stops
as at any stop, leaving its fleet and giving up the keeping if it had it. The program exits with status 75, and
whatever runs the store starts it again. The next start deletes the database and builds it again from the node's
files ([bootstrap.md](bootstrap.md)); `/health` answers 503 with the check `preparation` meanwhile. Blocks that
the store takes back within a hundred need nothing from the node's files.

## The mempool

The pool of the fleet mirrors the mempool of the keeper's node: what the node takes enters the pool, and what
it lets go leaves it. The store judges nothing, and reads the node's whole mempool only after an event (a new
subscription, a lost message, a block taken back, and on Bitcoin Cash Node each block), never on a clock.
Details and guarantees: [mempool-mirror.md](mempool-mirror.md#in-short).

## Setting it up

Start the node with its topics published, at one address or several. On Bitcoin Core:

```
-zmqpubhashblock=tcp://127.0.0.1:28332 -zmqpubsequence=tcp://127.0.0.1:28332
```

On Bitcoin Cash Node, `-zmqpubhashblock`, `-zmqpubhashtx` and `-zmqpubhashds`. The store needs `hashblock` of
both nodes, `hashtx` of Bitcoin Cash Node and `sequence` of Bitcoin Core (by which the mirror hears what enters
and leaves the node's mempool): it refuses a node that publishes one of them nowhere, with the lines to add
(`zmqAdvice` of haskoin-core). A Bitcoin Core that also publishes `hashtx` is followed as is: the store does
not subscribe to it. `hashds` (double-spend proofs) is wanted, not needed: a Bitcoin Cash Node without it is
followed, the log says once what adding it gives, and the proofs are read at each reading of the mempool.
Topics on several addresses are heard on one connection to each address. Each topic is heard at one address, so
its counter shows losses as with one address.

A Unix socket works for ZeroMQ, and the two sides write it differently:

| Who | How the address is written |
| --- | --- |
| The store, as the node lists it | `ipc:///run/node/zmq.sock` or `unix:/run/node/zmq.sock`: both mean the same |
| Bitcoin Core 32 (`-zmqpub…`) | `unix:/run/node/zmq.sock`. Given `ipc:///…` it says "Invalid port specified" and does not start |
| Bitcoin Cash Node 29 (`-zmqpub…`) | `ipc:///run/node/zmq.sock` |

Only ZeroMQ can use a Unix socket: the node's RPC is reached on a TCP port only. Bitcoin Core has ZeroMQ only
if built with `-DWITH_ZMQ=ON`; Bitcoin Cash Node has it unless built without. The node must not be pruned.

```
haskoin-store                       # the node that bitcoin-cli reaches
NODE_RPC=http://user:password@127.0.0.1:8332/ haskoin-store --node-blocks /srv/bitcoin/blocks
```

The store speaks ZeroMQ itself and needs no library. The node must run on the store's machine, or its `blocks`
folder be mounted there ([fleet.md](fleet.md)), with files the store can read: the store reads each block in
the node's block files and does not start without them ([shared-files.md](shared-files.md)). A new store builds
its database from those files by the bootstrap ([bootstrap.md](bootstrap.md)), with the node's index of coin
statistics (`coinstatsindex=1`).

## How it is checked

The plan of the walk is pure and runs against a model of a node (`Haskoin.Store.FollowSpec`). The rest runs
against real Bitcoin Core and Bitcoin Cash Node in Podman: what the subscriber hears
(`Haskoin.Store.NodeAxiomsSpec`), the follower, restarts and frozen nodes (`Haskoin.Store.MempoolSpec`), the
choice of the node (`Haskoin.Store.ResolveSpec`, `Haskoin.Store.StartSpec`), the body of `/health`
(`Haskoin.Store.WebSpec`), and that the RPC methods in the code are those of the README's whitelist
([The node's RPC methods](../README.md#the-nodes-rpc-methods))
(`overRpc` in `NodeAxiomsSpec`, `Haskoin.Store.Node.RpcSpec`). [testing.md](testing.md) says how to run them.
