# A toy fleet in one pod

Three stores that answer as one service, on Bitcoin's testnet4, in one
rootless Podman pod on one machine: one Bitcoin Core, one Valkey, three
stores that share the node's block files and the Valkey, each with a
database of its own, and nginx in front of them as the load balancer. It
shows what a fleet is and how a balancer treats it; it is not a way to
run a fleet for real (see [What a real deployment
changes](#what-a-real-deployment-changes)). Installing a fleet on
servers is in [docs/fleet.md](../../docs/fleet.md).

A **fleet** is several stores of one network that share one Redis or
Valkey: they agree there on the block that they answer from and on the
mempool, so that the same request gets the same answer from any of them
([docs/installing.md, "A fleet"](../../docs/installing.md#a-fleet); the design is in
[docs/one-fleet.md](../../docs/one-fleet.md)).

## Running it

What it needs is what [the pod](../../README.md#running-in-a-podman-pod)
needs: Podman 5.4 or later, sub-ids for your user, and `systemctl
--user`. From the checkout:

```sh
examples/fleet-pod/install btctest4
curl -si http://127.0.0.1:3102/health
```

The install builds the image with Nix in a container, as the pod's
installer does, and starts the pod. Its first build compiles the store,
most of an hour; after an install of the pod from the same checkout it
takes seconds, since both builds share the volume `haskoin-nix`.

The node then downloads testnet4, and each store waits for it and builds
its database from the node's files: hours. Until then every store
answers 503, and so does nginx, which says in the header
`X-Haskoin-Store` which stores it tried. Each store alone is at
`/store/1/`, `/store/2/` and `/store/3/`:

```sh
curl -s http://127.0.0.1:3102/store/2/health
systemctl --user status haskoin-fleet-btctest4-pod
journalctl --user -f -u 'haskoin-fleet-btctest4-*'
podman exec haskoin-fleet-btctest4-node \
  bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data getblockchaininfo
```

To stop one store, and start it again:

```sh
systemctl --user stop haskoin-fleet-btctest4-store2
systemctl --user start haskoin-fleet-btctest4-store2
```

To remove it all, the chain and the databases too:

```sh
examples/fleet-pod/uninstall btctest4
```

The same example runs on regtest, `btcreg`, at port 3104, where blocks
are mined at will (`bitcoin-cli ... generatetoaddress`); its test does
that.

## What is in it

| Container | What it runs | Its data |
| --- | --- | --- |
| `haskoin-fleet-btctest4-node` | Bitcoin Core | the volume `haskoin-fleet-btctest4-node` |
| `haskoin-fleet-btctest4-valkey` | Valkey, the fleet's Redis | none: in memory |
| `haskoin-fleet-btctest4-store1`, `2`, `3` | a store, at port 3001, 3002 or 3003 of the pod | its own volume, `haskoin-fleet-btctest4-store1` and so on; the node's volume, read only |
| `haskoin-fleet-btctest4-nginx` | nginx, at port 8080 of the pod | none |

All run one image, `localhost/haskoin-fleet-btctest4`, which Nix builds
with the configuration file of each program
([image.nix](image.nix)): the node's and Valkey's are those of the pod
([nix/settings.nix](../../nix/settings.nix)), with the node not
listening for peers, and nginx's is written there. The units of the node
and of Valkey, and the node's volume, are the pod's own templates
(`containers/pod/units/`), under the example's names; the pod, the
stores and nginx have templates of their own in [units/](units/). The
install calls the pod's builder and its other functions
(`containers/pod/common.sh`); [fleet.sh](fleet.sh) holds what the
example's scripts share.

The three stores share the node as the stores of one machine do
([docs/installing.md, "Sharing one node"](../../docs/installing.md#sharing-one-node)): each
mounts the node's data folder read only, where it finds the node's
cookie, its RPC and its block files, and reads the blocks in place. Each
store builds its own database from them, at the same time.

### What a start on testnet4 looks like

Seen on 9 December 2026, on the workstation, with the image already
built: the install took 15 s. Four minutes later the node had 6 peers,
all of them its own connections out and none in, had 51,493 of the
165,633 blocks of its headers, and 474 MB on disk; it had asked no
router for a port. Each store answered 503, "it waits for its node's
initial block download to end", and so did nginx, after trying all
three (`X-Haskoin-Store: 127.0.0.1:3001, 127.0.0.1:3002,
127.0.0.1:3003`). It was removed there, long before the end of the
download.

The figures of that text, "at block 0 of 0 headers", stayed at 0: a
store that waits for its node's download asks the node again at each of
its ZeroMQ messages of a block, and Bitcoin Core sends none during its
initial download. The node's own figures are in `bitcoin-cli
getblockchaininfo`, above.

## The choices

### What is published

Only nginx, on the machine's `127.0.0.1`, at port 3102 (3104 for
regtest): ports apart from those of the pods (3000 to 3005), so that the
example runs beside the pod of the same network. Nothing of the example
is reachable from another machine.

The node's peer port is not published, and the node does not listen for
peers (`listen=0`): it connects out to its peers, which is enough to
download the chain. A node that listened behind a port that is not
published would tell its peers an address where nobody answers. Its RPC
is not published either: `podman exec` reaches it, as above. Valkey, the
node's ZeroMQ and the stores' own ports are reached from inside the pod
only. As in the pod, no node asks a gateway for a port (`natpmp=0`,
`listenonion=0`).

### How a request is spread

**Round robin**: each request goes to the next store, so that every
store serves, and the test can see that they answer alike. nginx keeps
up to 16 connections to the stores open between requests, closed after
20 seconds, before the store's own idle limit of 30 closes them
([README, "Overload"](../../README.md#overload)). With many long-lived
streams, `least_conn` (each request to the store with the fewest open
connections) spreads them more evenly.

### A store that is unhealthy or stopped

Open-source nginx cannot ask `/health` by itself: checks of a server on
a timer (`health_check`) are a feature of the commercial NGINX Plus. It
judges a store by the answers to the requests that it sends, and that is
enough here, because a store says itself when it must not answer:

- **A store that is stopped** refuses the connection. nginx sends the
  request to the next store at once (`proxy_next_upstream error`), and
  the client sees nothing of it.
- **A store that is not ready, or that is behind the fleet**, answers
  503 to the requests that it cannot answer as the fleet would
  (`behind-fleet`, [README, "Health"](../../README.md#health)), and a
  busy one 429 ([Overload](../../README.md#overload)). nginx sends the
  request to the next store on a 502, 503, 504 or 429. Every answer of 200
  that a store gives is one of the fleet's state, so a store that nginx
  still uses while its `/health` fails gives right answers: no answer
  can be wrong, only refused.
- **Three failures within 5 seconds** and nginx passes the store over
  for 5 seconds (`max_fails=3 fail_timeout=5s`), then tries it with one
  request. One 429 does not take a store out; a stopped store costs
  three refused connections, which on the pod's loopback cost nothing.
  5 seconds is the `Retry-After` of the store's 503.
- **When every store failed**, as when the pod starts and no store
  listens yet, nginx answers 502 for those 5 seconds, even if a store is
  back sooner. When every store answers 503, nginx gives the last 503.
- **A request that writes** (`POST /transactions`) is not sent to a
  second store once a first one had it: that is nginx's rule for every
  request that is not idempotent. A client that gets a 503 there sends
  it again.

The test measured it: with store 2 stopped, 60 requests in 8 seconds
were all answered, by stores 1 and 3; started again, store 2 served
again 4.5 seconds after it was healthy.

### Long-lived connections

The store serves its events at `/events` in two ways, both of which pass
through nginx ([README, "6. Stay up to date without
polling"](../../README.md#6-stay-up-to-date-without-polling)):

- **As JSON lines over HTTP**, a stream that sends nothing between two
  events. nginx would close it after 60 seconds of silence
  (`proxy_read_timeout`), and buffer the lines; for `/events` it passes
  each line on as it comes (`proxy_buffering off`) and waits a day.
- **As a WebSocket**, which nginx passes on when the request asks for it
  (`Upgrade` and `Connection: upgrade`, with HTTP/1.1 to the store). The
  store pings a WebSocket every 30 seconds, so it is never silent long.

A stream belongs to the store that took it. When that store stops, the
stream ends; the client connects again, nginx sends it to another
store, and it asks for what it missed with `after=` the last event that
it heard: every store of a fleet serves the same stream of events, from
Valkey.

## What a real deployment changes

This is a toy: one machine, one node, one Valkey, no TLS. Everything
fails with the machine, the node or Valkey, and three stores on one disk
build their databases three times over for nothing. A real fleet:

- puts **each store on a machine of its own**, with its own node or
  sharing one over a network file system, and Valkey on a machine that
  they all reach, as [docs/fleet.md](../../docs/fleet.md) shows;
- puts the **balancer** on a machine of its own, or two, with **TLS**
  for its clients (`listen 443 ssl` with a certificate), and limits per
  client (`limit_req`, `limit_conn`): the store does not tell clients
  apart ([README, "Overload"](../../README.md#overload));
- **publishes the node's peer port** with `listen=1`, so that the node
  serves the network as well as taking from it;
- gives Valkey a **password** and room ([README, "Redis: the
  fleet"](../../README.md#redis-the-fleet));
- would rather send no traffic to a store whose `/health` fails, with a
  balancer that checks it on a timer: HAProxy, Envoy, or a cloud's load
  balancer, each of which can ask `/health` and wait for 200.

## The test

`examples/fleet-pod/test` runs the example on regtest, on this machine,
and removes it: the three stores healthy at the node's height; the same
answer through nginx whichever store serves it; store 2 stopped, every
request still answered; store 2 started again and back; a stream and a
WebSocket through nginx, silent for 70 seconds, then a block, which both
hear and every store takes in; then the uninstall, which leaves nothing.
Its header lists each check; `scripts/release-tests fleet-pod` runs it
([docs/testing.md](../../docs/testing.md#fleet-pod-the-toy-fleet)).
