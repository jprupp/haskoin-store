# Haskoin Store

[![CI](https://github.com/jprupp/haskoin-store/actions/workflows/ci.yml/badge.svg)](https://github.com/jprupp/haskoin-store/actions/workflows/ci.yml)
[![Hackage haskoin-store](https://img.shields.io/hackage/v/haskoin-store.svg?label=haskoin-store)](https://hackage.haskell.org/package/haskoin-store)
[![Hackage haskoin-core](https://img.shields.io/hackage/v/haskoin-core.svg?label=haskoin-core)](https://hackage.haskell.org/package/haskoin-core)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/jprupp/haskoin-store/blob/master/LICENSE)

A Bitcoin (BTC) and Bitcoin Cash (BCH) block chain indexer with a REST
API, written in Haskell. It follows a full node, Bitcoin Core for Bitcoin
or Bitcoin Cash Node for Bitcoin Cash, through the node's JSON-RPC and
its ZeroMQ messages. The node talks to the network and judges every block
and transaction; the store indexes what the node took, in RocksDB, and
serves it.

Run it beside your node, with no argument, and it follows that node,
whatever chain it is: it finds the node where `bitcoin-cli` finds it, and
takes its network from what the node says it runs. On a machine with no
node, it runs its own, and a Valkey, in rootless Podman containers that
live as long as it does ([Quick start](#quick-start)).

- API reference: served by every server at `/`, with the file behind it at
  `/swagger.yaml` and `/openapi.json` ([API](#api))
- [Library documentation](https://hackage.haskell.org/package/haskoin-store)
  and [client documentation](https://hackage.haskell.org/package/haskoin-core)
  (`Haskoin.Store.Data` and `Haskoin.Store.WebClient` of haskoin-core)
- [Changelog](https://github.com/jprupp/haskoin-store/blob/master/CHANGELOG.md)
- [Report a bug](https://github.com/jprupp/haskoin-store/issues)

## Contents

- [Why Haskoin Store](#why-haskoin-store)
- [Design principles](#design-principles)
- [Features](#features)
- [Quick start](#quick-start)
- [Building from source](#building-from-source)
- [Running](#running)
- [Tutorial: following a wallet](#tutorial-following-a-wallet)
- [Configuration](#configuration)
- [API](#api)
- [How it works](#how-it-works)
- [Monitoring](#monitoring)
- [Using it from Haskell](#using-it-from-haskell)
- [Packages](#packages)
- [Development](#development)
- [Related projects](#related-projects)
- [License](#license)

## Why Haskoin Store

A Bitcoin node can tell you what is in block 800000, but not what the balance
of an address is, which transactions belong to a wallet, or which outputs it
can spend. Wallets, block explorers, payment processors and accounting tools
all need exactly those answers, for many users at once, in milliseconds.

The usual way to get them is to run an indexer next to a full node.
Haskoin Store is that indexer. It takes each block of the node's best
chain, keeps the shared mempool equal to the node's, keeps indices by
address, transaction and extended public key in RocksDB, and serves them
over a REST API. The node does what a node is for: it talks to the
peer-to-peer network and checks every rule of the chain. The store does
neither, so it has no rules of its own to get wrong. It has been used to
serve public Bitcoin and Bitcoin Cash APIs such as api.haskoin.com.

## Design principles

- **Index for the questions people ask.** Every index is laid out so that an
  API query is one seek and a short scan in RocksDB, newest first, which keeps
  response times flat as the chain grows.
- **Never half-write.** Each block is one atomic database write, and each
  change of the shared pool one Redis script. A crash leaves the store at the previous block,
  with no repair step on restart.
- **Unconfirmed transactions matter.** The mempool is one pool in Redis that
  every store of a fleet shares, the mirror of the node's mempool, indexed
  by address and ordered before confirmed history. A wallet sees a payment
  the moment the node takes it.
- **Extended public keys are first class.** Wallets are mostly xpubs, so the
  store derives their addresses up to an exact gap, remembers the derivations,
  and keeps wallets ready in a cache in the Redis that the stores of a
  fleet share.
- **Bounded resources.** API limits stop one request from monopolising the
  server, slow event clients are dropped, and RocksDB memory has a budget.
- **Operable.** A health endpoint that tells a load balancer when an instance is
  behind, StatsD metrics for everything, configuration through flags or
  environment variables, and nothing to configure at all for a store
  beside its node.
- **The node is the judge.** The store checks no rule of the chain. It
  takes the node's best chain as the node gives it, keeps in the pool what
  the node's mempool holds, and gives every posted transaction to the node,
  whose answer is the answer. With one judge, the store and the node never
  disagree on what is valid. The cost: the store is as right as its node.
  See [docs/node.md](docs/node.md).
- **Events, not clocks.** The node says over ZeroMQ when it takes a block
  or a transaction, and the store asks its RPC only when such a message
  says that something changed, or when a request of `/health` asks how the
  node stands.

## Features

| Area            | What you get                                                                                |
| --------------- | ------------------------------------------------------------------------------------------- |
| Networks        | Bitcoin and Bitcoin Cash: mainnet, testnets and regtest                                     |
| Node            | Follows Bitcoin Core or Bitcoin Cash Node on the same machine over its JSON-RPC and ZeroMQ, and reads its block files in place: the user's node, found as `bitcoin-cli` finds it, or its own in a container ([The node](#the-node)) |
| Addresses       | Balances, transactions and unspent outputs (UTXO) of any address, alone or many at once      |
| Xpubs           | Balances, transactions and UTXO of extended public keys, for legacy, nested SegWit and native SegWit addresses, from the fleet's cache in Redis |
| Tokens          | CashTokens on Bitcoin Cash: the tokens of every output, token balances of addresses, and the holders, transactions and UTXO of each category |
| Blocks and txs  | Lookup by hash, height or time; raw serialized forms; transactions of a block               |
| Mempool         | One pool in Redis shared by the fleet, the mirror of the node's mempool, by arrival time; double-spend proofs on BCH as the node shows them |
| Formats         | JSON                                                                                         |
| Live events     | New blocks and transactions as a JSON stream or over a WebSocket                            |
| Compatibility   | Endpoints in the style of Blockchain.info under `/blockchain/`                               |
| Bootstrap       | A new store built from the node's block files in about an hour, its coins checked against the node ([The bootstrap build](#the-bootstrap-build)) |
| Operations      | Health check, StatsD metrics, RocksDB memory limits, its own node and Valkey in rootless Podman |

### What is not included

- No wallet: it never holds keys or signs anything.
- No checks of its own. The store makes no peer-to-peer connection, and
  checks no block and no transaction itself: the node does, the user's or
  the one that the store runs in a container.
- No Docker image: the store runs its own containers with Podman, which
  a store inside a container could not do, and reads the files of a node
  of the machine in place ([Running](#running)).
- No address or transaction search by anything but its hash; no indices on
  scripts without an address.

## Quick start

Build the program ([Building from source](#building-from-source)), then:

```sh
haskoin-store
curl -s 'http://localhost:3000/block/best' | jq
```

With no argument, the store finds or provides everything that it needs,
in this order ([Running](#running)):

- **The node.** A node of yours that runs where `bitcoin-cli` would find
  it, with no argument (`~/.bitcoin/bitcoin.conf` and its cookie), is
  followed, on its own network: a Bitcoin Cash Node there gives a store
  of Bitcoin Cash, whatever ran there before. The log says which node it
  found and which network it chose. It must publish its ZeroMQ messages,
  and the store says which lines to add to its configuration when it
  does not ([The node](#the-node)).
- **Its own node,** when nothing runs there: the official release of
  Bitcoin Core, pinned by its SHA-256, in a rootless Podman container, its
  data in `~/.haskoin-store/btc/node`. The default network is the largest,
  which today is Bitcoin; `--net bch` runs Bitcoin Cash Node instead. Its
  first sync is the whole chain.
- **Redis.** The one that answers on port 6379 of this machine, or else
  the store's own Valkey, in a container too.

The containers live as long as the store: stopping it stops them
cleanly, and a store killed leaves them to stop by themselves. Podman is
needed only for them, rootless, as the user that runs the store:

```sh
sudo apt-get install podman uidmap passt slirp4netns   # Debian, Ubuntu
sudo dnf install podman shadow-utils passt              # Fedora
```

That user needs two things of its account, which the store checks at its
start, and refuses to go on without, saying what to do:

- **A range of subordinate ids**, for the files of other ids in the
  images and for the ids of the containers. An ordinary user made with
  `useradd` has one; a system user has none. Check that this prints one
  line from each file, and add a range that no line there overlaps if it
  does not (then, if the user ran Podman before, `podman system migrate`
  once as that user):

  ```sh
  grep "^$(id -un):" /etc/subuid /etc/subgid
  sudo usermod --add-subuids 200000-265535 --add-subgids 200000-265535 USER
  ```

- **A home directory that it can write**, where Podman keeps its
  configuration and its images (or `XDG_CONFIG_HOME` and `XDG_DATA_HOME`
  set to folders that it can write): a home made by hand for a system
  user often belongs to root. `ls -ld ~USER` must show the user as its
  owner. A user with no login session, such as a service account, also
  needs `sudo loginctl enable-linger USER`, for its runtime directory.

[docs/containers.md](docs/containers.md#installation) has each
requirement, why, the commands for a service account, and AppArmor on
Ubuntu.

To follow a node of another machine's layout, give its RPC
(`--node-rpc`), its blocks folder (`--node-blocks`) and its network
(`--net`) ([Configuration](#configuration)).

## Building from source

You need [Stack](https://docs.haskellstack.org/) and three C libraries:
[zlib](https://zlib.net/),
[libsecp256k1](https://github.com/bitcoin-core/secp256k1) and
[RocksDB](https://rocksdb.org/). Stack installs the right GHC by itself.

**Debian or Ubuntu**

```sh
sudo apt install git pkg-config zlib1g-dev libsecp256k1-dev librocksdb-dev haskell-stack
```

**Fedora**

```sh
sudo dnf install git pkgconf zlib-devel libsecp256k1-devel rocksdb-devel stack
```

Stack fetches the Haskell packages itself, among them
[warpy](https://github.com/jprupp/warpy) and
[warpy-server](https://github.com/jprupp/warpy-server), the web framework
of the server, from GitHub at the commits that `stack.yaml` names until
they are on Hackage. Then build and install the `haskoin-store` binary to
`~/.local/bin`:

```sh
git clone https://github.com/jprupp/haskoin-store.git
cd haskoin-store
stack build --copy-bins
~/.local/bin/haskoin-store --help
```

**Any distribution, with [Nix](https://nixos.org/)**: Stack fetches the C
libraries listed in `stack.yaml` from Nix instead of the system.

```sh
stack --nix build --copy-bins
```

## Running

```sh
haskoin-store                                   # the node of this user, or its own
haskoin-store --net bch                         # Bitcoin Cash: that node, or its own
haskoin-store --own-node --net bchtest4         # its own node, whatever else runs
NODE_RPC=http://haskoin:CHANGE-ME@127.0.0.1:8332/ haskoin-store --node-blocks /srv/bitcoin/blocks
```

**The node** that the store follows is decided at its start
(`Haskoin.Store.Resolve`, tested whole by `Haskoin.Store.ResolveSpec`):

1. **`--node-rpc` given:** that node, which must run on this machine. Give
   it as `NODE_RPC` to keep its password out of the list of processes.
2. **Else the node of this user,** as `bitcoin-cli` with no argument finds
   it: the default data directory, its `bitcoin.conf`, its `includeconf`
   files, its cookie, read by the rules of the node
   (`Haskoin.Bitcoind.Local` of haskoin-core). The two nodes read the
   files by different rules (`chipnet=1` is main to Bitcoin Core), so the
   store reads them by both, asks at each address, and follows the node
   that answers there. A node that is starting is asked again every second, as
   `bitcoin-cli -rpcwait` does, with the reason logged once.
3. **Only when nothing runs there,** the store's own node, in a container
   ([docs/containers.md](docs/containers.md)). `--own-node` skips the
   look: for a store of another network than the node of the machine.

Whatever else answers is an error that says what it is and names the two
ways out, `--node-rpc` and `--own-node`: credentials refused, files that
this user cannot read, a node that is pruned, a `bitcoin.conf` that the
node would not start with, a node of another network than `--net`, or
two different nodes that answer at the two readings of the files.
The store never starts a second node beside the user's.

**The network.** Without `--net`, the store's network is the one that the
node it follows says it runs: the node by its user agent, the chain by
its `getblockchaininfo`. Nothing from an earlier run is consulted. A
`--net` given is never overridden: a node of another network is the error
above. With no node to follow and no `--net`, the store's own node runs
the default network, the largest, which today is Bitcoin (`btc`).

**ZeroMQ.** The store asks the node where it publishes
(`getzmqnotifications`), and is given no address: a node that publishes
none of a topic that the store needs is refused, with the lines to add to
its configuration, in its syntax ([The node](#the-node)).

**Its own node** has no wallet, no configuration file but what the store
gives it, its data in the store's data directory, which the store reads
in place, and its RPC and ZeroMQ on Unix sockets that only the store's
user can reach. It takes peers on the network's port, published on all
the addresses of the machine. With `--peer` it connects to those peers
alone and publishes no port: `--peer` is for the store's own node only,
and an error with a node of the user's, whose peers are its own. A port
that another program holds stops the start with an error that names
`--peer`. Its RPC is published on `127.0.0.1` for your own tools only when
`NODE_RPC_USER` and `NODE_RPC_PASSWORD` are set; inside its container the
node still takes RPC connections from its own loopback only, and the
published port reaches it through a relay of the container's entry
point. The two variables are an error with a node of yours, as `--peer`
is. It keeps an index of coin statistics (`-coinstatsindex=1`), for the
bootstrap of an empty database.

**A node loaded from a snapshot.** A Bitcoin Core that runs from an
assumeutxo snapshot (`loadtxoutset`) that it has not checked yet does not
have the blocks below the snapshot, which the store reads: the store
refuses to follow it, and says to start once `getchainstates` shows one
chain state, validated.

**The data** goes in a directory named after the network inside `--dir`:
the database in `db`, the settled files of a bootstrap in `settled`, and
the data and sockets of the store's containers (`node`, `valkey`, `run`,
`work`). So the stores of two networks share nothing, and two stores on
one network's folder are refused: the second stops before it starts
anything. The node must run on this machine: the store reads its block
files where they are, keeps none of its own, and does not start if it
cannot read them ([Shared block files](#shared-block-files)).

**Redis:** the one of `--redis-url`, used as given; else the one that
answers on port 6379 of this machine, and anything else on that port is
an error; else the store's own Valkey ([Redis: the fleet](#redis-the-fleet)).

**An empty database** (no best block) is built by the bootstrap
([The bootstrap build](#the-bootstrap-build)), in the store's own
process, before the store follows its node: an hour on the main network,
where following from the genesis block takes days. The node must be out
of its initial block download, so the store waits for that first, which
for its own node is the whole first sync; meanwhile, and during the
bootstrap, `/health` answers 503 and says what the store is doing, and
every other route answers 503 (`behind-fleet`). A chain no longer than
the bootstrap's margin, 100 blocks, has nothing to settle: the store
follows it from the genesis block. A database that has data is never
built again by itself, however far behind: the store catches up block by
block. The bootstrap checks its coins against the node's index of coin
statistics, which the store's own node keeps (`-coinstatsindex=1`); a
node of yours without it is refused, with the line to add to its
`bitcoin.conf`. A bootstrap that stops, or a store killed during one,
goes on from its last step at the next start (`Haskoin.Store.Prepare`).

The program `haskoin-store-bootstrap` runs the same code, with the same
checks and the same files, for an operator who wants to run it apart:
with options of its own (cores, memory, a folder for its temporary
files), and with less memory than in the store, whose runtime keeps more
for new objects. It finds its node as the store does, and needs a node
that runs.

For a big public deployment, also set `MALLOC_ARENA_MAX=2` to keep glibc
from fragmenting RocksDB's memory.

### The node

**Which node.** Bitcoin Core for a store of Bitcoin, Bitcoin Cash Node for
a store of Bitcoin Cash, on the network of `--net`. At each connection
the store checks the node's first block, its user agent (`/Satoshi:` or
`/Bitcoin Cash Node:`) and that it is not pruned, and stops following a
node that fails, saying why in `/health` (`checkNode` of
`Haskoin.Store.Node.Link`). The node needs no `-txindex`: the store asks
it only for transactions of its mempool, and for blocks.

**ZeroMQ.** The store asks the node where it publishes each topic
(`getzmqnotifications`, `Haskoin.Store.Node.Topics`), and makes one
connection to each address that carries a topic that it hears: the topics
may be on one address or on several. The link is up, and `zmq` of
`/health` is `true`, once every connection is subscribed.

| Topic | Node option | Bitcoin Core | Bitcoin Cash Node |
| --- | --- | --- | --- |
| `sequence` | `-zmqpubsequence` | **required**: the mirror of the mempool hears what the node takes and lets go only on it, and the store hears blocks connected and disconnected | the node does not have it |
| `hashblock` | `-zmqpubhashblock` | **required** | **required**: how the store hears of a new block |
| `hashtx` | `-zmqpubhashtx` | **required** | **required**: how the mirror of the mempool hears of a new transaction |
| `hashds` | `-zmqpubhashds` | the node does not have it | optional: without it, the store follows the node and logs once the line that would add it; the double-spend proofs are then read only after each reading of the mempool, at each block |

A node that publishes a required topic nowhere is refused at the store's
start, with the lines to add to its configuration file, in the node's
syntax, on the address where it already publishes another topic, or on
`tcp://127.0.0.1:28332`. For Bitcoin Core:

```ini
zmqpubhashblock=tcp://127.0.0.1:28332
zmqpubhashtx=tcp://127.0.0.1:28332
zmqpubsequence=tcp://127.0.0.1:28332
```

An address that listens on all interfaces (`0.0.0.0`, `*`) is reached on
the loopback. Bitcoin Core writes a Unix socket `unix:/run/node/zmq.sock`
and Bitcoin Cash Node `ipc:///run/node/zmq.sock`; the store takes both
forms ([docs/node.md](docs/node.md), "Setting it up"). The socket has no
password: keep it on the machine of the node and the store.

**JSON-RPC.** The store and the bootstrap call the node's RPC with the
client of haskoin-core (`Haskoin.Bitcoind.Rpc`), each call a typed method.
Neither asks the node for a block: both read blocks in the node's files.

#### The node's RPC methods

These are all the methods that each program calls, in the form of the
node's `rpcwhitelist`, one user for each program (the users' names are
yours to choose). `haskoin-store` calls them from `Haskoin.Store.Node.Link`
(the node's chain and its checks), `Manager.Files` (where its files are,
at start), `Mirror.Node` (its mempool, and the transactions given back to
it) and `sendNode` of `Haskoin.Store.Web` (`POST /transactions`); the
bootstrap from `Haskoin.Store.Bootstrap.Node`:

```ini
# Bitcoin Core
rpcwhitelist=haskoin-store:getbestblockhash,getblockchaininfo,getblockhash,getblockheader,getchainstates,getmempoolentry,getnetworkinfo,getrawmempool,getrawtransaction,getrpcinfo,getzmqnotifications,sendrawtransaction
rpcwhitelist=haskoin-bootstrap:getbestblockhash,getblockchaininfo,getchainstates,getnetworkinfo,getrpcinfo,gettxoutsetinfo
```

```ini
# Bitcoin Cash Node
rpcwhitelist=haskoin-store:getbestblockhash,getblockchaininfo,getblockhash,getblockheader,getdsprooflist,getmempoolentry,getnetworkinfo,getrawmempool,getrawtransaction,getrpcinfo,getzmqnotifications,sendrawtransaction
rpcwhitelist=haskoin-bootstrap:getbestblockhash,getblockchaininfo,getchainstates,getnetworkinfo,getrpcinfo,gettxoutsetinfo
```

The lines cannot be split, as the node reads each on one line. A user that
runs both programs takes both lists in one line: two lines for one user
leave it only the methods that both name. Both nodes read the whitelists
in `InitRPCAuthentication` of `src/httprpc.cpp`, and once one is set, any
other user, the cookie's too, may call nothing unless the node also has
`-rpcwhitelistdefault=0`. A test keeps these lists equal to the methods
that the code can call (`Haskoin.Store.Node.RpcSpec`), and the tests run
every store against a node that lets it call these methods and no other.

**A method that the node refuses.** A node refuses a whole request with
HTTP 403 and no body when one of its methods is not in the user's
whitelist (`ExecuteHTTPRPC` in `src/httprpc.cpp` of Bitcoin Core,
`HTTPRPCRequestProcessor::ProcessHTTPRequest` in that of Bitcoin Cash
Node). The store sends several calls in one request, and names them all:

```text
The node refused the store's call of getbestblockhash, getrawmempool (HTTP 403): its -rpcwhitelist
does not let the store's user of the RPC call one of those methods. Allow every method of the
README's list for the chain ("The node's RPC methods").
```

That is one line in the log, broken here to be read. The store logs it,
`rpc` of `/health` turns false, and the link retries every second, as
for a node that does not answer. A wrong password is told apart (HTTP
401: check the credentials of `--node-rpc`), and so is a node that is
still starting. The node's `debug.log` names the method too: "RPC User haskoin-store not allowed to call method …".

**Coin statistics.** The bootstrap checks the coins that it built against
the node's, which needs `-coinstatsindex=1` on the node: without it, the
bootstrap cannot be checked ([The bootstrap build](#the-bootstrap-build)).

**The permissions of the node's files.** The store reads the node's
`blocks` folder in place: `blk*.dat`, `rev*.dat`, `xor.dat` on Bitcoin
Core, and the block index in `blocks/index`. It never writes there, and
keeps no copy of its own: the chain is on the machine once.

- **Bitcoin Core** sets the umask 0077 when it starts, whatever it is
  given (`SetupEnvironment` in `src/common/system.cpp`), and has no
  option to change it. Its files are made readable by its own user only:
  run the store as the node's user, or give the store's user POSIX ACL
  entries, with no restart of the node: search on the folders above
  `blocks/`; read and search on `blocks/`, with *default* entries that
  the files the node creates later inherit in spite of the umask; and
  read on the files that exist. None gives write access. The commands,
  seen to work on Ubuntu 26.04 with both nodes, are in
  [docs/shared-files.md](docs/shared-files.md), "A node that runs as
  another user". A tool that copies the folders must keep the ACLs
  (`rsync -A`), and `test -r` wrongly says "not readable" for such a
  file: check by reading one (`head -c1 FILE`) or with the store, which
  tells whether it can read the files by reading them, never from their
  mode bits.
- **Bitcoin Cash Node** does the same unless it is started with
  `-sysperms` (`AppInitBasicSetup` in `src/init.cpp`). With it, the files
  that it makes take the umask of its process, so a group that the
  store's user is in can read them: for example the node's group, with
  `UMask=0027` in the node's systemd unit. What it wrote before keeps its
  mode: change that once, with `chmod -R g+rX` on the data directory.

A store that cannot read the files does not start, and says what to do
([Shared block files](#shared-block-files),
[docs/shared-files.md](docs/shared-files.md)).

## Tutorial: following a wallet

This walks through what a wallet back end typically does with the API, on a
store that is already running on `localhost:3000`.

### 1. Wait for the store to be ready

```sh
curl -s -o /dev/null -w '%{http_code}\n' localhost:3000/health
```

`200` means the index is caught up with its node. While it syncs you get
`503`, and the body says which check fails.

### 2. Get the balance of a wallet

Most wallets are an extended public key. Ask for its summary, and say which
kind of addresses it derives (`legacy`, the default, `compat` for nested
SegWit, `segwit` for native SegWit):

```sh
curl -s 'localhost:3000/xpub/xpub6C...?derive=segwit' | jq
```

The answer has confirmed and unconfirmed balances, and the index of the last
used receiving and change address, so the wallet knows where to derive the
next address.

If you get `derive` wrong, the store says so: a wallet with no transactions
of the kind you asked for, but some of another kind, gets a 400 whose message
names the right one, instead of an empty wallet that looks like a zero
balance.

On Bitcoin Cash, which has no SegWit, `derive` does nothing: every value
gives the legacy addresses of the key, as if the parameter were not there.

The store derives each address two levels below the key, chain then index,
and BIP 32 stops at depth 255. A key at depth 254 or 255 has no addresses,
so a request for one gets a 400 that says so, and so does an `/events`
filter that names one.

### 3. List its transactions, page by page

```sh
curl 'localhost:3000/xpub/xpub6C.../transactions?derive=segwit&limit=50'
```

Results are newest first, unconfirmed ones on top. To get the next page, start
from the last transaction you received instead of using an offset:

```sh
curl 'localhost:3000/xpub/xpub6C.../transactions?derive=segwit&limit=50&offset=1&height=<last txid>'
```

`offset=1` skips the transaction you already have. Paging by starting point
stays fast however deep you go, and does not shift when new transactions
arrive.

### 4. Find spendable outputs

```sh
curl 'localhost:3000/xpub/xpub6C.../unspent?derive=segwit'
```

Each output comes with its derivation path, so the wallet knows which key signs
it.

### 5. Broadcast a payment

```sh
curl -X POST --data-binary @tx.hex localhost:3000/transactions
```

The body is the signed transaction in hex. The store gives it to its node
(`sendrawtransaction`), and answers 202 with the transaction id once the
node took it. The node relays it to the network, and says over ZeroMQ
that it took it: then the wallet's history shows it.

A transaction that the node refuses is answered 400 with the node's
reason. Posting the same transaction again is safe: it goes to the node
again, which gets a payment that the node forgot back into its mempool.
[Publishing](#publishing) has the rest.

### 6. Stay up to date without polling

```sh
curl -N localhost:3000/events
```

Each line is a new block or a mempool change. A wallet back end keeps this open
and refreshes the affected wallets when an event arrives, instead of asking
every few seconds.

After a lost connection, come back with the hash of the last event you
heard, and the stream starts with what came after it:

```sh
curl -N "localhost:3000/events?after=9a5c…"
```

The server keeps its last 10,000 events. It answers 404 when it no longer
has the one you name: read your wallets again, and listen without `after`.

Over a WebSocket at the same path, a client can ask for only the
transactions it cares about. It sends one or more of these, as text:

```json
{"type":"watch","addresses":["bc1q…","1A1z…"]}
{"type":"watch","xpub":"xpub6C…","derive":"segwit"}
{"type":"filterload","filter":"b50f","functions":11,"tweak":0,"flags":0}
```

From then on it hears of a transaction only when it touches one of the
addresses, an address of the key, or matches the Bloom filter (BIP 37, as
SPV wallets use, matched as the node of the network matches it). Blocks are always sent. A key is followed as a wallet
uses it: the gap of unused addresses moves on as payments come. For a key
with several types of address, send one message for each type.

A client that connects and then sends its messages gets every transaction
until the first message is read. To start with a choice, put it in the URL,
of the WebSocket or of the HTTP stream:

```sh
curl -N "localhost:3000/events?quiet=true"                  # blocks only
curl -N "localhost:3000/events?addresses=bc1q…,1A1z…"
curl -N "localhost:3000/events?xpub=xpub6C…&derive=legacy,segwit"
```

`quiet=true` sends blocks alone until the client watches something; a
WebSocket client with a long list connects with it and sends the list in
messages. The API reference (`/` of a server, [API](#api)) has every
message and parameter.

### 7. Make big wallets fast

Wallets are answered from the fleet's cache in Redis, which follows every
block and the shared mempool.

- **Every xpub is cached** on its first query. The query waits while one
  store of the fleet reads the wallet, ten seconds at most (`--xpub-wait`).
  If the wallet is not expected that soon, or the wait runs out, the store
  answers 429 with `Retry-After`, the same on every store: ask again then.
- **The cache keeps the costly ones longest**, up to `--redis-max-xpubs`.
  The cache cannot be turned off; that option sets only its size, at least
  1. `nocache` is accepted and ignored: an answer from the cache is always
  exact.

`docs/xpub-indexing.md` has the details.

## Configuration

Every option has an environment variable that sets its default, which is handy
in containers. Booleans in variables accept `true`/`false`, `yes`/`no`,
`on`/`off` and `1`/`0`. An empty variable counts as unset; one that does
not parse stops the store at its start, with its name and its value (the
value is left out for `NODE_RPC`, `NODE_RPC_PASSWORD` and `REDIS_URL`,
which can hold a password). `haskoin-store --help` shows the current
values.

### Network and node

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `-n`, `--net` | `NET` | the node's | Network: `btc`, `bch`, the testnets `btctest4`, `bchtest4`, `bchtest3` and `btctest` (Bitcoin testnet3, deprecated), or regtest `btcreg`, `bchreg`. Without it, the network of the node that the store follows, as the node says; with no node to follow, `btc`, the largest network, for the store's own node ([Running](#running)). Until 3.0.0 the default was `bch` |
| `-d`, `--dir` | `DIR` | `~/.haskoin-store` | Data directory: a folder of each network in it |
| `--node-rpc` | `NODE_RPC` | the user's node, or the store's own | JSON-RPC URL of the node to follow, such as `http://user:password@127.0.0.1:8332/`. The store takes the node's best chain and its mempool over it, unchecked, publishes transactions through it, and asks it where it publishes over ZeroMQ ([The node](#the-node), [docs/node.md](docs/node.md)). Without it, the node that `bitcoin-cli` would reach, or, when nothing runs there, the store's own |
| `--node-rpc-socket` | `NODE_RPC_SOCKET` | none | Unix socket to send the requests of `--node-rpc` through, in place of the host and port of its URL; the URL still gives the user and password. Neither node listens on one itself: it is something that joins it to the node, such as socat |
| `--node-blocks` | `NODE_BLOCKS` | the node's own | The `blocks` folder of the node, which the store reads in place, keeping no block files of its own ([Shared block files](#shared-block-files)). Without it, the folder of the configuration of the node found, or, for `--node-rpc`, the folder beside the log that the node's `getrpcinfo` names. The store refuses to start if it cannot find or read the node's files, naming the folder that it tried. Refused with the store's own node |
| `--own-node` | `OWN_NODE` | off | Run the store's own node, and look for no node of the user's: for another network than the node of the machine. Refused with `--node-rpc` |
| `--peer` | `PEERS` | none | `HOST`, `HOST:PORT`, `[IPV6]` or `[IPV6]:PORT`: a peer of the store's own node, which then connects to its peers alone and publishes no port. Repeat it for more; the variable takes several, apart by commas. Refused with a node of the user's, whose peers are its own ([docs/containers.md](docs/containers.md#peers-the-users-own-nodes-only)) |
| | `NODE_RPC_USER`, `NODE_RPC_PASSWORD` | none | Both, or neither: publish the RPC of the store's own node on `127.0.0.1`, at the network's RPC port, for these credentials, for your own tools. An error with a node of yours, whose RPC is its own |
| `--fold-depth` | `FOLD_DEPTH` | `144` | For a store started from a bootstrap: blocks the tip layer keeps above the settled files, the deepest reorganisation it follows; 100 at least ([docs/tip-layer.md](docs/tip-layer.md)) |
| `--fold-every` | `FOLD_EVERY` | `6` | For a store started from a bootstrap: blocks that each fold moves into the settled files |

### Web server and limits

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--host` / `--port` | `HOST` / `PORT` | `*` / `3000` | Address the API listens on |
| `--socket` | `SOCKET` | none | Listen on a Unix socket at this path instead of `--host` and `--port` ([Unix sockets](#unix-sockets)) |
| `--socket-mode` | `SOCKET_MODE` | `0660` | Permissions of that socket, in octal |
| `--noweb` | `NO_WEB` | off | Index only, no API |
| `--tls-cert` / `--tls-key` | `TLS_CERT` / `TLS_KEY` | none | Serve HTTPS with this certificate chain and private key, both files in PEM |
| `--no-blockchain-info` | `NO_BLOCKCHAIN_INFO` | off | Disable the `/blockchain/` endpoints and price lookups |
| `--max-item-count` | `MAX_ITEM_COUNT` | `200000` | Most items in a list, a page of `/mempool` included (0 = no limit) |
| `--max-full-item-count` | `MAX_FULL_ITEM_COUNT` | `5000` | Most full transactions in a list; also the most items that a request may name in a list, and the most transactions of `/blockchain/export-history`, past which it is refused (0 = no limit) |
| `--max-offset` | `MAX_OFFSET` | `50000` | Largest `offset` (0 = no limit but 4,294,967,295) |
| `--slow-request` | `SLOW_REQUEST` | `5` | Seconds a request may take before the log warns of it (0 = never) |
| `--max-requests` | `MAX_REQUESTS` | 16 a core | Most long requests (lists, whole blocks, xpubs) answered at once, the ceiling of a limit that adapts; see [Overload](#overload) (0 = no limit) |
| `--min-requests` | `MIN_REQUESTS` | 2 a core | Fewest long requests answered at once, where the limit starts |
| `--target-delay` | `TARGET_DELAY` | `25` | Milliseconds that a thread ready to run may wait for a core before the limit comes down |
| `--request-queue` | `REQUEST_QUEUE` | `64` | Long requests that may wait for a slot; more are refused with 429 |
| `--request-wait` | `REQUEST_WAIT` | `1` | Seconds that a long request may wait for a slot; then it is refused with 429 |
| `--def-item-count` | `DEF_ITEM_COUNT` | `100` | Items in a list when no `limit` is given |
| `--xpub-gap` | `XPUB_GAP` | `32` | Unused addresses kept after the last used one of each chain of an xpub; payments further away are not seen |
| `--xpub-gap-init` | `XPUB_GAP_INIT` | `20` | Addresses looked at for an xpub with no transactions; an xpub with none used among them counts as unused |
| `--ticker-url` | `TICKER_URL` | Blockchain.info ticker | Source of current prices |
| `--price-history-url` | `PRICE_HISTORY_URL` | Blockchain.info price index | Source of historical prices |
| `--ticker-refresh` | `TICKER_REFRESH` | `90000000` | Microseconds between price updates |

### Cache of xpubs

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--xpub-workers` | `XPUB_WORKERS` | `0` | Threads that read xpubs into the cache (0 = one per core) |
| `--xpub-wait` | `XPUB_WAIT` | `10` | Most seconds that a request waits for its xpub to be read; one that would wait longer gets 429 |
| `--xpub-horizon` | `XPUB_HORIZON` | `30` | Seconds: an xpub that the store expects to read later than this is not queued at all |
| `--xpub-queue` | `XPUB_QUEUE` | `1000` | Most xpubs that requests wait for in the queue; more are refused with 429 |

### Redis: the fleet

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--redis-url` | `REDIS_URL` | the Redis on port 6379, or the store's own | Redis of the fleet, which every store needs: its tip, mempool and xpub cache; `unix:PATH` for a Redis on a Unix socket. Without it, the Redis that answers on port 6379 of this machine; anything else there is an error; and when nothing listens there, the store's own Valkey ([docs/containers.md](docs/containers.md#which-redis-the-users-the-machines-or-its-own)) |
| `--redis-max-xpubs` | `REDIS_MAX_XPUBS` | `10000` | Size of the xpub cache, at least 1; evicted by cost to index again and by use |

Redis is how stores agree, and every store is a member of a fleet, even a
fleet of one. Every key starts with `hs3:<network>:`. A Redis that may
evict keys with no expiry (`maxmemory-policy` `allkeys-lru`,
`allkeys-lfu`, `allkeys-random`) is refused at the store's start,
whatever its `maxmemory` is now: the store's keys have none, and would be
dropped in silence. `noeviction`, the default, and the `volatile-`
policies are taken. The store reads the policy with `INFO memory`, which
an ACL user needs (`+info`, or the category `@dangerous` that holds it).

- **The block** is the newest that every live store has. A request is
  answered from it, from the store's view of its database at that block.
- **The mempool** is one pool in Redis, which every answer reads. One
  store of the fleet, the **keeper**, the one that holds a lease in
  Redis, keeps it equal to the mempool of its own node: what the node
  takes enters the pool, and what the node lets go leaves it. The store
  judges nothing. A keeper that is stopped gives the lease up, and the
  next store to ask takes the keeping at once; one that dies or hangs
  holds it until the lease runs out ([docs/mempool-mirror.md](docs/mempool-mirror.md),
  [docs/fleet-mempool.md](docs/fleet-mempool.md)).
- **Reading the node's mempool.** The keeper reads its node's whole
  mempool when its subscription starts, when a message of the node was
  lost, when Redis lost the pool, when a block was taken back, and on
  Bitcoin Cash Node, whose messages do not say what leaves the mempool, at
  each block. Never on a clock.
- **A store that falls behind**, or loses Redis, answers 503 and reports
  unhealthy, and stops counting after ten seconds without a report, so
  that it holds nobody up.
- **When Redis loses its data**, the stores notice it by an epoch key that
  is gone or changed. Each forgets the fleet tip, reports unhealthy until
  the fleet has a tip again, and the keeper fills the pool again. Xpub
  entries are built again as requests ask for them.
- **The mempool survives it, and a crash of the node.** The keeper records
  each transaction that it puts into the pool in its own database, with
  the time it entered, and deletes the record when the transaction leaves
  (`Haskoin.Store.Fleet.Records`). A reading of the node's mempool is
  compared with the records and the pool together. So the pool comes back
  after a new empty Redis, a `FLUSHALL` or a store killed. And a node
  that crashed, which loses its mempool (both nodes write `mempool.dat`
  only when they stop cleanly), is given back what the records hold
  (`sendrawtransaction`). The records are written without `fsync`: a crash
  of the whole machine can lose the last of them that the kernel had not
  written to the disk.
- **When the pool starts again**, after a move of the tip of more than 50
  blocks, the keeper fills it again from its node.
- **Double-spend proofs**, on Bitcoin Cash: the keeper reads them from its
  node (`getdsprooflist`) when the node publishes one (`hashds`) and after
  each reading of the mempool, and writes them whole, in one transaction
  of Redis, to the hashes `fleet:dsproofs` (the id of each proof to the
  proof as the node shows it) and `fleet:dsproof-tx` (the id of a
  transaction of the pool to the id of its proof)
  (`Haskoin.Store.Fleet.Proofs`). `/dsproof` and `/dsproof/:id` read them,
  the second by the id of a proof or of its transaction.
- **`/events` is the same stream on every store**, written to Redis with
  each change of the pool and each move of the tip.
- **Xpubs** are cached for the whole fleet (`docs/xpub-indexing.md`).

### Health check

A store is healthy when its node passes its checks, its database keeps up
with the node's best block, that block is recent, and its database takes
writes. `/health` answers 503 otherwise. It answers 503 too when Redis
does not answer, with the header `Haskoin-Degraded: redis` if nothing
else fails.

The `node` section says how the store stands with its node (`NodeHealth`
of `Haskoin.Store.Data`, in haskoin-core, which the store fills in
`followHealth` of `Haskoin.Store.Manager.Node`):

```json
"node": {"rpc": true, "zmq": true, "synced": true, "following": true,
         "embedded": false, "ok": true, "text": "The node answers its RPC. …"}
```

| Field | What it says |
| --- | --- |
| `rpc` | The node answers its JSON-RPC: its last call answered. A check |
| `zmq` | The store's subscription to the node's ZeroMQ messages is connected, and nothing else. A check. A gap in the messages leaves it `true`: the store then reads the node's mempool again, which `dirty` of `mempool` shows while it lasts (a fact, not a check), and asks the node for its best block again, which `blocks` shows until the blocks are in |
| `synced` | The node is out of its initial block download, as it last said. A check |
| `following` | The store follows the node's chain: its follower has not stopped. A check |
| `stop` | Only when `following` is `false`: why the follower stopped, in its own words, one sentence. `text` and the log say it too |
| `embedded` | The store runs the node itself, in a container: true for its own node, false for a node that runs apart from it. Decides nothing |
| `ok` | Every check passes |

Before the store follows its node, while it waits for the node's initial
block download or builds an empty database by the bootstrap, `/health`
answers 503 with `zmq` false, `synced` as the node last said, and `stop`
saying what the store is doing ([Running](#running), the empty database).

Each request of `/health` makes the store ask the node how it stands
(`getblockchaininfo`), and is answered at once from what the store knew
before: the answer of a request shows in the next one. The checks that
the store runs by itself, as it starts and when something they depend on
changes, ask the node nothing.

Nothing of the mempool decides the health. A store that is at the head of
the chain answers every request rightly from what it has. `/health` still
says when the last transaction came and how many of the node's are asked
for and not taken in yet, each with an `ok` of its own.

The `mempool` object says how the pool stands with the mempool of the
keeper's node, as the keeper reports it to the whole fleet
([docs/mempool-mirror.md](docs/mempool-mirror.md)):

| Field | What it says |
| --- | --- |
| `synced` | Whether the pool holds the node's mempool as the keeper last read it: everything that the reading named is taken in, and the keeper has missed nothing since. What the node takes after the reading is on its way, and does not make it `false`: a busy node never stops taking transactions. `true` or `false`, never unknown |
| `primed` | Whether the pool has been synced at least once since the store started, as a pump is primed once it was first filled. A store whose Redis lost its data is primed and not synced |
| `known`, `held` | How many transactions are on their way to the pool, and how many of them the keeper holds |
| `dirty` | Whether the keeper may have missed some, and is about to read the node's mempool again |

To give a new store traffic only once its mempool is as full as it can
be, wait for `synced` to be `true`.

The `prices` object says how the price service of the Blockchain.info
endpoints answered: `ticker`, the latest prices asked on a period, and
`history`, the past prices asked when a request needs them. Each has
`asked`, false until the store has asked since it started, and then `up`,
whether the last request succeeded, and `success-age`, the seconds since
the last success (`null` for none). The prices never decide the health: a
price service that does not answer leaves the store healthy, with the
prices of its answers stale or missing. A store run with
`--no-blockchain-info` asks for no price, and has no `prices`.

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--max-lagging-blocks` | `MAX_LAGGING_BLOCKS` | `3` | Most blocks the database may lag behind the node's best block |
| `--max-pending-txs` | `MAX_PENDING_TXS` | `10000` | Most transactions of the node's mempool asked for and not taken in yet, past which `pending-txs` is not ok; it does not decide the health of the store |
| `--block-timeout` | `BLOCK_TIMEOUT` | `14400` | Most seconds since the node's best block was made, or since the store heard of it if that is earlier ([Health](#health)) |
| `--tx-timeout` | `TX_TIMEOUT` | `1800` | Most seconds since the last transaction, for the check `last-tx`, which does not decide the health of the store |

### Metrics and logging

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--statsd` | `STATSD` | off | Send metrics to StatsD |
| `--statsd-host` / `--statsd-port` | `STATSD_HOST` / `STATSD_PORT` | `localhost` / `8125` | StatsD server |
| `--statsd-prefix` | `STATSD_PREFIX` | `haskoin_store` | Prefix of every metric |
| `--statsd-no-events` | `STATSD_NO_EVENTS` | off | Do not send individual samples |
| `--statsd-aggregates` | `STATSD_AGGREGATES` | off | Also send aggregated statistics every second |
| `--access-log` | `ACCESS_LOG` | off | Log every request, with the address of the client and the time it took |
| `--debug` | `DEBUG` | off | Verbose logging |

### RocksDB

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--no-bloom` | `BLOOM` | on | No Bloom filters on what is read by key; `BLOOM=false` is the same |
| `--max-open-files` | `MAX_OPEN_FILES` | `0` | Table files kept open (0 = all of them) |
| `--write-buffer-mb` | `WRITE_BUFFER_MB` | `256` | Memtables across all column families (0 = unlimited) |
| `--max-wal-mb` | `MAX_WAL_MB` | `1024` | Write-ahead log size that forces flushes (0 = RocksDB default) |
| `--background-jobs` | `BACKGROUND_JOBS` | one a core, 2 to 16 | Threads for flushes and compactions together (0 = RocksDB default of two) |
| `--block-cache-mb` | `BLOCK_CACHE_MB` | `1024` | Shared block cache for data blocks; indexes and filters stay in memory outside it (0 = RocksDB default) |

Memory used by RocksDB is roughly the block cache plus the memtables, on top of
the Haskell heap. `/dbstats` shows where it goes (`total.memory-bytes`).

Every table file stays open by default, and keeps its index and its
filter in memory while it is open.

- **Why all files open:** a lookup in a file that is not open opens it
  first, which reads its footer and properties again. A store of Bitcoin
  Cash with 8,357 files and the old limit of 2,000 opened some 70,000 files
  to send one block of 166,739 transactions. An open file costs a file
  descriptor and a few kilobytes, so raise the limit on open files of the
  process (`LimitNOFILE` in systemd) above the number of table files:
  about one for each 64 MiB of database, and `total.table-files` of
  `/dbstats`.
- **Indexes and filters stay in memory**, with their open files and
  outside the block cache, so that data blocks cannot push them out: when
  they were in the cache and a busy store evicted them, nearly every
  lookup read megabytes back, 0.8 ms of processor time each and 18 seconds
  to import a block of Bitcoin. They come to about 0.9% of the database:
  16 GB for Bitcoin (a database of 1.7 TB) and 4 GB for Bitcoin Cash
  (461 GB) on api.haskoin.com, on Thu 19 Nov 2026 (`/dbstats`,
  `total.table-reader-bytes`). Keep all files open
  (above) so that they are read once, when the store starts, which takes
  longer on a large database. The block cache (`--block-cache-mb`) holds
  data blocks only.

RocksDB flushes and compacts in the background. The store gives it one
thread a core, at least 2 and at most 16, a quarter of them for flushes
and the rest for compactions. `--background-jobs` sets another number, and
0 leaves RocksDB's own default of two: one for each.

- **Why not RocksDB's two:** a fresh sync writes faster than one
  compaction thread keeps up with. RocksDB then delays writes once 64 GiB
  of compaction is pending in a column family, and stops them at 256 GiB.
  A sync of Bitcoin Cash on 24 cores froze at height 436,814 that way, with
  209 GB pending, and moved again at once with 12 jobs. The store now logs
  when RocksDB delays or stops writes, and `/health` reports it (see
  [Health](#health)).
- **Why not more than 16:** past that the disk is the limit, and more
  threads only make reads wait longer for it.
- **Subcompactions** would let one large compaction use several threads,
  but `rocksdb-haskell-jprupp` 2.8.0 cannot set `max_subcompactions`, so
  each compaction has one thread.

- **When it helps:** a backlog of compactions on a machine whose disk and
  cores have room: the first sync, or the hours after a bootstrap. One
  thread compacts about 90 MiB a second if the disk keeps up.
- **When it does not:** on a disk that is already the limit. Measured on a
  store of Bitcoin on a SATA SSD, the one compaction thread was on a core a
  third of the time and waiting for the disk the rest, with the machine at
  75% I/O wait. A second thread there would have made every request wait
  longer for the same disk.
- **What it costs:** cores and disk that the requests would otherwise have.
  On a slow disk that already limits a store serving traffic, set fewer.

Bloom filters are on by default. They let RocksDB skip the table files that
cannot have a key, which is most of what a lookup of a transaction, an
output or a balance would otherwise read.

- **What has them:** the data that is read by key: transactions, spenders,
  unspent outputs, blocks and balances. The two indices by
  address, which are scanned, do not.
- **What they cost:** about 1.25 bytes for each key, held in memory with
  the indexes, outside the block cache (above). On a chain with billions
  of keys that is gigabytes: plan memory for it, or turn them off with
  `--no-bloom`.
- **An existing database** gets filters for the table files that are
  written from now on, so their memory comes gradually, as RocksDB
  compacts.
- **`--bloom`** was the way to turn them on, and is still accepted. Up to
  version 1.8.1 it built no filters at all on RocksDB 6.24 or later,
  because of a wrong type in the binding, fixed in
  `rocksdb-haskell-jprupp` 2.6.3.

## API

Full reference: served by every server about itself (below), generated
from the endpoint values of haskoin-core that the server's routes and the
Haskell client are made of. It explains the conventions of the API
(amounts, ordering, paging, formats, errors, unconfirmed transactions and
reorganisations) and the reasons for them, as well as every endpoint.

```sh
curl localhost:3000/address/bc1q…/balance
curl localhost:3000/xpub/xpub6C…/balances
curl localhost:3000/transaction/<txid>
curl -N localhost:3000/events              # stream of new blocks and txs
```

- The root of the server, `/`, is the reference of its API as a page that
  can try requests, and `/swagger.yaml` the OpenAPI file behind it, as
  YAML; `/openapi.json` is the same file as JSON. The file names one
  server, `./`, so requests tried from the page go to the server that
  served it, also behind a proxy that mounts it under a path such as
  `/btc/`. The reference always matches the version that is running, and
  the limits that it was started with.
- Answers are JSON, without spaces. Pipe them through `jq` to read them
  indented.
- Lists are paged with `limit` and `offset`, newest first. `height` begins
  a page at a transaction hash, a block hash, a block height or a Unix time
  instead.
- What one request can make the server do is bounded. A `limit` above
  `--max-item-count` (`--max-full-item-count` for full transactions) is
  cut down to it, and so is `limit=0`, on `/mempool` too: the pool has no
  `height` to page from, so paging reaches its first
  `--max-item-count` + `--max-offset` transactions, 250,000 with the
  defaults. An `offset` above `--max-offset` is refused with 400. So is a
  request that names more than `--max-full-item-count` items (5,000) in
  one list: `addresses`, `txids`, `blocks`, `heights`, and the wallet of a
  Blockchain.info request (`active`, `activeP2SH` and `activeBech32`
  counted together, and `onlyShow`), repeats included; and
  `/blockchain/export-history` for a range of more transactions than
  that, as its answer holds them all. A list is refused whole, never cut:
  an answer about some of the items named would be wrong without saying
  so. The refusal says which list and the cap:
  `{"error":"user-error","message":"addresses exceeded: 5001 > 5000"}`.
  The longest lists that clients sent the production servers in a day of
  December 2026 had 210 addresses, 100 transaction ids and 144 heights.
- Parameters are checked: a parameter that an endpoint does not accept, or
  a value it cannot read, gives 400 with a message that names it, instead of
  being ignored. The Blockchain.info endpoints accept `format=json`, which
  clients written for them often send.
- Errors come back as JSON with an HTTP status: 400 for bad input, 404 for
  unknown things, 405 with `Allow` for a method that the path does not
  take, 409 when a short transaction number is ambiguous, 413 for requests
  that ask for too much.

### HTTP and HTTPS

- **`HEAD` and `OPTIONS`** are answered, the second with what a browser
  may send from another site.
- **Answers are compressed** for a client that sends
  `Accept-Encoding: gzip`, but for the stream of events.
- **Long answers are sent while they are read.** The endpoints that answer
  with all the transactions that the database lists somewhere read them a
  hundred at a time and send each hundred while they read the next: the
  full transactions of addresses and of an xpub (`.../transactions/full`),
  the transactions of a block (`/transactions/block/:block` and its `/raw`),
  the raw blocks (`/block/.../raw`), and the blocks of the Blockchain.info
  API (`/blockchain/rawblock/:block`, `/blockchain/block-height/:height`).
  The first byte leaves sooner and the server holds two hundred
  transactions, not the whole answer. A block is the exception: its
  transactions are read with one read of the block, from the settled
  files or from the block files, and then sent a hundred at a time, so
  the server holds the block (`docs/settled-api.md`, "The transactions
  of a block"). These answers have no
  `Content-Length`. What can refuse a request is checked before the first
  byte; a failure after it ends the answer before it is complete. Lists
  that the client names, such as `/transactions?txids=`, are read whole
  first, because what is asked for may not be there.
- **Long lists go in a body.** The endpoints that take a list of
  addresses, blocks, heights or transactions also take it under `POST`,
  as a form (`application/x-www-form-urlencoded`), so that it does not
  have to fit in a URL. `/transactions` does not: `POST` there publishes
  a transaction.
- **A transaction to publish has a largest size**: the body of
  `POST /transactions` may be as long as the longest transaction of the
  network in hexadecimal, 8 MB with SegWit and 2 MB on Bitcoin Cash. More
  is answered 413 without being read whole.
- **A 503 or a 429 says when to try again**, in `Retry-After`.
- **HTTPS is optional and off by default.** With `--tls-cert` and
  `--tls-key` the server speaks HTTPS on its port, and nothing else. A
  public service usually has a proxy in front that holds the certificate;
  this is for a server by itself. The files are read at start, so a
  renewed certificate takes a restart.

### Unix sockets

A store with its proxy on the same machine needs no TCP port. On a Unix
socket, who may connect is set by the file's owner and mode, and nothing
on the network can reach the store by mistake. There are two ways to get
one:

- **`--socket PATH`**: the store makes the socket, with the mode of
  `--socket-mode` (`0660` by default: owner and group), and removes it when
  it stops. A socket left by a store that did not stop cleanly is removed
  at start if nothing answers on it; a store already listening there, or a
  file that is not a socket, stops the new one instead. The path may be at
  most 107 bytes long.
- **Socket activation by systemd**: a `.socket` unit makes the socket and
  owns its path and permissions, and the store takes it from systemd
  (`LISTEN_FDS`). Clients that connect while the store restarts wait
  instead of failing. A socket from systemd wins over `--socket`, which
  wins over `--host` and `--port`, so adding the unit needs no change to
  the store's options. For a user service:

  ```ini
  # ~/.config/systemd/user/haskoin-store-bch.socket
  [Socket]
  ListenStream=%t/haskoin-store/bch.sock
  SocketMode=0660

  [Install]
  WantedBy=sockets.target
  ```

  A `.socket` unit starts the `.service` of the same name.

Test it with `curl --unix-socket /run/user/1000/haskoin-store/bch.sock
http://localhost/health`. nginx reaches it with
`server unix:/run/user/1000/haskoin-store/bch.sock;` in an `upstream`. A
client on a Unix socket has no address, so the access log shows `unix` for
it unless the proxy sends `X-Forwarded-For`. Nothing else in the store
looks at the client's address, and WebSocket events work the same.

### Endpoints at a glance

| Area | Endpoints |
| --- | --- |
| Blocks | `/block/best`, `/block/latest`, `/block/:hash`, `/blocks`, `/block/height/:h`, `/block/heights`, `/block/time/:t`, `/block/mtp/:t`, each with a `/raw` variant where it makes sense |
| Transactions | `/transaction/:txid`, `/transactions`, `/transactions/block/:hash`, `/transaction/:txid/after/:height`, `POST /transactions`, `/raw` variants |
| Mempool | `/mempool`; on Bitcoin Cash `/dsproof` and `/dsproof/:id` (double-spend proofs, as `getdsprooflist` and `getdsproof` of the node, [Redis: the fleet](#redis-the-fleet)) |
| Addresses | `/address/:addr/{transactions,transactions/full,balance,unspent}` and the multi-address forms `/address/{transactions,transactions/full,balances,unspent}?addresses=…` |
| Xpubs | `/xpub/:xpub`, `/xpub/:xpub/{transactions,transactions/full,balances,unspent}`, `DELETE /xpub/:xpub` (drop from cache); `derive=legacy\|compat\|segwit` picks the address type (`normal`, the old name of `legacy`, still works) |
| Tokens | `/address/:addr/tokens`, `/token/:category/{holders,unspent,transactions}`; outputs, inputs and UTXO have a `token` field on Bitcoin Cash (`docs/cashtokens.md`) |
| Store | `/health` (503 when unhealthy, Redis included), `/dbstats` |
| Events | `/events`, as JSON lines over HTTP or as a WebSocket; `after=` resumes, and a WebSocket client can filter by address, xpub or Bloom filter |
| Blockchain.info | `/blockchain/multiaddr`, `/blockchain/balance`, `/blockchain/rawaddr/:addr` (also at its aliases `/blockchain/address/:addr` and `/blockchain/xpub/:addr`, the paths of Blockchain.info's older JSON API), `/blockchain/unspent`, `/blockchain/rawtx/:txid`, `/blockchain/rawblock/:hash`, `/blockchain/block-height/:height`, `/blockchain/blocks/:milliseconds`, `/blockchain/latestblock`, `/blockchain/unconfirmed-transactions`, `/blockchain/export-history`, `/blockchain/q/…` |

Turn off the Blockchain.info endpoints with `--no-blockchain-info`. They
keep the API of Blockchain.info as it is, field for field. `connected`
in `info` of `/blockchain/multiaddr`, the count of the server's peers, is
always 0: the store has no peers, it follows its node. The xpub
endpoints are always on: they answer from the fleet's cache in Redis.
Unless asked for CashAddr with `cashaddr=true`, `/blockchain/balance`
keys the addresses of Bitcoin Cash in the legacy form of Base58, with the
prefixes of the network, on every network of Bitcoin Cash, its test
networks and regtest included. `/blockchain/multiaddr` does the same on
mainnet only, until the store takes a haskoin-core whose encoder of its
answer has the same fix.
A number or a hash in a path is read exactly: decimal digits within the
range of what it names (32 bits for a height, 64 for a time in
milliseconds), and exactly 20 bytes for the hash160 of
`/blockchain/q/hashtoaddress/:hash`. Anything else is answered 404, as a
parameter that does not parse.

### Tokens of Bitcoin Cash

Since May 2023 an output on Bitcoin Cash can hold tokens (CashTokens): a
fungible amount of one category, a non-fungible token, or both. The store
reads them from every output, keeps a token balance for each address and
category, and indexes each category. On Bitcoin there are no tokens: the
token endpoints answer with empty lists, and the JSON has no `token` field.

The token balances of an address, one per category:

```sh
curl http://localhost:3000/address/bitcoincash:qz.../tokens
```

```json
[
  {
    "address": "bitcoincash:qz...",
    "category": "084c...93ae",
    "confirmed": "1000",
    "unconfirmed": "0",
    "nfts": 0,
    "utxo": 1,
    "txs": 2,
    "received": "2000"
  }
]
```

- **Amounts are strings**, since a category can have up to 2^63 − 1 tokens,
  more than a JSON number holds exactly in many languages.
- **They count the mempool**, as the balance of an address does: `confirmed`
  is what blocks hold and the mempool does not spend, and `unconfirmed` what
  the mempool adds. Their sum is what the address holds now.
- **`nfts`** is the number of non-fungible tokens, **`utxo`** the number of
  unspent outputs that hold the category, **`txs`** the number of
  transactions that moved it to or from the address, and **`received`**
  every fungible token that the address ever received, spent ones included.

The category is the id of the transaction whose output 0 the first
transaction of the tokens spent. Its endpoints:

```sh
curl 'http://localhost:3000/token/084c...93ae/holders?limit=10&offset=0'
curl 'http://localhost:3000/token/084c...93ae/unspent?limit=10'
curl 'http://localhost:3000/token/084c...93ae/transactions?limit=10'
```

- **`/holders`**: a token balance for each address that holds the
  category, in the order of the addresses' bytes, a page at a time with
  `limit` and `offset`. Tokens in outputs without an address are in no
  one's balance.
- **`/unspent`**: the unspent outputs that hold it, newest first: those of
  the mempool, then those of blocks that the mempool does not spend. Pages
  as an address's unspent outputs, with `limit`, `offset` and `height`.
- **`/transactions`**: the transactions that created, moved or burned it,
  newest first, those of the mempool first, paged the same way.

Every output, input (the output it spends) and unspent output has a `token`
field on Bitcoin Cash: `null` without tokens, and otherwise the tokens as the
CashTokens test vectors and Bitcoin Cash Node's RPC write them:

```json
"token": {
  "category": "084c...93ae",
  "amount": "1000",
  "nft": {"capability": "minting", "commitment": "01"}
}
```

`nft` is there only for an output that holds a non-fungible token. The
tokens are written at the front of an output's script, so its `pkscript`
has them too. The Haskell client of
[haskoin-core](https://github.com/jprupp/haskoin-core) has a
request for each endpoint (`GetAddrTokens`, `GetTokenHolders`,
`GetTokenUnspent` and `GetTokenTxs`), and `scriptTokens` reads the tokens of
a script. The API reference describes every field, with an example of
each answer.

## How it works

```
            RPC, ZeroMQ
full node ─────────────► follower ──► RocksDB ──► web server ──► clients
    │                                                 ▲
    └──────────────────► mirror ──► Redis: tip, pool, cache ◄──► other stores
```

- The **follower** (`Haskoin.Store.Follower`) walks the node's best
  chain. When the node says that its chain moved, it asks the node's RPC
  where the chain is, takes back the blocks that the node left, and
  imports the blocks that it lacks, each read from the node's files in
  place ([docs/node.md](docs/node.md)). It checks no
  rule of the chain: only that the bytes are the block that it asked for.
  Each block is one atomic RocksDB batch, so a crash never leaves a
  half-written block.
- **A block is imported in stages**, so that a full block takes a second
  or two: what it needs is worked out on all cores, everything it will
  read is read from RocksDB ahead of time, many keys at once, and then the
  rules of the indexes run in memory. See
  [Importing a block](#importing-a-block).
- The **mirror** (`Haskoin.Store.Mirror.Run`), in the store that keeps the
  pool, keeps the pool that the fleet shares in Redis equal to the node's
  mempool ([docs/mempool-mirror.md](docs/mempool-mirror.md)).
- **The database holds the chain alone.** The mempool is the pool in
  Redis; RocksDB has no mempool of its own.
- **Reorganisations** are the node's: the follower takes back blocks until
  its tip is on the node's chain, then imports the node's blocks. It
  stops, and fails `/health`, if the node is on another network or
  pruned, if the node's chain leaves the settled block (which the store
  cannot take back), or if the node gives bytes that are not the block
  asked for ([docs/node.md](docs/node.md), "What stops the store").
- The **web server** answers from the view of RocksDB at the fleet tip,
  with the fleet's pool in Redis on top, and xpubs from their cache in
  Redis.

### Importing a block

A full block of Bitcoin, 4,000 transactions, took a store of mainnet 13 to
18 seconds to import, with its disk and half its cores idle. The time went
into some 30,000 reads of RocksDB, made one after another from one thread,
many of them of a key that had just been read.

Now a block goes through four stages:

1. **Prepare:** the hash of each transaction, the address of each output
   and the sizes, from the block alone, on all cores.
2. **Read ahead:** every key of the chain that the rules will read, with
   RocksDB multi-gets, eight at a time for each core, into a cache that
   belongs to the batch. Each key is read once.
3. **Apply:** the rules of the indexes, one transaction after another, as
   before, with the coins that were read ahead. They find everything in
   memory.
4. **Write:** one atomic batch, as before, serialised on all cores and
   handed to RocksDB a buffer of 256 KiB at a time.

The balances of the addresses of a block and the spenders of the outputs
that it spends are in none of the stages: since database version 23 they
are not read. The block writes how they change, as RocksDB merge records,
and RocksDB works out the values when they are read. On a store of mainnet
they were more than half of the read ahead.

- **Nothing is read to check a block.** The node validated it, and the
  store checks no rule of the chain. No spender of the chain is read, and
  no output that the block itself makes: the rules find it in the changes
  of the batch. Only a coinbase is looked up in the chain in case it is
  confirmed already, as two of 2010 were: that is data, not a check.
- **What keeps the store's own data right stays:** the unspent outputs
  that the block spends, which the balances and the indexes are made
  from, and the order in which transactions are applied. Reverts check
  what they always did.

Measured with `haskoin-store-bench import`, on four cores of an AMD Ryzen
9 3900X, with a database of a million unspent outputs on tmpfs and blocks
of 3,500 transactions, milliseconds a block:

| | 1.15.1 | 1.16.0 |
| --- | ---: | ---: |
| Syncing: the mempool is empty | 1,381 | 382 |
| At the tip: every transaction is in the mempool first | 2,321 | 841 |

Of the 382 ms, 36 prepare, 75 read ahead, 63 apply the rules and 208
write a batch of 65,410 keys and 6.6 MB.

That was with the batch given to RocksDB one key at a time. Packed into
buffers, its write took 86 ms where it took 134, in later runs of the same
benchmark in which the whole block went from 250 to 198 ms, and from 522
to 447 ms at the tip. Without the reads of balances and spenders, in a
third set of runs, the read ahead went from 56 to 21 ms and the block from
189 to 148 ms, and from 433 to 398 ms at the tip. Without the reads that
checked a mined block, in a later set, a block of chains of transactions
went from 161 to 138 ms. These were measured while the database still had
a mempool of its own, which it no longer has.

A store of mainnet gains more than the benchmark shows. In the benchmark
a read is 30 microseconds of CPU, as the files are in memory. On the
store of mainnet that this was made for, a read waits for a disk, which
gave five times more reads a second when asked for 32 at a time than one
at a time: its reads are slower than the benchmark's, and gain more from
being made together.

`docs/block-import.md` has the design, what was measured, and what was
not done, with the reason for each.
The stages are timed for StatsD: see [StatsD](#statsd).

### Publishing

A transaction that a client posts (`POST /transactions`) goes to the node
that the store follows (`sendrawtransaction`), and the answer is what the
node said (`Haskoin.Store.Web.Publish`):

| What happened | Answer |
| --- | --- |
| The store has the transaction in a block | 200 with its id; nothing is sent |
| The node took it, or had it | 202 with its id and "A full node took the transaction." |
| The node refused it | 400 with "A node refused the transaction: " and the node's reason |
| The node did not answer | 500 |

- **The node judges.** The store checks nothing of the transaction
  itself: a check of its own could only disagree with the node, and the
  node's answer is the one that counts. The node runs every script,
  holds the transaction to its own rules of relay, and relays what it
  takes to its peers.
- **No waiting for the echo.** The answer does not wait for the
  transaction to come into the pool. The pool has it a moment after the
  node took it, when the node says so over ZeroMQ and the keeper fetches
  it. A 202 says that the node took the transaction, not that the
  network did.
- **Nowhere else to send it.** The store is no peer of any node, so when
  its node does not answer, the transaction is not sent at all.

`docs/publishing.md` has the design.

### The database

RocksDB holds the chain alone. The mempool is the fleet's pool in Redis.

- **The chain's data is written once and is the same on every server** that
  has the same blocks. A confirmed transaction has the time of its block.
  What spends its outputs is under keys of its own, so its record never
  changes.
- **Unconfirmed transactions live in Redis**, in the pool that the fleet
  shares, and are applied on top of the chain when a query is answered.
  A reverted block's transactions leave RocksDB; the tip move hands them
  back to the pool.
- **A transaction that leaves the mempool unconfirmed is forgotten**: the
  node replaced it, a block spent its coins, or the node let it go. The
  store expires nothing by a clock of its own. The API answers 404 for
  it, or 410, with the transaction that won, for one that a block replaced
  in the last 2016 blocks: a block that spent what it spent while it was
  in the pool, or after the node dropped it ([docs/fleet-mempool.md](docs/fleet-mempool.md)).
- **Each request reads one snapshot** of the database, at the fleet tip, so
  everything in an answer is of the same moment.

`docs/README.md` lists every page about how the store works inside, the
question that each answers, and the words they use. Start with
`docs/one-fleet.md`, which has the reasons, then `docs/tip-first.md`,
which says what happens when a block arrives, and
`docs/fleet-mempool.md`, the pool in detail and its tests.
`docs/concurrency.md` says, for everything that runs at the same time,
in a store and across a fleet, who may change what, and why nothing
breaks.
The layout of the keys is described in `Haskoin.Store.Database.Types`.

### The block files

The store keeps no block files of its own: every block that it imports,
and the coins that each block spent, are in the node's `blk*.dat` and
`rev*.dat`, which it reads where they are
([Shared block files](#shared-block-files)). The database says where
each block and its undo record are in them, written in the batch of the
block's import, and a raw block (`/block/:hash/raw`,
`/blockchain/rawblock/:hash?format=hex` and the other raw blocks) is one
read of a file, whose header must hash to the block asked for: the files
of a node can hold other blocks where the database recorded one, after
the node crashed, and a store never answers with them
([docs/shared-files.md](docs/shared-files.md)).

- **Room on the disk**: none for the blocks, which are in the node's
  folder, not pruned: the chain is on the machine once.
- **The cost**: no write of a block; one read of the node's files for a
  raw block, and one more of an undo record for the transactions of a
  block.

`docs/block-files.md` has the reader, why it never writes, the places in
the database, and what later phases will do with the files.

### Shared block files

The store reads the node's `blk*.dat` and `rev*.dat` where they are,
and never writes, renames, truncates or locks anything in the node's
folder. The folder is `--node-blocks`, or else the `blocks` folder
beside the log that the node's `getrpcinfo` names, checked to be the
node's (its first block is the genesis block of the network, a file
holds the node's best block, and its block index is beside it).

- **The node must run on this machine, with files that the store can
  read.** Otherwise the store does not start: it names the folder that
  it tried, and says to give the folder with `--node-blocks` if it is
  elsewhere, and to run the store as the node's user or give the store's
  user read access. Bitcoin Core makes its files readable by its own
  user only, so the store runs as that user or is given entries in the
  access control lists of the files; Bitcoin Cash Node can share them
  with a group (`-sysperms`): see the permissions in
  [The node](#the-node). A node on another machine meets the same
  refusal: the store does not ask where the node is, only whether its
  files are found and can be read.
- **The bootstrap reads the same files**: `haskoin-store-bootstrap
  --node-blocks` builds the store from the node's folder in place, and the
  store then follows the node from the same files (below).
- **The folder is kept**: the database records it at the first start,
  and a start that would read another folder is refused with what to do
  (name the recorded folder with `--node-blocks` if it is still the
  node's, or bootstrap a new database).
- **What can move**: a node that is killed writes again, after it starts,
  the blocks that it had not flushed, at other places. The store folds a
  block into its settled files only once the node has flushed its places
  (Bitcoin Core and Bitcoin Cash Node flush about once an hour); until
  then the block is served from the tip layer, and when the node starts
  again the store checks where its files hold each block of the tip layer,
  and records the new places. A settled block that moved, or a file
  shorter than what the node had flushed, stops the store for good: the
  node's files were replaced, and only a new bootstrap mends that.

`docs/shared-files.md` has the design, what was observed of both nodes
after a crash, and every case that stops the store.

The records of both nodes are read and written by `Haskoin.Store.NodeFiles`,
which also builds the map of a node's chain from its files
(`Haskoin.Store.NodeFiles.ChainMap`). The program `haskoin-node-files`
runs that map over the `blocks` folder of a real node, to compare with the
node's best block:

```sh
haskoin-node-files map btc ~/.bitcoin/blocks --tip "$(bitcoin-cli getbestblockhash)"
```

It prints the counts of the files and their records, the main chain, its
stale blocks, how the undo records were paired, the time of each step and
the peak memory.

### The bootstrap build

A new store does not have to download the chain. `haskoin-store-bootstrap`
builds one from the `blocks` folder of a node on the same machine, while
the node runs:

```
NODE_RPC=http://user:password@127.0.0.1:8332 \
  haskoin-store-bootstrap --net btc --dir /srv/haskoin \
  --node-blocks /srv/bitcoin/blocks
```

It reads the node's block and undo files where they are, and copies
nothing: the store that follows the node then reads the same files
([Shared block files](#shared-block-files)). It reads every block on
every core, in no order, and writes the *settled files*: flat files with
the place of every transaction, the spender of every output, the
transaction ids and the record of every address. Then it reads the blocks
a second time for the outputs that nothing spends, counts them and sums
their amounts, compares both with what the node says of its own coins at
that height (`gettxoutsetinfo none HEIGHT`), and only then writes them to
the database, with the place of every block.

- **What it gives**: a store that answers from the settled files for the
  history, and from its database for the blocks above them (the tip
  layer). Start `haskoin-store` on the same `--dir`, following the same
  node ([docs/settled-api.md](docs/settled-api.md) says what the settled
  files cannot answer yet).
- **What it checks**: the merkle root of every block, that every input
  spends an output that exists and is spent once, that each undo record
  is that of its block and agrees with the outputs, and the count and the
  amount of the coins against the node. It checks no proof of work and
  runs no script: the node judged every block.
- **What it needs**: the node's `blocks` folder, not pruned, written by
  Bitcoin Core 0.15 or later or by Bitcoin Cash Node, readable by the
  program (the permissions are those of [The node](#the-node)), and the
  node's RPC (`--node-rpc`): the program checks that the folder is the
  node's, and asks the node to flush once it has read the files, so that
  a node that starts again cannot change what it read. The check of the
  coins needs `-coinstatsindex=1` on the node.
- **What it writes**: the settled files and the database, in `--dir`,
  and temporary files in `--build-dir`. Nothing in the node's folder, and
  no block file: the database names the places of the blocks in the
  node's files, so the store that follows must read the same folder.

Without `--node-rpc` the program does not start: it needs the node to
find and check its folder, to flush it, and to check the coins.

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--net` | `NET` | none: needed | Network of the node |
| `--node-blocks` | `NODE_BLOCKS` | found from the node's log path | The `blocks` folder of the node of `--node-rpc`, on this machine, read in place: nothing is copied or written, and the store then reads the same files |
| `--dir` | `DIR` | none: needed | Data directory of the store, as `--dir` of `haskoin-store` |
| `--build-dir` | `BUILD_DIR` | `DIR/NET/bootstrap` | Folder of the temporary files, removed at the end |
| `--cores` | `CORES` | all | Cores to use |
| `--memory` | `MEMORY` | half of what is available | Memory to use, such as `24G` |
| `--margin` | `MARGIN` | `100` | Blocks below the best block of the files where the bootstrap ends |
| `--node-rpc` | `NODE_RPC` | none: needed | RPC of the node, such as `http://user:password@127.0.0.1:8332`: where its files are, the flush of its files, and the coins to check against |
| `--node-rpc-socket` | `NODE_RPC_SOCKET` | none | Unix socket of that RPC |
| `--keep` | `KEEP` | off | Keep the temporary files at the end |
| `--bench` | `BENCH` | off | Print the cost of each step at the end |

Give the RPC as `NODE_RPC` to keep its password out of the list of
processes. The command line wins. An empty variable counts as unset, and
one that does not parse stops the program with its name, as it stops the
server.

`docs/bootstrap.md` has every step, the formats, what is checked and what
is trusted, what was measured, and what is not written yet.

### A database of another version

This is version 27 of the database, which records the node's folder
whose block files the store reads (`docs/shared-files.md`), without the
two column families of the mempool of Store 2. **The
store converts no database of another version**: it refuses one when it
starts, says so, and leaves it as it was. Remove the database folder, or
point the store at a new data directory (`--dir`), and make the store
again with `haskoin-store-bootstrap` or by letting it sync. The data model
is going to change a lot, and a store is made again in about an hour.

### Tokens

An output with tokens has the address of its locking script, read by
haskoin-core 4.0 after it takes off the token prefix, so the coins of one
script stay under one address with or without tokens. Importing a block
writes what its transactions do to tokens next to what they do to coins:
the token balance of each address and category, and for each category its
transactions and its unspent outputs, in column families of their own. The
holders of a category are the same balances under a second key, in a
column family of their own, so that listing them reads no other address. The shared mempool in Redis keeps the
same token entries for the transactions of the pool, which the endpoints
lay over those of the blocks. `docs/cashtokens.md` has the details, and why
each part is built as it is.

### Extended public keys

**The gap.** Addresses are derived up to an exact gap: every address up to
the last used one of each chain, then exactly `--xpub-gap` unused ones, and
always the first `--xpub-gap-init`. A payment further away is not seen, as
a wallet following BIP 44 with the same gap would not see it. Raise the gap
to see it.

**The type of address.** An xpub does not record which kind of address its
wallet derives, so a request names it with `derive`.

- If the xpub has no transactions of the kind asked for, the store looks at
  the first `--xpub-gap-init` addresses of the other kinds.
- If one of them is used, it refuses the request with 400 and names that
  kind. An empty answer would look like a wallet with no money, a mistake
  that is easy to miss.
- The extra reads happen only for wallets that look empty, and never on
  networks without SegWit, which have one kind of address.
- On a network without SegWit, such as Bitcoin Cash, `derive` is taken and
  ignored everywhere it is accepted: the `/xpub` endpoints, `rawaddr`,
  `activeP2SH` and `activeBech32` of the Blockchain.info endpoints, and the
  keys of `/events`. Every kind is the legacy one before it is used, so the
  cache keeps one entry for a key, and no SegWit address is ever derived
  there.

### The cache of a fleet

The fleet has a cache of xpubs
(`Haskoin.Store.Fleet.XPub`), because its servers do not answer from their
own databases but from one block and one shared mempool.

An entry has two layers:

- what the chain has for the addresses of the xpub, at the block that the
  fleet answers from;
- what the shared pool has for them, which the pool's own script writes as
  it changes the pool.

The first follows from the chain, so any server writes the same. Nothing
has to be claimed or repaired: the server that moves the fleet to a new
block applies what the block did, in the same Redis commit that moves the
tip and the pool. A big move is written in pieces under the entries'
version marks, so a request waits or is answered again and never sees half
of it. A reorganisation is undone address by address, from the store's
views of its database at recent blocks: it never empties the cache.

An entry also holds a gap's worth of addresses after the window, derived
ahead of time, so a payment to the next address of a wallet is in its
entry as soon as the pool takes it. `docs/xpub-indexing.md` has the design.

### Where the code is

| Module | What it does |
| --- | --- |
| `Haskoin.Store.BlockStore.Import` | The importer that the follower writes blocks with: the import, its metrics, the fold of the settled files |
| `Haskoin.Store.Follow` | How a store follows its node's best chain: each step from the node's answers, pure, and the walk over any source of answers |
| `Haskoin.Store.Follower` | The follower: the walk on events, its stops, and the chain that the web server reads |
| `Haskoin.Store.Mirror`, `Haskoin.Store.Mirror.Run` | The mirror of the node's mempool: the pure machine, and the runner that the keeper of the pool runs (`docs/mempool-mirror.md`) |
| `Haskoin.Store.Mirror.Node` | What the mirror asks the node: its mempool, its transactions, the transactions given back, the double-spend proofs |
| `Haskoin.Store.Node.Link` | The link to the node that a store follows: its RPC, its ZeroMQ socket, the two waits of the nodes, the check of the node |
| `Haskoin.Store.Node.Rpc` | Where the node's RPC is, the store's words for a call that failed, the methods that haskoin-core's client lacks, and the lists of the methods that the store and the bootstrap call; the clients themselves are haskoin-core's (`Haskoin.Bitcoind.Rpc`, `Haskoin.Bitcoind.Zmq`) |
| `Haskoin.Store.Node.Locate` | Where the block files of the store's node are, and whether the store can read them: the rule, pure, and the check of a folder |
| `Haskoin.Store.Node.Watch` | The watch of a node's files: where each block is, and when its place is durable, from the stamps of the node's block index |
| `Haskoin.Store.Node.Shared` | The watch as the follower holds it: a block read and checked in the node's files, the places that moved, what may be folded |
| `Haskoin.Store.Node.Spends` | The coins that a block spends, as the store's database holds them as of the block's parent: what tells the block's undo record in the node's files from a sibling's |
| `Haskoin.Store.Manager.Files` | Where a store reads its blocks, decided at its start, and the start of the watch |
| `Haskoin.Store.Logic` | The rules that import and revert blocks, which check nothing of the chain |
| `Haskoin.Store.Database.Writer` | A batch of writes, with its read cache and its reads ahead |
| `Haskoin.Store.Database.Table` | The hash tables of a batch, whose keys are hashed quickly |
| `Haskoin.Store.Database.Merge` | The merge operators of balances and spenders, which are C functions (`cbits/`) |
| `Haskoin.Store.Database.Query` | The queries of the chain's column families |
| `Haskoin.Store.Database.Reader` | Opening the database, with its column families and metrics |
| `Haskoin.Store.Database.Query.Pooled` | The queries of the chain with the fleet's pool on top |
| `Haskoin.Store.Database.Views` | Views of the database at recent blocks, one of them the fleet tip |
| `Haskoin.Store.Database.Views.Readers` | The count of readers of each view, and when it is released, with its proof |
| `Haskoin.Store.Database.Slices` | Stored blocks and transactions read in part, for what an answer needs |
| `Haskoin.Store.Database.Version` | The version of the database, and the refusal of any other |
| `Haskoin.Store.Bootstrap` | The bootstrap build: the steps, their markers, the check of the coins and the hand-over |
| `Haskoin.Store.Bootstrap.Coins` | The unspent outputs read from the block files, counted with their amounts, and loaded into the database |
| `Haskoin.Store.Bootstrap.Node` | What the bootstrap asks the node: its best block, its log path, a flush of its files, and the count and amount of its coins |
| `Haskoin.Store.Settled.Build.*` | The settled files, step by step: the scan, the join of spends and outputs, the ids, the addresses |
| `Haskoin.Store.Settled.Files.*` | The formats of the settled files, pure |
| `Haskoin.Store.Settled.Kernel.*`, `Settled.Scan.*` | The bindings of the kernels in C (`cbits/`), their records, and the slow function that says what the scanner must give |
| `Haskoin.Store.BlockFiles` | The reader of the node's block and undo files, which reads records at their places and has no function that writes |
| `Haskoin.Store.NodeFiles` | The records of the block and undo files of either node: the mask, the walk of a file, a block, the checksum and the coins of an undo record, and the same records written |
| `Haskoin.Store.NodeFiles.ChainMap` | The map of the chain from a node's files: which blocks are the main chain, where each is, and where its undo record is (with `BlockTable` and `HashIndex`, its columns) |
| `Haskoin.Store.NodeFiles.Compress` | The compact forms in which the nodes write a coin: amounts, scripts and the numbers of the disk formats |
| `Haskoin.Store.Database.BlockIndex` | Where each block is in the files, written with its batch; a raw block from the files |
| `Haskoin.Store.Database.Stalls` | The default number of RocksDB background jobs, and the watch on write stalls |
| `Haskoin.Store.XPub` | The vocabulary of the xpub cache: its reads and the budget of a job |
| `Haskoin.Store.XPub.Indexer` | The threads that read xpubs into the cache, and the queue of their jobs |
| `Haskoin.Store.Alarm` | A sleep in the system until a deadline, which another thread cuts short: for the threads that wake only when something is due |
| `Haskoin.Store.XPub.Lock` | The lock in Redis that keeps two stores from reading the same xpub |
| `Haskoin.Store.XPub.Service` | The door to the fleet's cache of xpubs: a hit answers, a miss asks the indexer |
| `Haskoin.Store.Fleet.Member`, `Haskoin.Store.Fleet.XPub` | A fleet, and its cache |
| `Haskoin.Store.Fleet`, `Haskoin.Store.Fleet.Pool` | The rules of the fleet tip and of the pool, as pure decisions |
| `Haskoin.Store.Fleet.Redis` | Those rules carried out in Redis, each change in one step |
| `Haskoin.Store.Fleet.Lease` | The lease in Redis that makes one store of the fleet the keeper of the pool |
| `Haskoin.Store.Fleet.Records` | The keeper's records of the pool in its own database, so that the pool survives a loss of Redis and a crash of the node |
| `Haskoin.Store.Fleet.Proofs` | The double-spend proofs of the pool in Redis, as Bitcoin Cash Node shows them |
| `Haskoin.Store.Fleet.Atomic` | A decision made in Haskell from what Redis says, and carried out only if Redis still says the same |
| `Haskoin.Store.Fleet.Atomic.Cells` | What a write does to one cell, said once, with the proof that a decision sees its own writes as the model of Redis has them |
| `Haskoin.Store.Fleet.Atomic.Keys` | The questions and writes of a decision, with the kind of each key in its type |
| `Haskoin.Store.Fleet.Pool.Decide` | Every change to the shared mempool, as such decisions |
| `Haskoin.Store.Fleet.XPub.Decide` | Every change to the cache of extended public keys, the same way |
| `Haskoin.Store.Web`, `Haskoin.Store.Web.Events` | The web server, made of the endpoints of haskoin-core |
| `Haskoin.Store.Web.State`, `...Web.Blocks`, `...Web.Binfo` and the others | Its handlers, by area |
| `Haskoin.Store.Web.Paging` | The limit and offset of a page, from the request and the server's limits, with their proof |
| `Haskoin.Store.Web.Pieces` | Answers that are sent while they are read |
| `Haskoin.Store.Web.Listen` | A Unix socket to listen on, made by the store or passed by systemd |
| `Haskoin.Store.Web.Admission` | The limit on long requests answered at once, and the line in front of it (CoDel) |
| `Haskoin.Store.Web.Congestion` | The delay of GHC's scheduler, and the controller that moves the limit with it |
| `Haskoin.Store.Runtime` | GHC's garbage collector, as StatsD metrics |
| `Haskoin.Store.Exception` | Handlers that let a thread be stopped, and cleanups that cannot be cut short |
| `Haskoin.Store.Manager` | Wires a store together from its two halves |
| `Haskoin.Store.Manager.Fleet` | The half that stays: RocksDB, the watch on its stalls, the fleet in Redis |
| `Haskoin.Store.Manager.Node` | The half that follows the node: the link, the follower, the watch of the node's files, the mirror |
| `Haskoin.Store.Manager.Config` | The configuration of a store, which both halves read |
| `Haskoin.Store.ChainView` | The chain as the web server reads it, whatever its source |
| `Haskoin.Store.NodeHealth` | What `/health` reads of the node, the follower and the mirror, and the body of its answer |
| `Haskoin.Store.Startup` | Errors that stop the store from starting, said so an operator can act |
| `Haskoin.Store.Log` | The log of the store: a plain record of a level, a tag and a function that writes a line, to standard error by default |
| `Haskoin.Store.Outage` | Logs once that Redis or another dependency stopped working, and once that it is back |
| `Haskoin.Store.Web.Publish` | Giving a posted transaction to the node over its RPC, and the answer from what the node said |

The tests hold the cache to the queries of `Query.Pooled` at the fleet tip
with the pool: every cached entry equals what they give, after random
histories of payments, blocks, reorganisations and builds.

## Monitoring

`tools/hsq/hsq` is a small client for people: `hsq` prints a summary of a
store's health, and `hsq /block/best` any answer of the API, laid out and
coloured, over a Unix socket, HTTP or HTTPS. See `docs/hsq.md`.

### Health

A store is unhealthy when Redis does not answer within two seconds, when
it has no view of the fleet tip, or when its lease in the fleet has
lapsed: it then knows nothing of the mempool, answers no xpub query, and
answers 503. A load balancer should stop sending it requests until
`/health` passes again. A store that syncs from scratch is unhealthy until
it reaches the fleet tip.

`/health` returns the result of the latest check as JSON. Point your load
balancer at it.

| Status | Meaning |
| --- | --- |
| 200 | Every check passes |
| 503 | A check fails, Redis included; the body says which |

Each request works out the checks when it comes, the ages included,
from what the store keeps: nothing in the answer is older than the
request, but whether Redis answers, which the store finds out from the
requests that use Redis and from a ping every five seconds (Redis sends
no signal when it comes back), and the database, which the store reads
every five seconds. The store also runs the checks by itself, to log a
change of health and to tell its fleet whether it may take its turns:
as it starts, at each new block, at each change of its node's state or
best block or of the state of its mirror of the mempool, and when the
best block becomes older than `--block-timeout`; never on a clock.
`--health-check-interval`, which set a period for that check, is gone.

The checks are: the node (`"node"`), how far the database is behind the
node's best block, the age of that block and of the last transaction,
the transactions of the node's mempool asked for and not taken in yet,
the database, and Redis (`"redis"` in the JSON). The age of the last
transaction and the transactions on their way decide nothing.

**Until the store has heard its node's best block** since it started, it
cannot tell how far behind its node it is, and does not pretend to:
`blocks` fails, with `"headers": null` and `"diff": null`, and its text
says that the best block of the node is not known yet. That lasts a
moment after the store starts, or for as long as its node does not
answer. A store in a fleet takes no turn in it until then, and none
while `blocks` fails: a store that started far behind its node once
measured itself against its own best block, found itself well, and
moved the fleet back to it. Nor does it take one while it is more than
50 blocks behind its node, whatever `--max-lagging-blocks` allows: that
option is the threshold for traffic, and decides `/health`; 50 blocks
is the distance at which the fleet starts its shared mempool again.

**The ages of the best block and of the last transaction** (`last-block`
and `last-tx`) count from the block's time, or from when the store first
heard of the block if that is earlier, and are never negative. A block's
time may be up to two hours ahead of the clock by the rules of consensus,
and is on testnet4 as a rule: counted from its own time, such a block
was younger than nothing, and the checks could not fail until up to two
hours after `--block-timeout`. Counted from when the store heard of it,
they fail on time. After a restart, the store first hears of its node's
best block as it starts; the block's own time is then the earlier, and
keeps an old tip old: a chain that stopped does not look new because the
store started again.

**Each check says in words what it found**, in its `"text"`, and the
`"text"` at the top says what that means for the whole store, such as:

> The store is not healthy. The node is in its initial block download:
> its chain is behind the network's, and so is the store's.

They are for people looking at a store; a program should read `"ok"` and
the numbers, as the wording may change.

**The node** is in `"node"`, and **the mempool** in `"mempool"`: both are
described in [Health check](#health-check). The mempool is no check: a
store whose pool is not synced yet is healthy, and the `"text"` at the
top says that the pool is not synced.

**The database** is in `"database"`, as RocksDB reports it every five
seconds: `"writes"` is `flowing`, `delayed` or `stopped`, with
`"pending-compaction-bytes"` and `"delayed-write-rate"` (bytes a second, 0
when not delayed), and the work that explains it: `"running-compactions"`,
`"running-flushes"`, `"immutable-memtables"` (full tables in memory waiting
to be flushed), `"size-bytes"` and `"live-data-bytes"` of the files, and
`"background-errors"` since the database opened. RocksDB delays writes and
then stops them when its compactions fall behind ([RocksDB](#rocksdb)).
Only stopped writes fail the check, as the store then imports nothing. A
number that RocksDB does not give is `null`, never 0. A `"writes"` of
`null`, which the store gives too before its first reading at start, fails
the check: the store cannot tell whether it imports blocks. Any other
`null` decides nothing. `"size-bytes"` counts the table files that the
database reads now (`rocksdb.live-sst-files-size`): before 3.0.0 it also
counted those that only an old version still held, a property that walks
every file of every version, and costs more the more files there are. The
store logs a warning when writes are delayed or stopped and a line when
they recover.

- **Stopped writes make the store unhealthy:** it imports nothing until
  they flow again.
- **Delayed writes do not.** RocksDB slows writes for seconds at a time
  during a sync, and the store answers requests at full speed meanwhile.
  If the delay makes it fall behind, the check of the blocks says so.

**A server that is not synchronized with the network**, because it does
not have the block to answer from yet or cannot reach its Redis, answers
any request with 503 and `{"error": "behind-fleet"}`, with the message
"This server is not synchronized with the network". Have the load balancer
try another server, and alert if one keeps saying it: its `/health` and
its log will say why.

### Overload

A store asked for more than its cores can do still answers the simple
requests at once. Only so many long requests run at once, and the limit
follows what the cores keep up with.
[docs/congestion-control.md](docs/congestion-control.md) explains the
design.

- **What is limited:** the long routes, those that answer lists, whole
  blocks and xpubs. Each holds a slot until its last byte is sent.
  Requests for one thing by its key, such as a transaction or a balance,
  and those that read nothing from the database, such as `/health` and
  `/events`, are not limited.
- **The limit adapts.** A probe on each core notes how late a woken
  thread runs, less the pauses of GHC's collector: a hundred times a
  second while long requests run, and never while none does, so that an
  idle store costs nothing. Every half second, if
  the slowest tenth of those delays was over `--target-delay` (25 ms)
  and the cores were used at 90%, the limit comes down by a quarter, at most once in the time a request
  holds its slot. If it was under, every slot was in use and the cores
  were used under 90%, the limit grows as TCP CUBIC's window does: fast
  back toward the level of the last cut, then past it. It stays between
  `--min-requests` (two a core) and `--max-requests` (sixteen a core).
  Requests that wait for the disk give their cores back, so the limit
  grows for them; busy cores stop it growing.
- **A request for an xpub that is not cached** gives its slot back while
  it waits for the indexer, which bounds that work itself.
- **The line** in front of the slots holds up to `--request-queue` (64)
  requests for up to `--request-wait` (1 second). It is managed by CoDel:
  when even the shortest wait in 100 ms was over 5 ms, the line is
  overloaded, and a request that finds no slot free is refused at once.
  While the cores have room and the limit is under its ceiling, the line
  waits for the limit to grow instead.
- **A refused request** gets 429, `{"error": "server-busy"}` and
  `Retry-After: 1`, as nginx's `limit_conn_status 429` does: clients and
  proxies take it to mean "come back later", where some retry a 503 at
  once. Have the load balancer try another server on a 429 (with nginx,
  `proxy_next_upstream error timeout http_429`).
- **Xpubs:** reading an xpub into the cache is the work of the indexer,
  in threads of its own, not of a request. A request that would wait for
  the indexer too long gets 429, with when to come back
  ([Extended public keys](#extended-public-keys)).
- **Behind nginx:**
  - **Keep connections to the store open:** `keepalive` in the
    `upstream`, with `keepalive_timeout` under Warp's idle timeout of 30
    seconds, and `proxy_http_version 1.1` with
    `proxy_set_header Connection ""` in the `location`. A new connection
    for each request makes the slowest requests much slower under load.
  - **Keep clients apart in the proxy.** The store does not tell clients
    apart. `limit_conn` per client address and `limit_req` do.
- **Off:** `--max-requests 0` answers every request as it comes.
- **Watch** `web.cap.limit`, `web.cap.delay_us` and the refusals in
  StatsD ([StatsD](#statsd)). A limit stuck at the ceiling with long waits
  points at the disk; one stuck at the floor with a high delay points at
  work that is not limited.

### StatsD

With `--statsd`, the store reports:

| Prefix | What |
| --- | --- |
| `web.*` | Timing of every kind of request |
| `web.reruns` | Requests answered again because a cached xpub that they read changed meanwhile |
| `db.*` | Database reads |
| `store.*` | The height of the best block, and the import of each block |
| `fleet.cache.*` | What a server of a fleet does with the fleet's cache of xpubs |
| `rts.*` | GHC's garbage collector |

Every name starts with the prefix and the network: `web.reruns` of a
store of Bitcoin is `haskoin_store.btc.web.reruns`.

With `--statsd-aggregates` the store also works out statistics of each
metric, every second, and sends those: a counter's count as
`stats.counters.<metric>.count`, a gauge as `stats.gauges.<metric>`,
and of a timing its count, sum, mean, longest, shortest and
percentiles, as `stats.timers.<metric>.count`, `.sum`, `.mean`,
`.upper`, `.lower`, `.upper_90` and so on
([statsd-rupp](https://github.com/jprupp/statsd-rupp) has all of
them). `--statsd-no-events` leaves the single samples out, so that only
the statistics are sent: that is for a collector that keeps every line
it is given.

The metrics of the web server:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.<kind>` | timing | Milliseconds to answer a request of one kind, one metric for each: `web.address_balance`, `web.xpub_balances`, `web.transaction`, `web.blockchain_multiaddr` and so on |
| `web.server_errors` | counter | Requests that failed with a server error |
| `web.client_errors` | counter | Requests that failed with a client error |
| `web.reruns` | counter | Requests answered again because a cached xpub that they read changed meanwhile |
| `web.events_connected` | gauge | Clients connected to the stream of events |

The reads of the database, each a count of the items read:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `db.best_block` | counter | Reads of the best block |
| `db.blocks` | counter | Blocks |
| `db.txs` | counter | Transactions |
| `db.balances` | counter | Balances |
| `db.unspents` | counter | Unspent outputs |
| `db.address_txs` | counter | Address transactions |
| `db.xpub_balances` | counter | Xpub balances |
| `db.xpub_unspents` | counter | Xpub unspent outputs |
| `db.xpub_txs` | counter | Xpub transactions |
| `db.xpub_tx_count` | counter | Xpub transaction counts |
| `db.iterators` | gauge | Iterators open on RocksDB |

The metrics of the block store:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `store.blocks` | gauge | Height of the best block |
| `store.block` | timing | Milliseconds to import a block, with publishing its events |
| `store.block_prepare` | timing | Of those, working out what the import needs of the block |
| `store.block_prefetch` | timing | Reading ahead what the rules will read |
| `store.block_read_unspents` | timing | Of the read ahead: the unspent outputs that the block spends |
| `store.block_read_spenders` | timing | Zero: a block reads no spender |
| `store.block_read_balances` | timing | Zero since database version 23: a block no longer reads balances |
| `store.block_apply` | timing | The rules, in memory |
| `store.block_write` | timing | Writing the batch to RocksDB |
| `store.last_block_ms`, `store.last_block_prepare_ms`, `store.last_block_prefetch_ms`, `store.last_block_apply_ms`, `store.last_block_write_ms` | gauge | The same times of the latest block, kept until the next one, so that a chart averaging seconds shows them right at any zoom |
| `db.pending_compaction_bytes` | gauge | Bytes RocksDB has to compact, over every column family, every five seconds |
| `db.write_delayed` | gauge | Writes to RocksDB: 0 flowing, 1 delayed, 2 stopped |

- **The four stages add up to nearly all of `store.block`.** A slow
  `store.block_prefetch` is the disk or RocksDB's cache, and the
  `store.block_read_*` timings say which kind of key it waited for. The
  other three stages are mostly CPU: the write too, which serialises the
  batch and has RocksDB add it to its tables in memory.
- **Every sample of these timings is sent**: there is one a block. Until
  version 1.15.1 `store.block` was made with a sampling rate of zero and
  never reached the StatsD server.

The metrics of the fleet's cache:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `fleet.cache.hits` | counter | Requests about an xpub whose balances the cache gave |
| `fleet.cache.misses` | counter | Requests about an xpub that the cache did not have |
| `fleet.cache.builds` | counter | Entries that this server built, or added addresses to |
| `fleet.cache.build` | timing | Milliseconds to build an entry |
| `fleet.cache.abandoned` | counter | Builds given up because the fleet or the entry moved on |
| `fleet.cache.evictions` | counter | Entries evicted, those of the lowest priority first (GreedyDual) |
| `fleet.cache.emptied` | counter | Times that this server emptied the cache |
| `fleet.cache.xpubs` | gauge | Xpubs in the cache, whichever server cached them |
| `fleet.cache.addresses` | gauge | Addresses that those xpubs have between them |

- **Misses include xpubs being built**, and those built for other
  addresses than they have now. So the share of hits says how much of the
  load the cache takes, not how well it holds what it has.
- **`fleet.cache.emptied`** moves only when the pool starts again: the way
  to the new tip is longer than the stores go through, or a store that is
  alone does not know it. A reorganisation never empties the cache. The
  log says why each time.
- With `--debug` the log also has a line for each entry built and each
  block that the cache was brought to.

The metrics of the garbage collector, sent once a second:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `rts.gcs` | counter | Collections |
| `rts.major_gcs` | counter | Collections of the whole heap |
| `rts.gc_pause_us` | counter | Microseconds that every thread was stopped for the collector |
| `rts.gc_pause_mean_us` | gauge | Mean pause of a collection in the last second |
| `rts.gc_pause_percent` | gauge | Share of the last second that every thread was stopped |
| `rts.gc_cpu_us` | counter | Microseconds of CPU that the collector used, on all cores |
| `rts.nonmoving_sync_us` | counter | Microseconds stopped to end a mark of the non-moving collector |
| `rts.nonmoving_mark_us` | counter | Microseconds that the non-moving collector marked, while the store ran |
| `rts.allocated_bytes` | counter | Bytes allocated |
| `rts.live_bytes` | gauge | Bytes live after the major collections of the second; unchanged without one ([Memory](#memory)) |
| `rts.heap_bytes` | gauge | Bytes that the heap holds from the system |

- **Every collection stops every thread**, the small ones too. While it is
  stopped the store answers nothing, not even `/health`, so a high
  `rts.gc_pause_percent` shows up as slow answers everywhere.
- **The executable runs with `+RTS -T`**, which GHC needs to keep these
  statistics. Without it, as in a program that uses the library, the log
  says so and there are no `rts.*` metrics.
- **The `rts.nonmoving_*` metrics** stay at zero unless the store runs
  with GHC's non-moving collector, as with `GHCRTS=--nonmoving-gc` in its
  environment. The executable uses GHC's default collector (see
  [Memory](#memory)).

The metrics of admission control ([Overload](#overload)):

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.cap.limit` | gauge | The limit on long requests, every half second while long requests run; the gauges of the controller keep their last value while none does |
| `web.cap.delay_us` | gauge | 90th percentile of the scheduler's delay in the last half second, without the collector's pauses, in microseconds |
| `web.cap.lateness_us` | gauge | The same with the collector's pauses |
| `web.cap.used` | gauge | Use of the cores that the controller sees, smoothed over two seconds, in hundredths of the capabilities |
| `web.cap.round_trip_us` | gauge | Time that a long request holds its slot, smoothed, in microseconds: the controller cuts at most once in it |
| `web.cap.overloaded` | gauge | 1 while CoDel finds the line overloaded |
| `web.cap.sojourn` | timing | Milliseconds that an admitted long request waited for its slot |
| `web.cap.refused_full` | counter | Requests refused because the line was full |
| `web.cap.refused_waited` | counter | Requests refused after `--request-wait` |
| `web.cap.refused_codel` | counter | Requests refused by CoDel |
| `web.requests_refused` | counter | Requests refused with `server-busy`, for any reason |
| `web.requests_running` | gauge | Long requests being answered, sent when it changes, at most once a second |
| `web.requests_waiting` | gauge | Long requests waiting for a slot, sent as `web.requests_running` |

And for each long route, named by the fixed segments of its path, such as
`address_transactions_full` or `blockchain_multiaddr`:

| Metric | Kind | Meaning |
| --- | --- | --- |
| `web.cap.<route>.running` | gauge | Slots that it holds, sent as `web.requests_running` |
| `web.cap.<route>.waited` | timing | Milliseconds that a request waited for its slot |
| `web.cap.<route>.held` | timing | Milliseconds that a request held its slot, to the last byte |
| `web.cap.<route>.refused` | counter | Requests refused |

`tools/grafana/haskoin-store.json` is a Grafana dashboard for these,
read from InfluxDB, for a store that sends its own statistics
(`--statsd-aggregates --statsd-no-events`) to
[Telegraf](https://github.com/influxdata/telegraf). `docs/grafana.md`
says what it needs, how to install it, and what becomes of the store's
statistics when Telegraf sums them up a second time.

### Database statistics

`/dbstats` answers the state of the RocksDB database in JSON: where its
memory goes, how big it is on disk, whether it keeps up with the writes,
and the limit of open files it runs under. Each number is an integer, in
bytes or a count, with its unit in its name. A number that RocksDB does
not give is `null`, never 0. Each part has a `text`, which says what its
numbers mean for an operator. A program reads the numbers: the texts may
change between versions. The client of haskoin-core reads it with
`GetDbStats` (a `DbStats`).

Read it in this order:

1. **Memory.** `total.memory-bytes` is what RocksDB uses outside the GHC
   heap: `total.memtable-bytes`, `total.table-reader-bytes` (the indexes
   and filters of the open table files) and `block-cache.usage-bytes`.
   The block cache fills up to `block-cache.capacity-bytes` and stays
   there. `families` says which column family holds what.
2. **Disk.** `sst-file-bytes` and `live-data-bytes` of each column family
   and of `total`: what is above the live data is data deleted or written
   over that compaction has not dropped yet. `files-per-level` counts the
   table files, level 0 first.
3. **Keeping up.** `total.pending-compaction-bytes`, `immutable-memtables`
   (more than one in a column family: flushes are behind),
   `running-compactions` and `running-flushes`, `write-stopped` and
   `delayed-write-rate-bytes-per-second` (0 when writes are not slowed
   down). The top `text` says whether anything needs attention.
4. **Limits.** `total.table-files` against `open-files-limit`, a number or
   `"unlimited"` (see [RocksDB](#rocksdb)).

A call reads some fifteen properties of each column family, and eight of
the whole database. All but two answer at once from what RocksDB keeps up
to date; the table readers and the live data walk the list of the table
files in memory, with no read of a file: about 0.3 microseconds a file,
0.9 ms for a column family of 3,000 files. The endpoint is cheap enough
to poll. It leaves out RocksDB's own report (`rocksdb.stats`),
which is text with tables and histograms whose format changes with
RocksDB. Before 3.0.0, `/dbstats` was that report in text.

A store of Bitcoin answers this, with two of its column families shown.
The texts are each on one line, as JSON has no way to continue a string:

```json
{
  "text": "The database keeps up with the writes of the store. Writes go through at full speed. Compaction has 1.1 GiB to rewrite. Running now: 1 compaction and 0 flushes.",
  "families": [
    {
      "name": "tx",
      "memtable-bytes": 67108864,
      "table-reader-bytes": 5100000000,
      "immutable-memtables": 0,
      "pending-compaction-bytes": 0,
      "live-data-bytes": 540000000000,
      "sst-file-bytes": 552000000000,
      "files-per-level": [1, 5, 52, 512, 7630],
      "estimated-keys": 1180000000,
      "text": "Column family tx: memtables 64.0 MiB, table readers (indexes and filters) 4.7 GiB. On disk, 514.0 GiB of table files in 8,200 files (1, 5, 52, 512, 7,630 by level), live data 502.9 GiB. About 1,180,000,000 keys. Nothing to compact. No full memtable waits to be flushed."
    },
    {
      "name": "addr-tx",
      "memtable-bytes": 33554432,
      "table-reader-bytes": 2400000000,
      "immutable-memtables": 1,
      "pending-compaction-bytes": 1200000000,
      "live-data-bytes": 300000000000,
      "sst-file-bytes": 310000000000,
      "files-per-level": [3, 6, 48, 470, 4100],
      "estimated-keys": 2900000000,
      "text": "Column family addr-tx: memtables 32.0 MiB, table readers (indexes and filters) 2.2 GiB. On disk, 288.7 GiB of table files in 4,627 files (3, 6, 48, 470, 4,100 by level), live data 279.3 GiB. About 2,900,000,000 keys. 1.1 GiB to compact. 1 full memtable waits to be flushed."
    }
  ],
  "total": {
    "memtable-bytes": 100663296,
    "table-reader-bytes": 7500000000,
    "immutable-memtables": 1,
    "pending-compaction-bytes": 1200000000,
    "live-data-bytes": 840000000000,
    "sst-file-bytes": 862000000000,
    "table-files": 12827,
    "estimated-keys": 4080000000,
    "memory-bytes": 8671663296,
    "text": "Memory of RocksDB outside the GHC heap: 8.0 GiB, of which memtables 96.0 MiB, table readers 6.9 GiB and block cache 1,021.3 MiB. Table files: 802.8 GiB, live data 782.3 GiB. 12,827 table files, with no limit of open files: all stay open."
  },
  "block-cache": {
    "capacity-bytes": 1073741824,
    "usage-bytes": 1071000000,
    "pinned-bytes": 2097152,
    "text": "Block cache: used 1,021.3 MiB of 1.0 GiB (99.7%), pinned by reads in progress 2.0 MiB."
  },
  "running-compactions": 1,
  "running-flushes": 0,
  "write-stopped": false,
  "delayed-write-rate-bytes-per-second": 0,
  "background-errors": 0,
  "open-files-limit": "unlimited"
}
```

### Memory

The resident memory of the store is its GHC heap plus RocksDB.

- **RocksDB:** the block cache and memtables fill up to `--block-cache-mb`
  and `--write-buffer-mb`, then stay there. The indexes and filters of the
  open table files come on top, about 0.9% of the database (see
  [RocksDB](#rocksdb)). `/dbstats` gives the three and their sum
  (`total.memory-bytes`, [Database statistics](#database-statistics)).
- **The heap** gives memory back to the system as soon as it no longer
  needs it. The executable is built with
  `--disable-delayed-os-memory-return` for that. Without the flag, Linux
  keeps counting returned memory as resident until it needs it, and the
  heap looks as if it never shrinks after a peak.
- **The heap collects less often**, with 64 MiB of new objects for each
  core between collections (`-A64m`), where GHC's default is 4. Every
  collection stops every thread. Measured under load on a store of mainnet
  and one of testnet, collections fell from 50 to 110 a second to 2 to 4,
  the time that the stores spent stopped fell by half (11% to 6%, and 24%
  to 14%), and the testnet store answered 19% more requests.
- **The price** is about 60 MiB more memory for each core, and pauses of
  about 30 ms where they were 2 to 4 ms. To change it, set for example
  `GHCRTS=-A16m` in the environment of the store.
- **The collector is GHC's default**, which the executable does not
  choose: in GHC 9.12 it copies. Version 1.15.1 chose the non-moving
  collector; in the same measurements it gained nothing, and with `-A64m`
  the copying one did a little better. `GHCRTS=--nonmoving-gc` selects it.
- If you build the store some other way, pass
  `+RTS -A64m --disable-delayed-os-memory-return -RTS` yourself.
- **The watch of the node's files** holds the blocks and the undo records
  that the node wrote after the settled block and that the store has not
  taken in, and nothing below it (`docs/shared-files.md`). Its first walk
  reads the settled block's file from its first byte, which on a chain of
  small blocks is hundreds of thousands of records: 95 MB at the start
  for 301,000 records, given back at the next major collection.
- **`rts.live_bytes`** is the live heap after the major collections of
  the second, and `rts.heap_bytes` what the heap holds from the system.
- **A quiet store collects as an idle program.** GHC collects the whole
  heap of a program that has had nothing to run for 0.3 s (`-I`), and
  gives back what that frees. Nothing in the store wakes more often
  than that while it has no request to answer: the web server's probes
  and its controller run only while long requests do, and the `Date` of
  the responses is made by the responses. So the garbage of the start,
  such as that of the first walk of the node's files, goes at the first
  quiet moment. Until 2026-12-05 the probes woke four times a second and
  the store never collected so: on a regtest chain of 301,000 blocks a
  store stayed at 638 MB resident for a live heap of 5 MB, and is now
  at 357 MB ten minutes after its start (349 MB with `--noweb`, 372 MB
  before). What remains is mostly the space for new objects (`-A64m`
  for each core, above) and RocksDB.
- **What still wakes an idle store.** Each wake that follows 0.3 s of
  quiet runs that collection again, on every core, and that is most of
  what an idle store costs: one on regtest, on 24 cores, switched
  threads about 185 times a second, against 280 while the read of the
  fleet's events still came back every second (71 times with
  `+RTS -I0`, which turns the idle collection off). What wakes it: the
  member's turn every two seconds and the renewal of the lease of the
  mirror, which keep its place in the fleet; the ping of Redis, and the
  poll of RocksDB's stalls, every five seconds. Nothing else wakes on a
  clock: the read of the fleet's events waits in Redis until there is
  one, and the indexer of xpubs, the health check, the link to the node
  and the gauges wait for their events. `docs/concurrency.md` ("What
  still waits on a clock") lists every wait on a clock, and why.
- **A Redis that is gone ends what waits in it.** The read of the
  fleet's events and the subscriber of Redis's announcements wait without
  end. A Redis that dies closes their connection; one whose machine or
  network vanished is found by TCP keepalive, which hedis turns on, at
  the system's timing: on Linux `net.ipv4.tcp_keepalive_time`,
  `tcp_keepalive_intvl` and `tcp_keepalive_probes`, two hours of silence
  and then nine probes 75 seconds apart unless you set them shorter. The
  store has no time of its own for it.
- **A store that is never idle** for 0.3 s collects its old generation
  only when that has doubled since the last collection. The garbage of
  its start may then stay until its requests make enough new objects;
  a store that busy needs the memory anyway.

### Logs

Logs go to standard error, one line per message, tagged with the component,
such as `[Info#Follower] Best block: ...`.

| Level | What it is for |
| --- | --- |
| Error | Something wrong with the store or its database. Alert on these |
| Warn | Something unusual that the store dealt with: the link to the node down, Redis or the price service not answering, a block taken back, the shared mempool of a fleet started again |
| Info | Milestones: start-up, the link to the node up, each new best block |
| Debug | Everything else, with `--debug`: each transaction, each request |

What the log says about the server itself, without `--debug`:

- **Health.** One line when `/health` changes: `No longer healthy: 5 blocks
  behind the headers` as a warning, and `Healthy again`. A store that is
  still syncing says `Not healthy yet` once, which is not a warning.
- **Slow requests.** A warning for a request that took `--slow-request`
  seconds or more to answer, with the request and how long it took, until
  the last byte was sent. A client or proxy that reads slowly can make a
  request slow too. A response cut short ends in `, cut short`. The stream
  of events is left out.
- **Every request**, with `--access-log`, which is off by default:
  `203.0.113.7 GET /block/best HTTP/1.1: 200 OK, 0.4 ms`. A public
  server usually has a proxy in front that keeps this log better. The
  address is the first of `X-Forwarded-For` when a proxy sent one, and
  `unix` for a client on a [Unix socket](#unix-sockets) without one.

An outage of Redis is one warning when it starts, `Could not … Going on
without`, and one line when it is over, `Can … again`. The attempts in
between are logged for debugging.

Nothing that a client does is an error. A transaction that the node
refuses, a request with a bad parameter or for something unknown, and a
client that hangs up are all ordinary on a public server: the first is
logged as information, the others for debugging.

## Using it from Haskell

Query a running server with the client of haskoin-core
(`Haskoin.Store.WebClient`):

```haskell
{-# LANGUAGE OverloadedStrings #-}

import Data.Default (def)
import Haskoin (btc, textToAddr)
import Haskoin.Store.WebClient

main :: IO ()
main = do
  let cfg = def {net = btc} -- https://api.haskoin.com/btc/...
      Just addr = textToAddr btc "bc1q…"
  r <- apiCall cfg (GetAddrBalance addr)
  print r
```

`apiCall` answers `Right` the result or `Left` an error. `apiEvents`
listens to `/events`, and `apiEventsAfter` takes up from an event.

The tokens of Bitcoin Cash, by address and by category:

```haskell
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

import Data.Default (def)
import Haskoin (bch, hexToTxHash, textToAddr)
import Haskoin.Store.Data (SerialList (..), TokenBalance (..))
import Haskoin.Store.WebClient

main :: IO ()
main = do
  let cfg = def {net = bch}
      Just addr = textToAddr bch "bitcoincash:qz…"
      Just category = hexToTxHash "084c…93ae"
  -- the fungible tokens of each category that the address holds now
  Right (SerialList balances) <- apiCall cfg (GetAddrTokens addr)
  mapM_ (\b -> print (b.category, b.confirmedTokens + b.unconfirmedTokens)) balances
  -- the first page of the holders of a category
  Right (SerialList holders) <- apiCall cfg (GetTokenHolders category Nothing (OffsetParam 0))
  print (length holders)
```

The client appends the network name to `host`, as in the layout of
api.haskoin.com. To reach your own server, put it behind a proxy that maps
`/btc/` (or the name of your network) to it.

Or embed the indexer in your own program with `haskoin-store`:

- `withStore` starts the link to the node, the follower, the mirror of
  the mempool and the cache from a `StoreConfig`, whose `followRpc` and
  `followZmq` name the node. Its `clocks` are the timings that no option of the command
  line names: give it `defaultClocks`, those of the program, unless the
  store runs against a node of a test that holds a few transactions.
- The functions of `Haskoin.Store.Database.Query` query the chain in its
  database in `IO`, such as `getBalance store.db addr`, and `chainRead`
  gives them as a `StoreRead`.
- The token queries of a `StoreRead` (`getAddressTokens`,
  `getTokenHolders`, `getTokenTxs` and `getTokenUnspents`) answer for the
  tokens of Bitcoin Cash.
- Subscribe to `Store.pub` to receive `StoreEvent`s.

Every module has Haddock documentation; build it with `stack haddock`.

## Packages

Haskoin Store is two Haskell packages, each in its own repository:

- **`haskoin-store`**, this repository: the indexer, the web server and the
  executables.
- **[`haskoin-core`](https://github.com/jprupp/haskoin-core)**: the types
  of Bitcoin, the data types of the API with their JSON
  (`Haskoin.Store.Data`), the client of the API
  (`Haskoin.Store.WebClient`), and the clients of a node's JSON-RPC and
  ZeroMQ (`Haskoin.Bitcoind.Rpc`, `Haskoin.Bitcoind.Zmq`). Use it to talk
  to a Haskoin Store server from Haskell: it has no database. From its
  version 4.0.0 it holds the types and the client of the API, with the
  same module names, which were a package of their own before.

A change to the wire format is made in haskoin-core, released, and then
picked up here. haskoin-core also holds every endpoint of the API as a
value of [warpy](https://github.com/jprupp/warpy) (`Haskoin.Store.Api`):
its path, its parameters, its body, its answer and their documentation.
The client renders its requests from those values, the server of this
package makes its routes of them with
[warpy-server](https://github.com/jprupp/warpy-server), and the API
reference is generated from them, so the three cannot disagree.

## Development

```sh
stack build --test --no-run-tests
stack test
haskell-format                 # ormolu, the code style used here (jprupp/tools)
scripts/bench-web.sh           # load-test the API with wrk, on a made-up chain
stack bench haskoin-store:bench:haskoin-store-bench \
  --ba 'import +RTS -N4 -A64m' # time the import of full blocks
scripts/heap-profile-summary.py FILE.hp  # what grew in a heap profile
check-stack-paths              # what CI checks: no local paths in stack.yaml
scripts/install-system-libraries.sh  # the C libraries, on Ubuntu or Debian
haskell-release --dry-run      # build and check a release, upload nothing
```

`haskell-format`, `check-stack-paths`, `haskell-release` and `haskell-dev`
are scripts of [jprupp/tools](https://github.com/jprupp/tools), shared by the
Haskell packages of this family. Clone that repository once and put its
folder on your `PATH`, for example in `~/.bashrc`; a terminal opened before
the change needs `source ~/.bashrc`.

```sh
git clone https://github.com/jprupp/tools.git ~/Source/tools
echo 'export PATH="$HOME/Source/tools:$PATH"' >> ~/.bashrc
```

The Stack commands build the store as it is released, with optimisation,
which takes minutes. For the time between two commits there is a faster
loop, `haskell-dev`. Run it from the top folder of haskoin-store:

```sh
haskell-dev test                     # build, then run all the tests
haskell-dev test Fleet.Redis         # the specs with Fleet.Redis in their module name
haskell-dev test Fleet.Redis Web     # the specs of several modules
haskell-dev test --match "/Haskoin.Store.Integration/Regtest Bitcoin Core/"
                                     # one path, in one process
haskell-dev test --seed 12345        # run a failure again
haskell-dev test --jobs 4            # fewer processes, to save memory
haskell-dev test --release           # the same tests on the build that is released
haskell-dev build                    # build without optimisation
haskell-dev docs                     # build the documentation and check its comments
```

`test` builds first, so a separate `build` is not needed. A run of all the
tests takes minutes: most of them drive nodes and a Valkey in containers.
`haskell-dev.toml` sets the count of test processes (`test-jobs`, 20, the
count measured fastest on a machine of 12 cores, and never more than a
machine has processors; `--jobs` overrides it), and names the slow spec
modules, whose groups are shared out between the processes:

- `Haskoin.Store.Integration` (`test/Haskoin/Store/IntegrationSpec.hs`),
  whose environments then run at the same time, each with its own node,
  Valkey and store in Podman;
- `Haskoin.Store.Mempool`, `Haskoin.Store.MirrorNode` and
  `Haskoin.Store.NodeAxioms`: the mirror of the mempool against Bitcoin
  Core and Bitcoin Cash Node, and what it assumes of them, a pod for
  each test;
- `Haskoin.Store.PoolKept`: the pool kept across a loss of Redis;
- `Haskoin.Store.EndToEnd`: a store against each node, end to end;
- `Haskoin.Store.Node.WatchNode` and `Haskoin.Store.SharedNode`: the
  watch of a node's files and a store that reads them, a node killed and
  started again in some;
- `Haskoin.Store.Fleet.Decide`, `Haskoin.Store.Fleet.XPubDecide`,
  `Haskoin.Store.Fleet.Redis` and `Haskoin.Store.Fleet.Leaving`: the
  decisions of the pool and of the cache, in the model of Redis and
  against a Redis, and the checker of the pool after a move.

The tests name no address or port of the machine. The nodes, Valkey, and
openssl and curl for the test of HTTPS, run in containers of
[podman-test](https://github.com/jprupp/podman-test), reached through Unix
sockets of their pods; the web servers of the store listen on Unix sockets
of their own, which the tests and the client of haskoin-core reach.
Nothing in the tests uses a Bitcoin Core or a Bitcoin Cash Node of the
machine.

When a test fails, the output gives the seed: run the
test again alone with `--seed` and `--match` on its path, which prints the
usual output of hspec.

The integration tests, and those of the fleet, need rootless Podman (see
below); without it they are pending, and the others run. Now and then a test
fails with `InsecureConnectionDenied`, an exception of the HTTP client, and
passes when run again with the same seed: its cause is not known yet, so run
such a failure again before taking it for a fault of a change.

Do not mix the two kinds of build in one folder. When no source has changed,
Stack does not see that the flags have, and keeps the objects of the other
build: a plain `stack build` or `stack test` right after `haskell-dev build`
uses code without optimisation. Only what runs from this folder uses it, such
as the tests and `stack exec haskoin-store`: a package that depends on
haskoin-store builds its own copy. After the next change to a source,
everything compiles again. `stack bench` configures the package again and
compiles it with optimisation. Never time the store with `haskell-dev`: the
benchmarks run with `stack bench`.

A release is made with `haskell-release`, once the version in
`package.yaml` is bumped, its CHANGELOG entry written and the commit pushed.
It builds and tests the package, builds the source and documentation
archives, and only if all of that works tags the commit, pushes the tag and
uploads both archives to Hackage. It uploads the documentation itself,
because `stack upload --documentation` fails here: the internal library
`integration` gets a documentation file named `haskoin-store:integration.txt`,
and Hackage refuses a colon in a file name. The script leaves the
documentation of the internal libraries out, as they are only for the tests.

`stack.yaml` must pin released versions, or git commits, of every
dependency. Pointing
`extra-deps` at a sibling checkout such as `../haskoin-core` is fine for
local testing, but CI rejects it.

The tests use [hspec](https://hspec.github.io/). The unit tests need no network
access. The integration tests (`Haskoin.Store.IntegrationSpec`) run regtest
chains of Bitcoin Core and Bitcoin Cash Node, and Valkey, in
[Podman](https://podman.io/) containers, and check the store against them: the
exact gap, spends and change, mempool order, multiaddr counts, reorganisations,
and that the cache answers exactly like the database on every xpub endpoint.

- The containers run through
  [podman-test](https://github.com/jprupp/podman-test), in a pod for each
  environment. The store reaches Valkey, the RPC of the node and its
  ZeroMQ messages through Unix sockets of the pod (`--redis-url unix:PATH`,
  `--node-rpc-socket`, and the node's socket of ZeroMQ given to the store
  as the library takes it, `FollowNode`), so the pod has no network, and
  environments that run at once never meet. The tests of the start
  (`Haskoin.Store.StartSpec`) run the store's own containers, and a node
  of the user's in a container whose files and sockets are at the same
  paths inside as outside, with its RPC on a free port of `127.0.0.1`.
- They are skipped if Podman cannot run containers, or if
  `PODMAN_TEST_SKIP` is set.
- The first run builds the image `localhost/haskoin-store-test`, which needs
  network access: Ubuntu 26.04 pinned by digest, Valkey from a fixed snapshot of
  the Ubuntu archive, and the release tarballs of both nodes, checked against
  SHA-256 hashes pinned in `integration/Haskoin/Store/Integration/Image.hs`. No
  third-party image is used.
- Pods are removed when the tests end, and those of a run that was killed
  by the next run. Data lives in tmpfs mounts and under `/dev/shm`, and every
  container has a memory limit.
- Set `HASKOIN_TEST_LOG=1` to print the log of the store under test.

The test suite runs with at most four cores and a 4 GiB heap, so that a
runaway test fails instead of exhausting the machine.

`package.yaml` is the source of the package description. Change it rather
than `haskoin-store.cabal`, which
[hpack](https://github.com/sol/hpack) generates.

### Looking for a leak

Run the server with a heap profile by type, which needs no profiling build,
for example `haskoin-store ... +RTS -hT -i10 -po/tmp/heap`, and summarise it
with `scripts/heap-profile-summary.py /tmp/heap.hp`: the live heap over time,
and the types of closure that grew most.

### Measurements for importing blocks

`haskoin-store-bench import [OUTPUTS [TXS [BLOCKS [CACHE_MIB [DIR]]]]]`
(`bench/Import.hs`) times the import of full blocks, in stages with the
reads made ahead, and with every read made when the rules come to it.

1. It builds a regtest database with a million unspent outputs at half a
   million addresses, closes it so that RocksDB writes it to table files,
   and copies it.
2. It imports the same blocks of 3,500 transactions into each copy, five
   of each of two kinds:
   - with inputs that spend outputs spread over the set;
   - with chains of transactions in the block, so that three inputs in
     four spend an output of the same block, as on Bitcoin mainnet today.
3. It prints milliseconds a block for each stage, and the number of keys
   and bytes of the batch of a block.

Give it the cores of the machine you care about with `+RTS -N4`, and the
allocation area of the store with `-A64m`.

`haskoin-store-bench rawblock [TXS [READS [DIR]]]` (`bench/RawBlock.hs`)
imports a full block with the block files and without them, and times
the raw block of `/block/:hash/raw` from the files and from the database
(`docs/block-files.md`).

`haskoin-store-bench settled-reads bootstrap NODE STORE MARGIN` and
`haskoin-store-bench settled-reads measure STORE ROUNDS`
(`bench/SettledReads.hs`) bootstrap a store from the block files that
`bootstrap-chain` writes, and time the reads of a request below the fold
height, with their read calls and their questions to the pool: the
searches by time, transactions by id, balances, unspent outputs and
short ids (`docs/settled-api.md`).

`haskoin-store-bench merge [KEYS [READS [CACHE_MIB [DIR]]]]`
(`bench/Merge.hs`) times what the merge records of blocks cost the readers
of the database: the balance of an address, the spender of an output and
the spenders of a transaction, for keys with no merge record, one, three
and six, each in a table file of its own, and then the same keys once
compacted.

### Measurements of the cache of xpubs

`haskoin-store-bench xpub-page [ROUNDS [SIZES]]` (`bench/XPubPage.hs`)
starts a Valkey in Podman, writes into it the entries of keys of 100,
1,000 and 5,000 used addresses as the indexer does, and reads them as a
request does: the balances alone, what a page reads first alone, and pages
of 100 transactions and of 100 unspent outputs at offset 0 and at the last
page. It does this with the pool empty, and again after a payment in the
pool to the key. It prints the median time of each read, the bytes that
Redis sent for it and the commands that Redis ran, with the time of the
scripts in Redis (`INFO commandstats`). Build it as the release build
(`stack build --bench --no-run-benchmarks`).

On a desktop of 2026, for the key of 5,000 used addresses, the balances
take 26 to 32 ms and 541 KB, of which the script runs for 6 ms in Redis
(11 ms with a payment in the pool). A page of transactions takes about
5 ms and 7 KB, nearly all of it the script, and a page of unspent outputs
at the last page about 10 ms, because the script skips the offset one
output at a time to leave out those that the pool spends.

### Measurements of the web server

`scripts/bench-web.sh [BLOCKS] [DURATION] [CONNECTIONS]` runs the load-test
server of `bench/Main.hs` and measures each of a list of endpoints with
`wrk`: requests a second, latency and the server's processor time per
request. The server makes up a regtest chain of BLOCKS blocks (1,000), each
with ten transactions that pay an extended public key and a "hot" address,
and imports it into a fresh database itself, with the import that a store
runs for the blocks of its node (`Haskoin.Store.Logic.importBlock`): no node
would take a made-up chain. It then serves the chain with the store's own
web server and readers, with no node behind them, and a Redis for its fleet
(`REDIS_URL`). The script's header says what it needs and how to read the
numbers.

### Measurements for moving the fleet tip

`haskoin-store-bench decide [TXS [POOL [INPUTS [OUTPUTS [RIVALS [WATCHED]]]]]]`
(`bench/Decide.hs`) times what the move of the fleet tip over a block
costs to decide, without Redis: transactions that are offered wait for as
long as a move takes (`docs/concurrency.md`, "The floor"). It fills the
pure model of Redis with a pool of 20,000 transactions and decides the
move over a block of 4,000 of them, some in chains, as on Bitcoin. It
prints the time of each pass over
the decision, its answers and writes, the time for each of those in a
pass, which is the number to compare between two builds, and what was
allocated. Run it with `+RTS -T -A64m`: `-T` for the last, and `-A64m`
because a store runs with it. Without it the collector runs three
hundred times in a move, and each time goes over the model of Redis,
which a store does not have in its memory: the move then takes nearly
three times as long, and most of what is timed is the collector. With
RIVALS, the block
is also in conflict with so many transactions of the pool, which leave
with what spends from them. With WATCHED, so many transactions in a
hundred have their addresses watched by a cached extended public key.

It times the move twice: taking everything out of the pool in one step,
as a move that undoes a block does, and marking what leaves, as every
other move does, with the taking out that follows, two hundred
transactions at a time (`docs/fleet-mempool.md`, "The tip first").

On a desktop of 2026 the move over 4,000 transactions of three inputs and
three outputs is decided in about 0.8 seconds: four passes, one of which
goes through the whole block and takes 0.66 seconds of them, for 94,000
answers and 205,000 writes, which is about two microseconds for each in
that pass. It took four times as long in
eight passes, five of them through the block, before the move named its
questions ahead and while the pool worked out which transactions could
be replaced by fee (`docs/concurrency.md`, "The floor").

Marking the same 4,000 transactions is decided in 0.12 seconds, with
20,000 answers and 8,000 writes, and the taking out that follows takes
0.8 seconds in twenty steps of 45 milliseconds at most. With a cached
key at every address, the move in one step takes 2.7 seconds, the
marking the same 0.12, and the taking out 1.3 seconds in steps of 65
milliseconds, one of 0.2 seconds in three runs: what a block costs the
tip no longer grows with the keys that a server has cached.

### Contributing

Pull requests are welcome.

- Format the code with `haskell-format` (Ormolu, from jprupp/tools), and keep every line of
  code shorter than 120 columns.
- Put scripts in files of their own rather than embedding them: Lua for
  Redis under `src/Haskoin/Store/Fleet/lua/` or `src/Haskoin/Store/XPub/lua/`,
  shell under `scripts/`, called from CI rather than written into the
  workflow.
- Catch any error with `catchAny`, `handleAny` or `tryAny` of
  `Haskoin.Store.Exception`, and clean up with its `bracket`, `finally` and
  `onException`, not with those of `Control.Exception`. A request that
  times out and a loop that is cancelled are stopped by an exception: a
  handler for `SomeException` would take it for an error and go on, and a
  cleanup of `Control.Exception` can be cut short, with a snapshot not
  released or a gauge left too high. The module says more.
- Add tests for the behaviour you change.
- Describe the change under a new version in `CHANGELOG.md`, which follows
  [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).
- A change of the API is a change of its endpoint values in haskoin-core
  (`Haskoin.Store.Api`), which carry its documentation too; the store
  serves what they say.

## Related projects

- [haskoin-core](https://github.com/jprupp/haskoin-core) has the Bitcoin data
  types and protocol.
- [nqe](https://github.com/jprupp/nqe),
  [rocksdb-haskell-jprupp](https://github.com/jprupp/rocksdb-haskell),
  [rocksdb-query](https://github.com/jprupp/rocksdb-query) and
  [statsd-rupp](https://github.com/jprupp/statsd-rupp) provide concurrency,
  storage and metrics.

## License

Haskoin Store is released under the [MIT License](LICENSE).
