# The store as a full node

## In short

A full node of Bitcoin or Bitcoin Cash does two things. It checks every
block and every transaction itself. And it is a peer of the network: it
takes blocks and transactions from other nodes, and it gives them too.

Haskoin Store did the first and half of the second. It validated
everything, but it only took. Now it gives as well: other nodes can
connect to it, sync the chain from it, and get transactions through it.
This page says what a store serves, what it checks, and how to run it as a
peer.

## Words used here

| Word | What it means here |
| --- | --- |
| **the node** | haskoin-node, the library inside the store that speaks the peer-to-peer protocol. Not a separate program. |
| **a reference node** | Bitcoin Core 32.1 on Bitcoin, Bitcoin Cash Node 29.2.0 on Bitcoin Cash: the program whose behaviour the store copies. |
| **an inbound peer** | A node that connected to the store. |
| **an outbound peer** | A node that the store connected to (`--peer`, or one it discovered). |
| **serving** | Answering what a peer asks for: headers, blocks, transactions. |
| **the block files** | Where the store keeps the bytes of every block, in the format of the reference nodes (`docs/block-files.md`). |

## What a store serves

The node speaks the protocol exactly as the reference node of the network
does: it runs the protocol machines of haskoin-core, which are ports of
the reference nodes' code. When a peer asks for something that only the
store has, the node asks the store (`Haskoin.Store.Peer`).

| A peer asks for | The store answers from |
| --- | --- |
| Headers (`getheaders`, `getblocks`) | The header chain of the node, up to the best block of the store. |
| A block (`getdata`) | The block files: the bytes as they were stored, read once, not encoded again. |
| A compact block (BIP 152) | The same bytes, made into a compact block. New blocks are announced as compact blocks to the peers that asked for that. |
| Missing transactions of a compact block (`getblocktxn`) | The block. |
| A transaction | The shared pool of the fleet in Redis, or the transactions that entered it since the store started. |
| Its mempool (`mempool`) | The transactions that entered the pool since the store started, where the reference node would answer at all. |

The store says what it serves in its version message, and nothing more:

- `NODE_NETWORK`: every block. Every store holds every block of its chain
  in its block files, a store started from a bootstrap too: the bootstrap
  writes the place of every block of the main chain, and the folds of the
  tip layer change the settled files, not the block files
  (`Haskoin.Store.ServeSpec`: a real node syncs the whole chain from such a
  store).
- `NODE_WITNESS`, on Bitcoin, with `NODE_NETWORK`.
- `NODE_P2P_V2`, on Bitcoin, when the encrypted transport is on.
- Never `NODE_NETWORK_LIMITED`, Bloom filters or compact block filters.

Its `feefilter` comes from the minimum fee rate of its mempool, 0 while the
mempool has room, which the node raises to the relay minimum of the
reference node. A store that gave the relay minimum itself had the node
round it up, to 1071 one time in three on Bitcoin Cash, and Bitcoin Cash
Node then announced none of the transactions that pay the minimum to it,
neither as they came nor in its answer to `mempool`. A full pool of the
keeper does not raise the filter yet: the store is told of transactions
that it refuses, and is never kept from one that it takes.

## What a store takes, and checks

A peer can send the store a block or a transaction.

1. **A block** goes to the block store, the one place where blocks enter
   the database (`blockStoreOffer`). It is validated like every other
   block (`docs/validation.md`). If it breaks a rule, the node marks it
   invalid in its header chain (`chainMarkInvalid`), and neither it nor any
   block on top of it is followed again.
2. **A transaction** goes to the shared pool through the same admission
   as every other: validated against the store's coins and the pool, and
   taken if it is good. One that the pool cannot judge yet (the keeper is
   following a block, `docs/mempool.md`) or that lacks a parent is offered
   again every half second for a minute, 100 at once at most, as the
   orphanage of Bitcoin Core keeps 100: the protocol machine gives a
   transaction once, and would not give it again when its parent comes.
3. What the store says of each becomes the verdict of the reference node:
   accepted, already known, invalid, missing a parent. The node then does
   to the peer what the reference node would: nothing, or a ban score, or
   a disconnection.

A block that the store cannot take right now, because it is not the next
block of the chain it follows, is answered as one that it already has. That
is no fault of the peer. The store fetches the block in its turn, from the
peers it connected to, if the block is on its chain.

The store still asks for blocks itself from its outbound peers, one peer
at a time, as before (`Haskoin.Store.BlockStore`). The parallel block
download of haskoin-node is not used: running both would fetch every block
twice. When such a block arrives, the protocol machine of the connection
sees it too and offers it, so it usually enters through the same
`blockStoreOffer`; the block store then finds that it has it. Either way
there is one import, and each block is validated once.

## What the real nodes did

`Haskoin.Store.ServeSpec` runs a store between two real nodes in Podman,
on each chain: a source that the store syncs from, and a follower with an
empty chain whose one peer is the store, connected inbound. The follower
does not whitelist the store. Run once each on 2026-12-01 (tested):

| | Bitcoin Core 32.1 | Bitcoin Cash Node 29.2.0 |
| --- | --- | --- |
| The store synced 121 blocks from the source | yes | yes |
| The follower synced them from the store: headers, then 120 `block` messages from the block files | yes | yes |
| A new block reached the follower, with `cmpctblock` messages | yes, 5 sent | yes, 3 sent |
| A transaction of the source reached the follower's mempool through the store | yes | yes |
| Nothing banned, the store still connected, no misbehaviour in the follower's log | yes | yes |
| Time | 18 s | 10 s |

An invalid block from a peer is refused and marked in the header chain of
the node in `Haskoin.Store.ValidationSpec`, against a scripted peer.

## How to run it as a peer

By default, the program serves and listens, like a reference node.

- It listens on `0.0.0.0` at the port of the network's reference node:
  8333 on the main networks, 18333 on `btctest` and `bchtest3`, 48333 on
  `btctest4`, 28333 on `bchtest4`, 18444 on regtest. `--listen HOST:PORT`
  chooses another place, and may be repeated; `unix:PATH` listens on a Unix
  socket.
- `--max-inbound` (114 by default) is how many peers may be connected to
  it at once. Past it, the node evicts one as the reference node chooses.
- `--no-listen` keeps serving the peers that the store connects to, and
  accepts no connection.
- `--no-serve` serves nothing and accepts nothing: the store of before.
- `--no-v2-transport` turns off the encrypted transport (BIP 324) on
  Bitcoin.

To let the world reach the store, open the port in the firewall, as for any
full node. A store behind a load balancer for its REST API needs its
peer-to-peer port published separately; the fleet does not share it.

A program that uses the library sets `peering` of `StoreConfig`.
`noPeering` is the store of before; the tests use it, so that their stores
take no port.

## What is not done

- The store's own block download is kept for outbound peers. The parallel
  download of haskoin-node, with its bulk mode for a first sync, is not
  used yet.
- The mempool known to the node, for `mempool` requests and for rebuilding
  compact blocks, is what entered the pool since the store started, at
  most 50,000 transactions. A compact block whose transactions are older
  costs a `getblocktxn` round trip.
- The headers of a store whose node database was written by an older
  haskoin-node are synced again when the store starts. Until they reach
  its best block, the store serves only the headers it has.
