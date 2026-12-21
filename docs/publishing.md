# Publishing a transaction

What `POST /transactions` does to get a transaction to the network, and
why. The code is `Haskoin.Store.Web.Publish`, with `publishTx` of
`Haskoin.Store.Web.Transactions` and `sendNode` of `Haskoin.Store.Web.ToNode`. This page describes the code; it is not
part of the package.

## In short

A client posts a transaction, and the store has to get it to the network.
The store is no peer of the network, and it runs no scripts. So it gives
every transaction to the node that it follows (`sendrawtransaction`) and
answers what the node said: 202 "A full node took the transaction." when
the node took it or had it, 400 "A node refused the transaction: " and the
node's reason when it refused it, and 500 when the node did not answer. A
transaction that the store has in a block is answered 200, and nothing is
sent.

The node judges, and relays what it takes to its own peers. The store
checks nothing itself, unless the client asks for protection against key
exposure (`protect=true`, [below](#refusing-key-exposure-when-asked)). The pool, which mirrors the node's mempool
([mempool-mirror.md](mempool-mirror.md)), has the transaction a moment
after the node took it, when the node says so over ZeroMQ. The cost: a 202
says that the node took the transaction, and not that the network did.

## Words used here

The shared words, such as store, node and the pool, are in
[README.md](README.md).

| Word | What it means here |
| --- | --- |
| **give** | Hand the transaction to the node over its RPC (`sendrawtransaction`). |
| **the RPC** | The interface of a node for its operator, with a password. The store reaches it with `--node-rpc`, or finds the node that `bitcoin-cli` would reach. |
| **relay** | A node passes a transaction on to its own peers. A *rule of relay* is a node's own rule for what it passes on. |

## The problem

Anyone can post a transaction to a public store, and a store that ran its
own rules could only disagree with its node:

- **A client's transaction must not go straight into the pool.** Anyone
  could then show a payment, to any address, that will never confirm.
- **The rules are the node's.** Scripts, fees, rules of relay and of
  replacement change with the node's version and settings. A check of the
  store's own could turn away what the node takes, or let through what it
  refuses, and the client wants the node's word.
- **The store is no peer.** It has no connection on which to send a
  transaction to the network. The node has, and relays what it takes.

## How it works

1. **Read the body, up to a limit** (the endpoint `postTx` of
   haskoin-client, read by warpy-server). The body is the
   transaction in hexadecimal, with white space ignored. The limit is
   twice the largest size of a transaction (4,000,000 bytes on Bitcoin,
   1,000,000 on Bitcoin Cash: `maxTxSize` of haskoin-core), plus 4,096 bytes for white
   space. A longer body is answered 413: by its length when the client
   gave it, or else as soon as that much was read. A body that is not
   one transaction, as when bytes follow it, or that is in a format that
   the network's nodes do not read, is answered 400 "Failed to parse
   request body". Bitcoin Cash has the format without witness only.
2. **Look for it in the store.** A transaction that the store has in a
   block is answered 200 with its id (`InBlock`), and nothing is sent: the
   node would refuse it as one it already has, and the client wants to
   hear that it is confirmed. Any other goes on. That includes one that
   the pool has, since the node may have forgotten it.
   With `protect=true`, one that the store has in neither is held to
   the rules of [key exposure](#refusing-key-exposure-when-asked) first;
   one that breaks a rule is answered 400 `key-exposure`, and the node
   does not get it.
3. **Give it to the node** (`sendNode`): `sendrawtransaction` over the
   RPC, with the node's limit on a fee left at its default, as it guards
   a client from a mistake. The node runs every script and holds the
   transaction to its own rules. What it said is read by the code of its
   error (`nodeSaid`), the same in both nodes, and never by searching its
   words:
   - -27: the node has it in its chain: counts as confirmed (`InChain`),
     and is answered as in step 2: the block is one that the fleet tip
     has not reached yet.
   - -26: the node's rules refused it, and the first word of the message
     says why. `txn-already-in-mempool` counts as taken; `txn-already-known`
     counts as confirmed (`InChain`); any other is a refusal (400).
   - -25 (as inputs missing or spent, or a fee above the node's limit) and
     -22: a refusal (400).
   - Any other code is not about the transaction: -100 of a Bitcoin Cash
     Node past its expiry date, -9 of a node that cannot relay, -32603 of
     an error inside the node. The node refused nothing, so the answer is
     500, and the log has a warning. After -9 the node may hold the
     transaction but has not sent it to the network.

   The node
   is asked once in a request: a request whose read found the fleet tip
   moved is answered again from the start (a read is), and its second
   answer has what the node said the first time (`Once` of
   `Haskoin.Store.Web.Pinned`, the routes that write of `webRoutes`).
   The verdict of the rules is part of what is decided once: a second
   answer repeats the first verdict, a refusal as much as a send, and
   reads nothing.
4. **Answer** with what the node said:

   | Answer | When |
   | --- | --- |
   | 200 and the id | `InBlock`: the store has it in a block, and nothing was sent, or the node has it in a block |
   | 202, the id and "A full node took the transaction." | `ToNode`: the node took it, or had it |
   | 400 `user-error`, "A node refused the transaction: " and the reason | `Refused`: the node refused it |
   | 400 `key-exposure`, "Not sent: " and the rule | `Exposed`: with `protect=true`, it breaks a rule, and the node did not get it |
   | 413 `request-too-large` | The body is longer than a transaction can be |
   | 500 `server-error` | `NodeDown`: the node did not answer, or answered what cannot be read; the log has a warning |

5. **It comes back.** A node that took the transaction tells the store
   over ZeroMQ, and the mirror puts it in the pool as any other. The
   request does not wait for that: the client finds the transaction in the
   store as it finds any other, and in a block.

Posting the same transaction again is always safe. Each time the node is
asked again, and says that it has it. One request asks it once.

## Refusing key exposure, when asked

**The threat.** The longer a public key is shown, the more likely someone
works out its private key. So a coin should not sit on a key that is
already public. One exposure cannot be avoided: the key of a coin being
spent is public from the broadcast to the block. Everything longer is what
the rules refuse.

**The switch.** A wallet adds `protect=true` to `POST /transactions`. The
store then refuses, before the node sees it, a transaction that would make
or leave a coin on an address whose key is already shown, or that the
transaction itself shows. The wallet names in `exempt` (a list of
addresses, comma-separated) the addresses that are not its own: its
payees. No rule looks at an exempt address. Without `protect`, the
endpoint does what it did, with not one read more. `exempt` without
`protect=true` is refused ("exempt needs protect=true"): an ignored list
would look like protection.

**Words.** *Shown*: anyone can read the key, in a block, in the mempool or
in an output. *Spend from an address*: an input spends a coin locked to it,
and carries the key. *Pay an address*: an output is locked to it (on
Bitcoin Cash, with or without tokens). *Parent*: the transaction that made
a coin that an input spends. *The view*: the chain and the pool of one
moment, which a request reads (`Pinned.query`).

**The rules** (`Haskoin.Store.Web.Exposure`), checked in this order; the
first broken refuses, and names the first address that breaks it (inputs
in input order, then outputs in output order):

| Rule | Refused when | Message, after "Not sent: " |
| --- | --- | --- |
| 5 | an input's parent is not in the view: the store cannot tell whose coin it spends | `the store does not have the output TXID:N that the transaction spends` |
| 1, spend all or nothing | the transaction spends from A, and pays A, or leaves a coin on A | `the transaction spends from A and leaves coins on it` |
| 2 | it pays A, and A has spent before, in a block or in the pool | `the transaction pays A, which has spent before` |
| 3 | it pays A more than once | `the transaction pays A more than once` |
| 4 | it has a P2PK or a Taproot output: its key is shown at once | `the transaction pays A with an output that shows its key` |

"A has spent" is read from its balance: it received more than it holds.
"Every coin of A" is its count of coins against the distinct unspent
outpoints that the inputs take from A. Two inputs of one outpoint count
once; a coin that the pool has spent already (a replacement, or a sweep
the pool has) is not counted. Each refusal is 400 with the code
`key-exposure`, so that a client tells it from the node's refusal.

**By kind of address:**

| Kind | The key is shown | Rules |
| --- | --- | --- |
| P2PKH (and its token-aware address and outputs with tokens on Bitcoin Cash), P2WPKH | at the first spend | 1 to 3 |
| P2SH (with P2SH-P2WPKH), P2SH32 (Bitcoin Cash), P2WSH | the script and its keys, at the first spend | 1 to 3 |
| P2PK: pays a key itself, with or without tokens | in the output, at once | 4 as an output; 1 as an input |
| P2TR (Taproot) | in the output, at once | 4 as an output; 1 as an input |
| pay-to-anchor, and outputs with no address (bare multisig, data) | | not looked at |

P2PK has no address, so it borrows one: the P2PKH address of its key.
It is exempt when that address is, and an input that spends a P2PK coin
holds that address to rule 1. A token-aware address of Bitcoin Cash
counts as its plain address.

**Tokens (Bitcoin Cash).** A sweep must spend the coins of the address
that hold tokens too, or rule 1 refuses it. A wallet that does not know
tokens would burn them, as with any spend of such coins.

**`checked`.** A 200 or 202 answer has `"checked": true` when the rules
ran, and no such field otherwise: without `protect`, and for a
transaction that the store has already in a block or the pool, which is
sent with no check. No field means no check: a 2.x store ignores
`protect` and answers 202 as before.

**Limits.** With `protect=true` the request reads the parents of the
inputs and the balances of the addresses, in one batch each, so it is a
long request: it takes a slot of admission and can be answered 429 under
load. At most as many inputs, and as many addresses to look up, as the
limit on full lists (`inputs exceeded: 5001 > 5000`, `addresses exceeded:
5001 > 5000`), and at most 500 exempt addresses (`exempt exceeded: 501 >
500`). The list travels in the query string, and Warp takes a head of
50 KiB. A longer head is refused by Warp before the store reads it, with
400 in plain text and the connection closed, often before the client has
read the answer.

**As fresh as the store.** The pool trails the node by a moment, and the
chain of the fleet can trail it by a block. Two transactions posted one
right after the other may not see each other, and a payee that spent in a
block the fleet has not reached passes rule 2.

**What it does not protect:**

- the coins being spent, from the broadcast to the block;
- coins that others send to an address after it has spent, and coins
  already on a P2PK or Taproot output;
- keys shown where the store does not look: by a P2PK output in the
  past, by another address of the same key (P2PKH, P2WPKH and nested
  addresses are not linked), by a spend on the other chain, by a signed
  message, by an xpub given to a server, or by a spend dropped from the
  mempool;
- outputs with no address other than P2PK, such as bare multisig;
- exempt addresses: a wallet that exempts everything has no protection;
- the signed transaction itself: a refused transaction is still valid,
  and the store's operator, or anyone on plain HTTP, has it;
- transactions published any other way.

## What it cannot do

- **It does not know whether the network took a transaction.** The node
  took it into its mempool and relays it. Another node may refuse it by
  its own rules.
- **The store has no word of its own, unless the client asked.** A
  transaction that the node refuses is refused in the node's words, and
  one that it takes is taken whatever the store would have said. The one
  exception is `protect=true`, above. A store whose node does not answer
  publishes nothing.
- **A child posted before its parent is in the pool** is the node's to
  judge. If the node has the parent, it takes the child, and the pool
  holds the child back until the parent is in it
  ([fleet-mempool.md](fleet-mempool.md)).

## Against abuse

- **Nothing a client wrote is in the pool** before the node took it and
  said so.
- **The body is bounded** before warpy-server reads it whole, so that no
  one can have the server hold a body of any size: the limit of the
  endpoint of haskoin-client (`postTx`), twice the largest transaction of
  the network and 4 kB more.
- **A transaction that the store has in a block** is answered without
  asking the node.
- **There is no breaker.** A node that does not answer makes that request
  a 500, and the next request asks again.

## How it is tested

`Haskoin.Store.Web.PublishSpec` holds the rules of `publish` against a node that does as it is told,
`Haskoin.Store.Web.ExposureSpec` the rules of key exposure on transactions made in the test, and the
integration tests publish to Bitcoin Core and Bitcoin Cash Node, with and without `protect=true`.
The list of tests is in [coverage.md](coverage.md).
