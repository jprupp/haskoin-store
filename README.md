# Haskoin Store

[![CI](https://github.com/jprupp/haskoin-store/actions/workflows/ci.yml/badge.svg)](https://github.com/jprupp/haskoin-store/actions/workflows/ci.yml)
[![Hackage haskoin-store](https://img.shields.io/hackage/v/haskoin-store.svg?label=haskoin-store)](https://hackage.haskell.org/package/haskoin-store)
[![Hackage haskoin-core](https://img.shields.io/hackage/v/haskoin-core.svg?label=haskoin-core)](https://hackage.haskell.org/package/haskoin-core)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/jprupp/haskoin-store/blob/master/LICENSE)

A Bitcoin (BTC) and Bitcoin Cash (BCH) block chain indexer with a REST
API, written in Haskell. It follows a full node, Bitcoin Core for Bitcoin
or Bitcoin Cash Node for Bitcoin Cash, through the node's JSON-RPC and
its ZeroMQ messages. The node talks to the network and judges every block
and transaction; the store indexes what the node took, in flat files of
its own, and serves it.

Run it beside your node, with no argument, and it follows that node,
whatever chain it is: it finds the node where `bitcoin-cli` finds it, and
takes its network from what the node says it runs. It needs a node and a
Redis that run, and starts neither ([Quick start](#quick-start)).

- API reference: served by every server at `/`, with the file behind it at
  `/openapi.json` ([API](#api))
- [Library documentation](https://hackage.haskell.org/package/haskoin-store)
  and [client documentation](https://github.com/jprupp/haskoin-client)
  (`Haskoin.Store.Data` and `Haskoin.Store.Api.Client` of haskoin-client)
- [Changelog](https://github.com/jprupp/haskoin-store/blob/master/CHANGELOG.md)
- [Report a bug](https://github.com/jprupp/haskoin-store/issues)

## Contents

- [Why Haskoin Store](#why-haskoin-store)
- [Features](#features)
- [Installing](#installing)
- [Quick start](#quick-start)
- [Running](#running)
- [Running in a Podman pod](#running-in-a-podman-pod)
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

Haskoin Store is the indexer that gives them. It takes each block of the
node's best chain, keeps the shared mempool equal to the node's, keeps
indices by address, transaction and extended public key in a folder of flat
files (written by the library sediment), and
serves them over a REST API. The node talks to the peer-to-peer network and
checks every rule of the chain; the store does neither, so it has no rules
of its own to get wrong. It serves public Bitcoin and Bitcoin Cash APIs such
as api.haskoin.com. The principles of its design are in
[docs/architecture.md](docs/architecture.md#design-principles).

## Features

| Area            | What you get                                                                                |
| --------------- | ------------------------------------------------------------------------------------------- |
| Networks        | Bitcoin and Bitcoin Cash: mainnet, testnets and regtest                                     |
| Node            | Follows Bitcoin Core or Bitcoin Cash Node on the same machine over its JSON-RPC and ZeroMQ, and reads its block files in place ([The node](#the-node)) |
| Addresses       | Balances, transactions and unspent outputs (UTXO) of any address, alone or many at once      |
| Xpubs           | The same for extended public keys, with legacy, nested SegWit, native SegWit and Taproot addresses, from the fleet's cache in Redis |
| Tokens          | CashTokens on Bitcoin Cash: the tokens of every output, token balances of addresses, and the holders, transactions and UTXO of each category |
| Blocks and txs  | Lookup by hash, height or time; raw serialized forms; transactions of a block               |
| Mempool         | One pool in Redis shared by the fleet, the mirror of the node's mempool; double-spend proofs on BCH |
| Live events     | New blocks and transactions as a JSON stream or over a WebSocket                            |
| Compatibility   | Endpoints in the style of Blockchain.info under `/blockchain/`                               |
| Operations      | A Podman pod of the node, Valkey and the store, run by systemd ([Running in a Podman pod](#running-in-a-podman-pod)), a NixOS module ([Installing](#installing)); health check, StatsD metrics, limits on open files |

### What is not included

- No wallet: it never holds keys or signs anything.
- No checks of its own: the store makes no peer-to-peer connection, and
  checks no block and no transaction. The node does.
- No node and no Redis of its own: the store starts no program. The
  repository has the Quadlet files of a Podman pod of the node, Valkey and
  the store, which systemd runs ([Running in a Podman pod](#running-in-a-podman-pod)),
  and a NixOS module.
- No search by anything but a hash, an address or an extended public key;
  no indices on scripts without an address.

## Installing

Four ways: the installer, Nix, the NixOS module, and from source. The
installer, on an x86-64 machine, is one line that asks only which networks:

```sh
curl -fsSL https://raw.githubusercontent.com/jprupp/haskoin-store/master/scripts/install-pod | bash
```

It installs Podman if it is missing, then the node, Valkey and the store as
one Podman pod for each network. On Debian, Ubuntu and Fedora it installs
`.deb` or `.rpm` packages ([docs/packages.md](docs/packages.md)), which need
Podman 5.4; elsewhere, Fedora CoreOS and openSUSE MicroOS included, Podman's
Quadlet files, which need Podman 5.6. Nix and from source have a native
installer of their own, with no containers.
[docs/installing.md](docs/installing.md) has all four ways.

### Building and testing

```sh
haskell-dev test    # build, then run all the tests
haskell-dev docs    # build the documentation and check its comments
```

`haskell-dev` is a script of [jprupp/tools](https://github.com/jprupp/tools).
[docs/development.md](docs/development.md) has the set-up, the benchmarks and
how to contribute; [docs/testing.md](docs/testing.md) what each kind of test
proves.

## Quick start

Install it ([Installing](#installing)), then ask the store how it is:

```sh
curl -s 'http://localhost:3000/health' | jq
```

The node first downloads the chain, which takes hours or days, and the
store then builds its database from the node's files. Until then
`/health` answers 503 and says what the store is doing.
[Running in a Podman pod](#running-in-a-podman-pod) says where to look next;
the [tutorial](#tutorial-following-a-wallet) follows a wallet.

### Beside a node of yours

Build the program with Stack, or take `haskoin-store` from the Nix
flake of [jprupp/haskoin](https://github.com/jprupp/haskoin) ([docs/nix.md](docs/nix.md)). The node is yours to
procure ([docs/installing.md](docs/installing.md), "From source"). Then:

```sh
haskoin-store
curl -s 'http://localhost:3000/block/best' | jq
```

With no argument, the store finds what it needs on this machine:

- **The node:** one that runs where `bitcoin-cli` would find it
  (`~/.bitcoin/bitcoin.conf` and its cookie), on its own network: a Bitcoin
  Cash Node there gives a store of Bitcoin Cash. The log says which node it
  found. The node must publish its ZeroMQ messages; the store says which
  lines to add to its configuration when it does not ([The node](#the-node)).
- **Redis:** the one that answers on port 6379 of this machine. Valkey, its
  open-source fork, which most distributions ship as `valkey-server`, works
  the same.

The store starts neither. When no node runs there, or nothing answers on
port 6379, it stops at once with an error that says what it looked for and
what to set: `--node-rpc`, `--redis-url`. To follow a node of another layout,
give its RPC (`--node-rpc`), its blocks folder (`--node-blocks`) and its
network (`--net`) ([Configuration](#configuration)).

## Running

```sh
haskoin-store                                   # the node of this user
haskoin-store --net bch                         # Bitcoin Cash: that node, or an error
NODE_RPC=http://haskoin:CHANGE-ME@127.0.0.1:8332/ haskoin-store --node-blocks /srv/bitcoin/blocks
```

- **The node** is the one of `--node-rpc` (give it as `NODE_RPC` to keep its
  password out of the list of processes), else the node of this user, found
  as `bitcoin-cli` finds it; with neither, the store stops and says so.
  It must run on this machine, or have its `blocks` folder mounted here
  ([docs/fleet.md](docs/fleet.md)). Anything else that answers is an error
  that names the way out. The order and the errors are in
  [docs/architecture.md](docs/architecture.md#starting-up).
- **The network** is the one that the node says it runs, unless `--net` names
  one: a node of another network is then an error.
- **The data** goes in a folder named after the network inside `--dir`: the
  database in `db`, the files of a bootstrap in `bootstrap`. Two stores on
  one network's folder are refused. The node's block files are read where
  they are ([docs/shared-files.md](docs/shared-files.md)).
- **Redis:** that of `--redis-url`, else the one on port 6379; anything else
  there is an error ([Configuration](#configuration)).
- **An empty database** is built by the bootstrap from the node's block files,
  then the store follows the node. A store that was run before 4.0.0
  has a RocksDB folder that the new store does not convert: it stops
  with exit status 78 and changes nothing, unless it runs with
  `--replace-old-database` (`REPLACE_OLD_DATABASE=true`), which deletes that
  folder and builds the new one from the node's files ([CHANGELOG](CHANGELOG.md)).
  The same holds for any `db` folder that the store did not write and that has
  no manifest: it is never deleted without the setting. A database that the
  store can never open as it is (a manifest of a later release or unreadable)
  also stops it with 78, and an operator must act; exit status 1 is for what
  can pass by itself, such as a lock held or a drive that is not there.
  A reorganisation deeper than 100 blocks also means a build from nothing: the
  store writes a marker, stops with exit status 75, and builds again at its next
  start ([docs/bootstrap.md](docs/bootstrap.md)). The node must be out of its initial block
  download and keep an index of coin statistics (`-coinstatsindex=1`); the
  store waits for both. Meanwhile `/health` and every other route answer 503.
  The disk, memory and time that it needs are in
  [docs/bootstrap.md](docs/bootstrap.md#what-it-needs).

For a big public deployment, also set `MALLOC_ARENA_MAX=2` to keep glibc
from fragmenting the memory of the store.

### The node

Bitcoin Core for a store of Bitcoin, Bitcoin Cash Node for a store of Bitcoin
Cash, on the network of `--net`. At each connection the store checks the
node's first block, its user agent and that it is not pruned, and stops
following a node that fails, saying why in the check `node` of `/health`.
The node needs no `-txindex`.

**ZeroMQ.** The store asks the node where it publishes (`getzmqnotifications`)
and needs `hashblock` and `sequence` of Bitcoin Core, `hashblock` and
`hashtx` of Bitcoin Cash Node (`hashds` is wanted there, not needed). A
node that publishes a required topic nowhere is refused at the store's start,
with the lines to add to its configuration file. For Bitcoin Core:

```ini
zmqpubhashblock=tcp://127.0.0.1:28332
zmqpubsequence=tcp://127.0.0.1:28332
```

[docs/node.md](docs/node.md) has the topics, the Unix sockets, and what
makes the store ask the node.

#### The node's RPC methods

These are all the methods that the store calls, in the form of the node's
`rpcwhitelist` (the user's name is yours to choose). The node needs each option on
one line, so each command below prints it that way: add its output to the node's
configuration. Once a node has a whitelist, any other user, the cookie's too, may call
nothing unless the node also has `-rpcwhitelistdefault=0`.

```sh
# Bitcoin Core
paste -sd, <<'EOF' | sed 's/^/rpcwhitelist=haskoin-store:/'
getbestblockhash
getblockchaininfo
getblockhash
getblockheader
getchainstates
getindexinfo
getmempoolentry
getnetworkinfo
getrawmempool
getrawtransaction
getrpcinfo
gettxoutsetinfo
getzmqnotifications
sendrawtransaction
EOF
```

```sh
# Bitcoin Cash Node
paste -sd, <<'EOF' | sed 's/^/rpcwhitelist=haskoin-store:/'
getbestblockhash
getblockchaininfo
getblockhash
getblockheader
getdsprooflist
getindexinfo
getmempoolentry
getnetworkinfo
getrawmempool
getrawtransaction
getrpcinfo
gettxoutsetinfo
getzmqnotifications
sendrawtransaction
EOF
```

A node that refuses a method answers HTTP 403 with no body. The store logs
the methods that it called, `rpc` of the check `node` of `/health` turns
false, and the call is tried again every second.

**Coin statistics.** The bootstrap of an empty database needs
`-coinstatsindex=1` on the node ([docs/bootstrap.md](docs/bootstrap.md)).

**The permissions of the node's files.** The store reads the node's `blocks`
folder in place and never writes there. Bitcoin Core makes its files readable
by its own user only (umask 0077, no option to change it): run the store as
the node's user, or give the store's user POSIX ACL entries. Bitcoin Cash
Node does the same unless it is started with `-sysperms`. A store that
cannot read the files does not start, and says what to do; the commands are
in [docs/shared-files.md](docs/shared-files.md).

## Running in a Podman pod

The way this repository recommends is a **pod**: the node, Valkey and the
store as three containers that Podman runs together and systemd starts at
boot, one pod for each network, from Quadlet files that the one-line
install script sets up ([Installing](#installing)), for yourself
(rootless Podman) or for the whole machine. The Bitcoin pod serves the API
on port 3000, Bitcoin Cash on 3001. [docs/pod.md](docs/pod.md) has the
ports, logs, data, updates, Unix sockets and the node's RPC;
[docs/fleet.md](docs/fleet.md) gives several stores one Valkey.

## Tutorial: following a wallet

What a wallet back end typically does with the API, on a store that runs on
`localhost:3000`.

```sh
curl -s -o /dev/null -w '%{http_code}\n' localhost:3000/health   # 200: caught up; 503: still syncing
```

Most wallets are an extended public key. Ask for its summary, and say which
kind of addresses it derives (`legacy`, the default; `compat` for nested
SegWit; `segwit`; `taproot`):

```sh
curl -s 'localhost:3000/xpub/xpub6C...?derive=segwit' | jq
```

The answer has the confirmed and unconfirmed balances and the index of the
last used receiving and change address. If `derive` is wrong, a wallet with
transactions of another kind gets a 400 that names the right one, not an
empty answer that looks like a zero balance. On Bitcoin Cash `derive` does
nothing.

```sh
curl 'localhost:3000/xpub/xpub6C.../transactions?derive=segwit&limit=50'
curl 'localhost:3000/xpub/xpub6C.../transactions?derive=segwit&limit=50&offset=1&height=<last txid>'
curl 'localhost:3000/xpub/xpub6C.../unspent?derive=segwit'
```

Transactions come newest first, unconfirmed ones on top. For the next page,
start from the last transaction you received instead of an offset: it stays
fast however deep you go. Each unspent output comes with its derivation path.

```sh
curl -X POST --data-binary @tx.hex localhost:3000/transactions   # the signed transaction in hex
curl -N localhost:3000/events                                    # new blocks and mempool changes
```

The store gives the posted transaction to its node and answers 202 with its
id once the node took it, or 400 with the node's reason; posting it again is
safe ([docs/publishing.md](docs/publishing.md)). With `?protect=true` it
refuses, before the node sees it, a transaction that would leave a coin on
an address whose key is already shown (400 `key-exposure`). `/events` keeps a stream
open, so a wallet refreshes when something happens instead of polling; after
a lost connection, `?after=HASH` takes up from the last event heard. The same
path over a WebSocket lets a client watch addresses or an xpub. The API
reference (`/` of a server, [API](#api)) has every parameter and message.

## Configuration

Every option has a flag and an environment variable that sets its default,
which is handy in containers. `haskoin-store --help` shows the current values.
The common ones:

| Option | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `-n`, `--net` | `NET` | the node's | Network: `btc`, `bch`, a test network or regtest |
| `-d`, `--dir` | `DIR` | `~/.haskoin-store` | Data directory |
| `--node-rpc` | `NODE_RPC` | the user's node | JSON-RPC URL of the node to follow |
| `--node-blocks` | `NODE_BLOCKS` | the node's own | The node's `blocks` folder, read in place |
| `--redis-url` | `REDIS_URL` | Redis on port 6379 | Redis of the fleet; every store needs one |
| `--host` / `--port` | `HOST` / `PORT` | `*` / `3000` | Address the API listens on |
| `--socket` | `SOCKET` | none | Listen on a Unix socket instead |
| `--statsd-host` | `STATSD_HOST` | none | Send metrics to this StatsD server |

All the options, what Redis needs (`maxmemory` and a `volatile-` policy) and what is fixed in
the code: [docs/configuration.md](docs/configuration.md).

## API

Every store describes its own API: `/` is the reference as a page that can try
requests, and `/openapi.json` the OpenAPI file behind it. Answers are JSON.
Lists are paged with `limit` and `offset`; a parameter that an endpoint does not
accept gives 400.

```sh
curl localhost:3000/address/bc1q…/balance
curl localhost:3000/xpub/xpub6C…/balances
curl localhost:3000/transaction/<txid>
curl -N localhost:3000/events              # stream of new blocks and txs
```

Limits, compression, long answers, HTTPS, Unix sockets and CashTokens are in
[docs/api.md](docs/api.md).

### Endpoints at a glance

| Area | Endpoints |
| --- | --- |
| Blocks | `/block/best`, `/block/latest`, `/block/:hash`, `/blocks`, `/block/height/:h`, `/block/heights`, `/block/time/:t`, `/block/mtp/:t`, each with a `/raw` variant where it makes sense |
| Transactions | `/transaction/:txid`, `/transactions`, `/transactions/block/:hash`, `/transaction/:txid/after/:height`, `POST /transactions`, `/raw` variants |
| Mempool | `/mempool`; on Bitcoin Cash `/dsproof` and `/dsproof/:id` (double-spend proofs, as `getdsprooflist` of the node shows them, [Redis: the fleet](docs/configuration.md#redis-the-fleet)) |
| Addresses | `/address/:addr/{transactions,transactions/full,balance,unspent}` and the multi-address forms `/address/{transactions,transactions/full,balances,unspent}?addresses=…` |
| Xpubs | `/xpub/:xpub`, `/xpub/:xpub/{transactions,transactions/full,balances,unspent}`; `derive=legacy\|compat\|segwit\|taproot` picks the address type (`normal`, the old name of `legacy`, still works) |
| Tokens | `/address/:addr/tokens`, `/token/:category/{holders,unspent,transactions}`; outputs, inputs and UTXO have a `token` field on Bitcoin Cash (`docs/cashtokens.md`) |
| Store | `/health` (503 when unhealthy), `/dbstats` |
| Events | `/events`, as JSON lines over HTTP or as a WebSocket; `after=` resumes, and a client can watch addresses or an xpub, or filter by a Bloom filter, which needs `functions`, `tweak` and `flags` too (refused with 400 otherwise) |
| Blockchain.info | `/blockchain/multiaddr`, `/blockchain/balance`, `/blockchain/rawaddr/:addr` (also at its aliases `/blockchain/address/:addr` and `/blockchain/xpub/:addr`, the paths of Blockchain.info's older JSON API), `/blockchain/unspent`, `/blockchain/rawtx/:txid`, `/blockchain/rawblock/:hash`, `/blockchain/block-height/:height`, `/blockchain/blocks/:milliseconds`, `/blockchain/latestblock`, `/blockchain/unconfirmed-transactions`, `/blockchain/export-history`, `/blockchain/q/…` |

Turn off the Blockchain.info endpoints with `--no-blockchain-info`. They
keep the API of Blockchain.info as it is, field for field. `connected`
in `info` of `/blockchain/multiaddr`, the count of the server's peers, is
always 0: the store has no peers, it follows its node. The xpub
endpoints are always on: they answer from the fleet's cache in Redis.
Unless asked for CashAddr with `cashaddr=true`, `/blockchain/balance`
keys the addresses of Bitcoin Cash in the legacy form of Base58, with the
prefixes of the network, on every network of Bitcoin Cash, its test
networks and regtest included. `/blockchain/multiaddr` does the same.
A number or a hash in a path is read exactly: decimal digits within the
range of what it names (64 bits for a time in milliseconds), and exactly 20
bytes for the hash160 of `/blockchain/q/hashtoaddress/:hash`. Anything else
is answered 404, as a parameter that does not parse. A height in
`/blockchain/block-height` and `/blockchain/rawblock` is decimal digits of
any length: above 4,294,967,295, the largest the store keeps, it is refused
with 400 (`height exceeded: 4294967296 > 4294967295`), never read as a
number; anything but digits is 404.

## How it works

An overview; [docs/architecture.md](docs/architecture.md) has the parts of a
store and how data flows between them, and [docs/README.md](docs/README.md)
lists the page of each mechanism.

```
            RPC, ZeroMQ
full node ─────────────► follower ──► sediment ──► web server ──► clients
    │                                                 ▲
    └──────────────────► mirror ──► Redis: tip, pool, cache ◄──► other stores
```

- The **follower** walks the node's best chain: when the node says over
  ZeroMQ that its chain moved, it asks the node's RPC where the chain is,
  takes back the blocks that the node left, and imports the blocks it lacks,
  each read from the node's files in place. It checks no rule of the chain
  ([docs/node.md](docs/node.md)).
- A **fleet** is the stores that share one Redis; a store alone is a fleet of
  one. Redis holds the fleet tip, the pool (the fleet's one mempool) and the
  cache of xpubs. One store, the **keeper**, writes the pool and moves the
  tip; if it stops, another takes over ([docs/one-fleet.md](docs/one-fleet.md)).
- The **mirror**, in the keeper, keeps the pool equal to its node's mempool
  ([docs/mempool-mirror.md](docs/mempool-mirror.md)).
- The **web server** answers each request from one state: the view of the database
  (the sediment folder and the newest blocks, which are held in memory)
  at the fleet tip, with the pool on top.

Each block is one step of the folder, and the folder names its files in one
manifest that is replaced in one rename, so a crash never leaves a
half-written block ([docs/block-import.md](docs/block-import.md)). A store with
an empty database builds it from the node's files by a bootstrap
([docs/bootstrap.md](docs/bootstrap.md)). No release converts a database of
another version: the store refuses it, or with `--replace-old-database` builds
a new one ([docs/block-files.md](docs/block-files.md#a-database-of-another-version)).
The modules are described at the top of each file under `src/`.

## Monitoring

`/health` says whether a store can serve, and why not: 200, or 503 when a check
fails, so point your load balancer at it. `/dbstats` says how big the database is on disk and
what it holds in memory. With `--statsd-host` the store sends metrics over StatsD (a Grafana
dashboard is in `tools/grafana/`), the log goes to standard error, and a store
asked for more than it can do refuses long requests with 429. All of it is in
[docs/monitoring.md](docs/monitoring.md). `hsq` prints a summary of a store's
health from a terminal ([docs/hsq.md](docs/hsq.md)).

## Using it from Haskell

Query a running server with the client of haskoin-client
(`Haskoin.Store.Api.Client`):

```haskell
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}

import Haskoin
import Haskoin.Store.Api.Addresses (getAddrBalance)
import Haskoin.Store.Api.Client
import Haskoin.Store.WebCommon (GetAddrBalance (..))

main :: IO ()
main = do
  -- the requests go to https://api.haskoin.com/btc/...
  Right store <- newStoreClient (storeConfig @'Btc "https://api.haskoin.com/")
  addr <- maybe (fail "not an address") pure (textToAddr @'Btc "bc1q…")
  r <- storeCall store getAddrBalance (GetAddrBalance addr)
  print r
```

`storeCall` answers `Right` the result or `Left` a failure. `storeEvents`
listens to `/events`, from the event that its request names. The client
appends the network name to the host, as in the layout of api.haskoin.com:
to reach your own server, put it behind a proxy that maps `/btc/` (or the
name of your network) to it. The tokens of Bitcoin Cash have their own
calls (`getAddrTokens`, `getTokenHolders`, and the others).

Or embed the indexer in your own program with `haskoin-store`:

- `withStore` starts the link to the node, the follower, the mirror of the
  mempool and the cache from a `StoreConfig`, whose `follow` (a `FollowNode`:
  `rpc`, `zmq`, `blocks` and the rest) names the node. Its `folder` is one that
  you make and that no other store uses: the database goes in it, as `db`. Give
  `clocks` `defaultClocks`, those of the program.
- The functions of `Haskoin.Store.Database.Query` query the chain in its
  database in `IO`, such as `getBalance store.db addr`, and `chainRead` gives
  them as a `StoreRead`. Subscribe to `Store.pub` to receive `StoreEvent`s.

Every module has Haddock documentation; build it with `haskell-dev docs`.

## Packages

Haskoin Store is three Haskell packages, each in its own repository:

- **`haskoin-store`**, this repository: the indexer, the web server and the
  executables.
- **[`haskoin-core`](https://github.com/jprupp/haskoin-core)**: the types of
  Bitcoin, and the clients of a node's JSON-RPC and ZeroMQ
  (`Haskoin.Bitcoind.Rpc`, `Haskoin.Bitcoind.Zmq`).
- **[`haskoin-client`](https://github.com/jprupp/haskoin-client)**: the data
  types of the API with their JSON (`Haskoin.Store.Data`) and the client of the
  API (`Haskoin.Store.Api.Client`). Use it to talk to a Haskoin Store server
  from Haskell: it has no database.

A change to the wire format is made in haskoin-client, released, and then
picked up here. haskoin-client also holds every endpoint of the API as a value of
[warpy](https://github.com/jprupp/warpy) (`Haskoin.Store.Api`): its path,
parameters, body, answer and documentation. The client renders its requests
from those values, the server makes its routes of them with
[warpy-server](https://github.com/jprupp/warpy-server), and the API reference
is generated from them, so the three cannot disagree.

## Development

Pull requests are welcome. [docs/development.md](docs/development.md) has the
set-up, the benchmarks, the releases and the rules for a change;
[docs/testing.md](docs/testing.md) what each kind of test proves.

## Related projects

- [haskoin-core](https://github.com/jprupp/haskoin-core) has the Bitcoin data
  types and protocol.
- [haskoin-client](https://github.com/jprupp/haskoin-client) has the types and
  the client of this server's API.
- [nqe](https://github.com/jprupp/nqe),
  [sediment](https://github.com/jprupp/sediment) and
  [statsd-rupp](https://github.com/jprupp/statsd-rupp) provide concurrency,
  storage and metrics.

## License

Haskoin Store is released under the [MIT License](LICENSE).
