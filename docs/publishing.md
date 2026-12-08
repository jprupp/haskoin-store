# Publishing a transaction

What `POST /transactions` does to get a transaction to the network, and
why. The code is `Haskoin.Store.Web.Publish`, with `publishTx` and
`sendNode` of `Haskoin.Store.Web.ToNode`. This page describes the code; it is not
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
checks nothing itself. The pool, which mirrors the node's mempool
([mempool-mirror.md](mempool-mirror.md)), has the transaction a moment
after the node took it, when the node says so over ZeroMQ. The cost: a 202
says that the node took the transaction, and not that the network did.

## Words used here

The shared words, such as store, node and the pool, are in
[README.md](README.md).

| Word | What it means here |
| --- | --- |
| **give** | Hand the transaction to the node over its RPC (`sendrawtransaction`). |
| **the RPC** | The interface of a node for its operator, with a password. The store has it with `--node-rpc`, which it requires. |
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
   haskoin-core, read by warpy-server). The body is the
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
3. **Give it to the node** (`sendNode`): `sendrawtransaction` over the
   RPC, with the node's limit on a fee left at its default, as it guards
   a client from a mistake. The node runs every script and holds the
   transaction to its own rules. A refusal that says that the node has
   the transaction already in its mempool counts as taken; one that says
   that it has it in its chain ("Transaction outputs already in utxo
   set" of Bitcoin Core, "Transaction already in block chain" of Bitcoin
   Cash Node) counts as confirmed (`InChain`), and is answered as in step
   2: the block is one that the fleet tip has not reached yet. The node
   is asked once in a request: a request whose read found the fleet tip
   moved is answered again from the start (a read is), and its second
   answer has what the node said the first time (`Once` of
   `Haskoin.Store.Web.Pinned`, the routes that write of `webRoutes`).
4. **Answer** with what the node said:

   | Answer | When |
   | --- | --- |
   | 200 and the id | `InBlock`: the store has it in a block, and nothing was sent, or the node has it in a block |
   | 202, the id and "A full node took the transaction." | `ToNode`: the node took it, or had it |
   | 400 `user-error`, "A node refused the transaction: " and the reason | `Refused`: the node refused it |
   | 413 `request-too-large` | The body is longer than a transaction can be |
   | 500 `server-error` | `NodeDown`: the node did not answer, or answered what cannot be read; the log has a warning |

5. **It comes back.** A node that took the transaction tells the store
   over ZeroMQ, and the mirror puts it in the pool as any other. The
   request does not wait for that: the client finds the transaction in the
   store as it finds any other, and in a block.

Posting the same transaction again is always safe. Each time the node is
asked again, and says that it has it. One request asks it once.

## What it cannot do

- **It does not know whether the network took a transaction.** The node
  took it into its mempool and relays it. Another node may refuse it by
  its own rules.
- **The store has no word of its own.** A transaction that the node
  refuses is refused in the node's words, and one that it takes is taken
  whatever the store would have said. A store whose node does not answer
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
  endpoint of haskoin-core (`postTx`), twice the largest transaction of
  the network and 4 kB more.
- **A transaction that the store has in a block** is answered without
  asking the node.
- **There is no breaker.** A node that does not answer makes that request
  a 500, and the next request asks again.

## What was not chosen

| Not chosen | Why |
| --- | --- |
| Running scripts in the store | That takes an interpreter of every script of both chains, held to the nodes rule for rule. The node has one, and the store requires a node. |
| Sending to peers | The store is no peer of the network. It would need connections of its own, and a rule for what it may send, which the node already has. |
| Waiting for the transaction to come back into the pool | A request would wait for a ZeroMQ message, and say no more than the node's answer does. |
| Answering 202 before asking the node | The client would not hear why a transaction was refused. |

## How it is tested

| Where | What |
| --- | --- |
| `Haskoin.Store.Web.PublishSpec` | The rules of `publish`, with a node that does as it is told: every transaction is given to it, and its answer is the store's; one that the store has unconfirmed is given again; one in a block is `InBlock` and sends nothing; one that the node has in a block is `InBlock` too, in the words of both nodes (`nodeSaid`); a node that does not answer is `NodeDown`; a request answered twice gives the node the transaction once, and a write that threw is not done again. |
| `IntegrationSpec`, "gives what it is posted to its node, and answers what the node said" | Against Bitcoin Core and Bitcoin Cash Node, whose words for what they have already differ (`nodeSaid`), as the longest body of each chain does. A good transaction is answered 202, is in the node's mempool, and comes to the store; posted again, it is answered 202 again. An output that nothing has or that a block spent, a signature that does not verify and a transaction that pays no fee are refused with the node's reason, and never show. A body that is too long is refused with 413. One in a block is answered 200; given to the node all the same, it is `InChain` in the node's own words. |
| `IntegrationSpec`, "publishes over the RPC of its node, refuses what the node refuses, and answers 500 without it" | On Bitcoin Core. A good spend of a coin that a script locks is published. A spend that shows another script than the coin's and a push in a longer form than it needs are refused with the node's reason; on Bitcoin Cash Node, more tokens out than in is refused so in "publishes transactions that make and spend tokens". A store whose node does not answer answers 500. A transaction in a block of the node is `InChain` in the node's own words. |
| `IntegrationSpec`, three more tests | "publishes spends of a multisig, signed the old way and with Schnorr signatures", "publishes transactions that make and spend tokens" and "lets go of a payment that its node forgot, and has it again once it is posted again". |
