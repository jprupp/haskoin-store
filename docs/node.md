# Following a node

How a store follows a full node, through the node's RPC and its ZeroMQ
sockets: the only way a store runs. The node is the operator's, given
(`--node-rpc`) or found where `bitcoin-cli` finds it; the store never
starts one ([containers.md](containers.md) has the images of both
nodes). The store takes no part in the peer-to-peer network. The code
is `Haskoin.Store.Node.Link` (the
link), `Haskoin.Store.Follow` (the plan, pure), `Haskoin.Store.Follower`
(the follower), on the clients of haskoin-core (`Haskoin.Bitcoind.Rpc`,
`Haskoin.Bitcoind.Zmq`), with what the store adds to them in
`Haskoin.Store.Node.Rpc`.

## In short

The store takes the node's best chain and its mempool, and believes
them: the node is the judge of what it takes, and the store checks
nothing of the rules of the chain, nor of any transaction. It asks the node through its RPC, and
hears what changes through its ZeroMQ socket. It reads nothing on a
clock while all is well.

Both are needed, and the store is given neither address of ZeroMQ: it
asks the node where it publishes each topic (`getzmqnotifications`,
`Haskoin.Store.Node.Topics`), and connects to each address that carries
one that it hears (`hearNode` of `Haskoin.Store.Node.Link`). Which node
it follows is decided at its start (`Haskoin.Store.Resolve`, effects in
`Haskoin.Store.Start`; the README, "Running", has the rule):

| Given | What the store does |
| --- | --- |
| `--node-rpc` | It follows that node, on the network that the node says it runs, or refuses one of another network than `--net` |
| nothing | It follows the user's node, found where `bitcoin-cli` with no argument finds it, on its network; when nothing runs there, it does not start, and says to give `--node-rpc` |

A node that lacks a topic that the store needs is refused at the start,
with the lines to add to its configuration ([Setting it up](#setting-it-up)).

The store does not take part in the peer-to-peer network: it serves no
peer and asks none, and the options of that mode (`--discover`,
`--listen` and the rest) do not exist. It publishes transactions through the node's
RPC ([publishing.md](publishing.md)), and keeps its mempool as that of the
node ([mempool-mirror.md](mempool-mirror.md)). The node runs on the
store's machine, whose files the store reads in place.

## Words used here

The shared words (store, node, the pool) are in
[README.md](README.md). This page adds these.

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

A transaction is published when the node takes it into its mempool,
again when a block that has it becomes the tip, and a third time when
that block stops being part of the node's chain. The coinbase of such a
block is published too, though no mempool has it: the store never takes
a coinbase into the pool (`staleCoinbase` in
`Haskoin.Store.MempoolSpec`, on Bitcoin Cash Node, whose `hashtx` the
store hears; on Bitcoin Core it hears `sequence`, which says nothing of a
coinbase).

A block is published when it becomes the tip, once for a whole
reorganisation, and not while the node is in its initial download. The
block and its undo data are written before the message goes out, and
the RPC may show the new tip before the message does.

The store subscribes to `hashblock` on both nodes, to `hashtx` on
Bitcoin Cash Node, and to `sequence`, which Bitcoin Cash Node does not
publish, on Bitcoin Core. On Bitcoin Core `sequence` says all that
`hashtx` would, and `hashtx` would cost a reading of the whole mempool at
most blocks: the node publishes it for every transaction of a block at
once, through the socket that carries `sequence` too, and drops what goes
past a thousand messages waiting, of every topic of that socket. A topic
that the store did not subscribe to is not sent to it at all.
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
both nodes: `forgets` in `Haskoin.Store.NodeAxiomsSpec` tells each node
to forget a block of a coinbase alone, and the store that follows it
takes it back within the same moment, with no request of `/health`. On Bitcoin Core the store
hears it twice, by `sequence` and by the coinbase; with the second taken
away, Bitcoin Core is still followed at once and Bitcoin Cash Node is
not, which is how each of the two was seen to work.

## How the store walks the node's chain

Each step is decided from fresh answers of the node (`next` of
`Haskoin.Store.Follow`):

1. The node does not have the tip on its best chain (`getblockheader`
   says `confirmations` -1, or does not know the block): the store asks
   for the block of the node's best chain at the tip's height
   (`getblockhash`).
   - Another block is there: take the tip back, at any depth.
   - No block is there, and the node has the tip off its best chain (the
     node shortened its chain, as with `invalidateblock`): take the tip
     back.
   - No block is there, and the node does not have the tip: the node is
     behind. The store takes nothing back, and waits for the node's next
     block (`Behind`, below).
2. The tip is the node's best block (`getbestblockhash`): nothing to do.
3. Otherwise take in the blocks at the next heights, up to a hundred in
   a round: their hashes come in one batch of `getblockhash`, and each
   block from the node's block files, read where the node wrote it
   ([shared-files.md](shared-files.md)). The store asks the node for no
   block.

The rule in one sentence: the store takes a block back only when the
node says that its best chain does not hold it, never because the node is
behind. The store takes one block back at a time, from the node's files
alone, and decides again after each. A block taken back costs two calls
of the node more than one imported; reorganisations are rare, and the
import of a block on the tip, the path that must be fast, pays nothing
for them.

Each block is checked before it is imported: its bytes must hash to the
block asked for, and it must have the transactions of its Merkle root,
and build on the tip. A block that does not build on the tip means that
the node moved: the store asks again. The store records the places of
the block and of its undo record in the batch of the import, and copies
nothing ([block-files.md](block-files.md)). No rule of the chain is
checked.

The store also updates its watch of the node's files before each walk,
and checks the places of its chain at its first walk, after each new
session of the link and after the node started again
([shared-files.md](shared-files.md)).

The walk is tested against a model of a node whose best chain moves at
any moment, the walk included (`Haskoin.Store.FollowSpec`):
reorganisations of any depth, shortened chains, and a node that forgets
its newest blocks in a crash and is given them again or makes others over
their places. The walk ends on the node's best chain, or waits while the
node is behind, or stops at a block that the node's files lost; it takes
every block in on its tip, takes no block back because the node is
behind, and takes nothing of bytes that are not the block asked for.
A read that gives such bytes, or that the node's files cannot give, ends
the walk at once with that problem, and the store holds nothing of it.
A read of a block that the node forgot since it named it gives nothing,
and the walk asks again.

## The two waits, and where they come from

Two waits are left, both those of the nodes themselves:

| Wait | Value | Source | What it does |
| --- | --- | --- | --- |
| a call of the RPC | 30 seconds | `DEFAULT_HTTP_SERVER_TIMEOUT` in `src/httpserver.h` of Bitcoin Core and of Bitcoin Cash Node: the default of `-rpcservertimeout` | A call that takes longer marks the RPC down, and ends the session. After it the node itself has given up on the request |
| trying the link again | 1 second | `bitcoin-cli -rpcwait`: `UninterruptibleSleep(1s)` in `ConnectAndCallRPC` of `src/bitcoin-cli.cpp` of Bitcoin Core, `MilliSleep(1000)` in `CommandLineRPC` of `src/bitcoin-cli.cpp` of Bitcoin Cash Node | Only while the link is down; it stops the moment that the link is up. No event says that the node is back |

Both are fields of `StoreClocks` (`rpcServerTimeout`, `rpcWait`), so
that the tests can shorten them.

## What `/health` says

The answer has a check of type `node` (`NodeHealth` of
`Haskoin.Store.Data`, in haskoin-core; `followHealth` of
`Haskoin.Store.Manager.Node` fills it), in place of the section of peers
of 2.2.0.
Its `data` has these fields ([README](../README.md), "Health", has the
whole format):

| Field | True when |
| --- | --- |
| `rpc` | the node answered its last call of the RPC |
| `zmq` | the subscription to its ZeroMQ messages is connected, and nothing else |
| `synced` | the node says that it is out of its initial block download |
| `following` | the follower has not stopped ([What stops the store](#what-stops-the-store)), and owes no check of the store's chain: none runs, and none is due |
| `stop` | (a text, or `null`) why the follower stopped |
| `checking` | (an object `{"done": N, "total": M}`, or `null`) how far the check of the store's chain has gone: the blocks looked at, of how many. A check that is due and has not begun is `{"done": 0, "total": M}`, M the blocks that the last check looked at |
| `reorganising` | the store takes in a reorganisation of the node's chain |

The check fails unless `rpc`, `zmq`, `synced` and `following` are all
true; it is never degraded. `following` is true exactly when `stop` and
`checking` are both `null`. `reorganising` decides nothing.

Before the store follows its node, while it waits for the node's initial
block download to end (`Haskoin.Store.Prepare`), a server of its own answers `/health`
(`Haskoin.Store.Web.Preparing`): 503, with a check `service` and a check
`preparation` in place of the others, which fails and says what the store
is doing, as `The store is not ready: it waits for its node's initial
block download to end, at block 812 of 925301 headers.`, with the phase
and the heights in its `data`. A node that downloads publishes no block
until it has the chain, so each request of `/health` makes the store ask
the node again (`getblockchaininfo`, one call at a time, shared by the
requests that come meanwhile), and is answered with what the node says
then; nothing asks on a clock.

The `text` of the check is a sentence for people: the state of each
check and of the setup. `stop` says why the follower stopped, in the
follower's own words. During the first check of the store's chain since
the store or its node started, before the follower asks for the node's
best block, `stop` is `null` and `checking` says how far the check has
gone (`{"done": 500, "total": 2100}`). The `text` of the check says it as
a step of the start: `The store is not following its node yet: it is
checking where the node's files hold the blocks of its chain, at block 500
of 2100.` (`checkingText` of haskoin-core), and not in the words of a stop
(`The store no longer follows the node's chain...`), which are kept for a
follower that has stopped.

A check is due from the start of the store, and from the moment the link
loses a session of the node, until a walk after the next session has
checked; `checking` says so meanwhile, at block 0, and the store does not
say that it follows its node. A node that stopped and started again may
hold the blocks at other places, and the store's mirror reads the new
mempool as soon as the link is back: a store that said `following` then,
and began its check a moment later, looked healthy and in step to a
client, and failed the client's next request
(`followerChecking` of `Haskoin.Store.Follower`; tested by `nodeRestarts`
of `MempoolSpec`, which watches every change of the health while the node
starts again).
([shared-files.md](shared-files.md), "Checking the store's chain").

A gap in the ZeroMQ messages, which the store sees by their counters,
leaves `zmq` true: the mirror reads the node's mempool again, and the
follower asks the node for its best block again. While the repair lasts,
`dirty` of the check `mempool` shows it for the pool, a fact that fails
nothing, and the check `blocks` for the chain, until the blocks that the
answer names are in.

The `ok` of the whole answer is true when no check fails: the node's,
the blocks (the database keeps up with the node's headers, and the best
block is recent) and the database (it takes writes), as
`Health` of `Haskoin.Store.Data` has it.

Each request of `/health` asks the link to look at the node (a call of
`getblockchaininfo`), and is answered without waiting for it, from what
the store knows. So `/health` never waits for the node. A node that
hangs is said to be disconnected by the requests that come once the call
of the first has run out of its 30 seconds. The health that the web
server works out by its own clock asks nothing of the node.

## What stops the store

The follower (`Haskoin.Store.Follower`) stops following for the causes
below. Each logs an error once for each new reason, makes the check
`node` of `/health` say that the store is not following (`following`
false, and the reason in `stop`), and leaves the
store answering from its own chain all the while. The follower records
how each can end (`StopKind`).

A stop is either for good, until the store is started again, or ended
by an event. A stop that an event can end is not tried again at every
event: a walk that would find the same node and the same files would do
the same work again (the take-backs and the looks in the files that led
to the stop) and stop again. So the walk that stops keeps what it saw
when it began (`StopWitness`): the node's best block, and the node's files
(`filesWitness` of `Haskoin.Store.Node.Shared`: the names of the
manifests and the sizes of the logs of the block index, and the size and
the time of the last change of each block and undo file that is not left
for good). At each event, the follower looks at them again, which costs
one call of the node and the listing of a folder, and walks only once
one changed, or when a new session of the link began (`walkDue`). The
stop lasts meanwhile, and `/health` says why.

| Cause | Kind | What ends it |
| --- | --- | --- |
| The node is behind the store: it does not have the store's tip, and its best chain is shorter, as after a crash before it flushed its files (`Behind`, naming both heights) | `Walked` | The node's next best block, or a change of its files, or a new session of the link: a walk then follows the node once it has the blocks again, or takes the tip back once its best chain holds another block at that height |
| A block that the store must take back is no longer in the node's files: the node forgot it in a crash, wrote other blocks over its place, and its best chain holds another block at that height (`Gone`, naming both blocks; [shared-files.md](shared-files.md), "A block that the files lost") | `Lasting` | Nothing: the store keeps no copy of a block, and only a new database mends it: stop the store, delete its database, and start it |
| The node gives bytes that do not hash to the block asked for (`WrongBytes`) | `Walked` | A change of the node's files or of its best block, or a new session of the link |
| The node's files do not give a block that the node has (`FilesWrong`, `FilesBroken`): its bytes are not the block, or no undo record of the block is there (none whose checksum fits it, or the store does not know an output that the block spends), or a block of the store's chain that the node has is not in them | `Walked` | A change of the node's files: a record written, a flush, a start of the node, a file written over in place; or the node's next best block, or a new session of the link. The walk then looks again, and the check of the store's chain (`checkChain` of the follower) is made again until it passes |
| The node's files or its block index cannot be read (`NodeUnreadable`, `IndexUnreadable`) | `Walked` | The node's next best block, or a new session of the link: nothing that the store can see marks a change of the rights on a folder, and a look then costs one read |
| The node's files were replaced or cut: a durable block moved, a file shrank, or the first block is another network's (`DurableMoved`, `FileShrank`, `GenesisDiffers`; [shared-files.md](shared-files.md)) | `Lasting` | Nothing: it lasts until the store is started again, and only a new database mends what the store recorded of the files |
| The node is on another network, is not the kind of node that the network needs, or is pruned (`checkNode` of `Haskoin.Store.Node.Link`, found by a session of the link, `followerRefuse`) | `Unfollowable` | The next session of the link that finds the node right (`followerAccept`). The follower walks not at all until then. A request of `/health` makes the link look at the node again, which ends the session and starts another one second later; no clock does it |
| An import or a revert fails (`ImportFailed`), as when the store lacks a coin that a block spends: its coins are not the node's chain | `Lasting` | Nothing: it lasts until the store is started again, and only a new bootstrap mends the coins |

A stop of kind `Walked` is cleared by the walk that follows the node
again (the log says so). The first two rows are the only ones that a
crash or a reorganisation of the node brings about: the others are
faults of the node, of its files, or of the store's own coins.

A walk that fails for another reason (a call that the node did not
answer, a node that is going down) is no stop: the follower logs a
warning, and walks again at the next event.

## The mempool

The pool of the fleet mirrors the mempool of the node of the store that
keeps it: what the node takes enters the pool, and what it lets go
leaves it. The store judges nothing, and reads the node's whole mempool
only after an event (a new subscription, a lost message, a block taken
back, and on Bitcoin Cash Node each block), never on a clock. How, and
what is guaranteed: [mempool-mirror.md, "In short"](mempool-mirror.md#in-short).

## Setting it up

Start the node with its topics published, at one address or several:
on Bitcoin Core,

```
-zmqpubhashblock=tcp://127.0.0.1:28332 -zmqpubsequence=tcp://127.0.0.1:28332
```

and on Bitcoin Cash Node `-zmqpubhashblock`, `-zmqpubhashtx` and
`-zmqpubhashds`, at which the store reads the node's double-spend
proofs. A node that publishes `hashtx` as well is followed as it is: the
store does not subscribe to it on Bitcoin Core. The store needs
`hashblock` of both nodes, `hashtx` of Bitcoin Cash Node, and `sequence`
of Bitcoin Core, by which the mirror of the node's mempool hears what
enters and leaves it: a node
that publishes one of them nowhere is refused at the store's start, with
the lines to add (`zmqAdvice` of haskoin-core). `hashds` is wanted, not
needed: a Bitcoin Cash Node without it is followed, the log says once
what adding it gives, and the proofs are read at each reading of the
mempool. Topics on several addresses are heard on one connection to each
address; each topic is heard at one address, so its counter tells its
losses as with one.

A Unix socket works too, and the two sides write it differently:

| Who | How the address is written |
| --- | --- |
| The store, as the node lists it | `ipc:///run/node/zmq.sock` or `unix:/run/node/zmq.sock`: both mean the same |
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
haskoin-store                       # the node that bitcoin-cli reaches
NODE_RPC=http://user:password@127.0.0.1:8332/ haskoin-store --node-blocks /srv/bitcoin/blocks
```

The store speaks the protocol of ZeroMQ itself and needs no library for
it. The node must run on the store's machine, or its `blocks` folder be
mounted there ([fleet.md](fleet.md)), with files that the store can
read: the store reads each block in the node's block files, and does not
start without them ([shared-files.md](shared-files.md)). A new store
builds its database from those files by the bootstrap
([bootstrap.md](bootstrap.md)), with the node's index of coin statistics
(`coinstatsindex=1`).

## How it is known

All of it is **tested** in Podman, but the walk, which is checked against
a model: against both nodes where the store takes another path on Bitcoin
Cash Node, and against Bitcoin Core alone where it does not.

| Test | What it shows |
| --- | --- |
| `Haskoin.Store.FollowSpec`, pure | Each step, and the walk against a node that reorganises at any moment, the walk included |
| `publishes` in `Haskoin.Store.NodeAxiomsSpec`, Bitcoin Cash Node | The store's own subscriber hears what a node publishes: the id of each transaction, the hash of each block, the counters. The `sequence` of Bitcoin Core and its counter are heard by `lost` of `Haskoin.Store.MirrorNodeSpec` |
| `alone` in `Haskoin.Store.MempoolSpec`, Bitcoin Cash Node | A store has the node's blocks, its mempool, what the node takes next, its next block, what a block taken back puts back in the mempool, and the new chain; it names the RPC and the socket as connected, and is healthy |
| `noPeerEver`, Bitcoin Core | The same from no chain at all, on a chain of more than 2,500 blocks, with three blocks taken back; the mempool is not said to be in sync before the store has every block, and is said to be in sync, and primed, within the time of a call after |
| `nodeStops`, Bitcoin Core | A node frozen (`SIGSTOP`) is said to be disconnected (`rpc` false) within the time of a call (three seconds in the test); it is followed again once it goes on (`SIGCONT`) |
| `nodeRestarts`, Bitcoin Core | A node stopped and started again, with no request of `/health` meanwhile, is followed again, with what it took and found once back |
| `readyAtOnce`, Bitcoin Core | The mempool is said to be in sync within seconds of a start, and after twenty blocks at once |
| `forgets` in `Haskoin.Store.NodeAxiomsSpec` (F3), both nodes | A node told to forget a block of a coinbase alone publishes no new tip, but the id of the coinbase, and Bitcoin Core the block disconnected on `sequence`, which the store's reader of it reads; a store that follows the node takes the block back at once, with no request of `/health` |
| `staleCoinbase`, Bitcoin Cash Node | The coinbase of a block that the node took back is not shown as unconfirmed |
| `hears`, Bitcoin Core | 800 transactions that the node took in seconds are in the store within five seconds of the last |
| `refusesRpcAlone` in `Haskoin.Store.MempoolSpec`, and `Haskoin.Store.CommandLineSpec` | A store given no node stops at once, with why; `--node-zmq`, `--own-node`, `--peer` and the options of the peer-to-peer mode are refused as unknown |
| `Haskoin.Store.ResolveSpec`, pure | The decision of the node and of the network, for every network given or none against every outcome of the look and every answer of a node; no node, no Redis; a node with an unchecked snapshot |
| `Haskoin.Store.Node.TopicsSpec`, pure | Where to hear a node from its `getzmqnotifications`: one address or several, a needed topic missing, `hashds` missing |
| `Haskoin.Store.StartSpec`, both nodes | No node and no Redis: the store does not start, and says what to set; the user's node found and followed on its network, without ZeroMQ, with its topics on two addresses; two stores on one folder; the Redis on the default port, and none there |
| The body of `/health` in `Haskoin.Store.WebSpec`, pure | It has `ok`, `degraded`, `text` and its checks in order, and nothing of peers, consensus or warnings; `following`, `stop` and `checking` of the check `node` say why the store does not follow, or that it is making its first check; a failing check of the node fails the health, with why; a reorganisation of the store or of its fleet passes |
| `overRpc` in `Haskoin.Store.NodeAxiomsSpec`, both nodes | Every store of the tests calls its node as a user whose `-rpcwhitelist` is the README's list; a method left out of it fails with a message that names it, HTTP 403 and the whitelist, and a wrong password with HTTP 401 |
| `Haskoin.Store.Node.RpcSpec`, pure | The README's list of the RPC methods is the list of the code, and the methods that the code can call |

Not tested against a real node: a node on another network or pruned, and
bytes that are not the block asked for (the model has those); a first
sync of a real chain this way.
