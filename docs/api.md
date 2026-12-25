# The API

## In short

Every store serves an HTTP API with JSON answers, and describes it itself:
open `/` on a running store for a reference page that can try requests. This
page holds what the reference does not: how a store answers on the wire
(compression, long answers, HTTPS), how to put it on a Unix socket, and the
tokens of Bitcoin Cash. The list of endpoints is in the
[README](../README.md#endpoints-at-a-glance).

## Words used here

The shared words, such as store, are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **xpub** | An extended public key: a wallet's key, from which a store derives its addresses. |
| **Blockchain.info endpoints** | The `/blockchain/` endpoints, which keep the API of Blockchain.info field for field. |
| **category** | One kind of token of Bitcoin Cash ([cashtokens.md](cashtokens.md)). |

## The reference

Full reference: served by every server about itself (below), generated
from the endpoint values of haskoin-client that the server's routes and the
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
  can try requests, and `/openapi.json` the OpenAPI file behind it. The file names one
  server, `./`, so requests tried from the page go to the server that
  served it, also behind a proxy that mounts it under a path such as
  `/btc/`. The reference always matches the version that is running, and
  the limits that it was started with. Its examples are values of the
  network served (the genesis block, height 0, its transaction, an address
  and an extended key written for the network), so that "Try it out" and
  "Execute", with nothing typed, succeed; a required parameter that no
  value serves on every network, such as a token category, is left blank
  for the reader to fill.
- Answers are JSON, without spaces. Pipe them through `jq` to read them
  indented.
- Lists are paged with `limit` and `offset`, newest first. `height` begins
  a page at a transaction hash, a block hash, a block height or a Unix time
  instead.
- What one request can make the server do is bounded. A `limit` above
  200,000 (5,000 for full transactions) is cut down to it, and so is
  `limit=0`, on `/mempool` too: the pool has no `height` to page from, so
  paging reaches its first 250,000 transactions, a page of 200,000 past
  the largest `offset`, 50,000. An `offset` above 50,000 is refused with
  400. So is a request that names more than 5,000 items in
  one list: `addresses`, `txids`, `blocks`, `heights`, and the wallet of a
  Blockchain.info request (`active`, `activeP2SH` and `activeBech32`
  counted together, and `onlyShow`), repeats included; and
  `/blockchain/export-history` for a range of more transactions than
  that, as its answer holds them all. A list is refused whole, never cut:
  an answer about some of the items named would be wrong without saying
  so. The refusal says which list and the cap:
  `{"error":"user-error","message":"addresses exceeded: 5001 > 5000"}`.
- **An xpub has at most 65,535 addresses** by default
  (`--xpub-max-addresses`): those that the store reads for it, of both
  chains, used and unused, which are the entries of `/xpub/:xpub/balances`.
  A request about an xpub with more is refused whole with 400, as is a
  Blockchain.info request that names one, and the store stops reading its
  addresses at the cap: `{"error":"user-error","message":"xpub addresses
  exceeded: more than 65535 (the most of the store, used and unused)"}`.
  Unconfirmed payments to the last gap can take an answer a few addresses
  past it: the cap counts the addresses at the store's block.
- **On Bitcoin Cash, a transaction that the node dropped without a word can
  stay in answers until the store's next block.** Bitcoin Cash Node says
  nothing when it lets a transaction expire (after 336 hours) or evicts one
  (mempool full); the store finds out when it takes its next block. Bitcoin
  Core says it, and the store follows at once.
- **`POST /transactions?protect=true` refuses key exposure.** With it, the
  store refuses, before its node sees it, a transaction that would leave a
  coin on an address whose key is shown, with 400 `key-exposure`; `exempt`
  names the payees that no rule looks at. An answer with `"checked": true`
  was checked; one without the field was not
  ([publishing.md](publishing.md#refusing-key-exposure-when-asked)).
- Parameters are checked: a parameter that an endpoint does not accept, or
  a value it cannot read, gives 400 with a message that names it, instead of
  being ignored. The Blockchain.info endpoints accept `format=json`, which
  clients written for them often send.
- Errors come back as JSON with an HTTP status: 400 for bad input, 404 for
  unknown things, 405 with `Allow` for a method that the path does not
  take, 409 when a short transaction number is ambiguous, 413 for requests
  that ask for too much.

## HTTP and HTTPS

- **`HEAD`** is answered as `GET` without the body. **`OPTIONS`** is not:
  no request of this API needs a browser's preflight, and every answer
  carries `Access-Control-Allow-Origin: *`, so a page on another site may
  call it. Send a transaction as `text/plain`.
- **Answers are compressed** with zstd for a client that accepts it
  (`curl --compressed` does, and Chrome and Firefox over HTTPS), else with
  gzip for one that accepts that, by warpy-server's `Warpy.Compression`.
  zstd makes most answers smaller than gzip, for less of its CPU time.
  Long answers are compressed as they are sent, piece by piece. Left as
  they are: the stream of events,
  which stays open for hours and would hold a compressor for each client;
  answers of one body under 860 bytes; and answers to a client that
  accepts neither coding. Every answer of JSON has `Vary: Accept-Encoding`.
- **Lists are sent while they are read.** The store reads a few pages of a
  list, sends the first as soon as it has it, and reads the next while it
  sends: the first byte leaves soon, and the server never holds the whole
  list. A page is:

  | Lists | Items in a page |
  |---|---|
  | Full transactions of addresses, of an xpub and of a block; `/blockchain/export-history` | 1, then 100 |
  | Transactions that the client names: `/transactions`, `/transactions/raw` | 1, then 4 |
  | Transactions of `/blockchain/multiaddr` and `/blockchain/rawaddr`, after those of the mempool | 1, then 100 |
  | Unspent outputs of `/blockchain/unspent` | 100 |
  | Transactions of `/blockchain/unconfirmed-transactions` | 1, then 100 |
  | Ids of transactions, unspent outputs, token balances of an address | 100, then 2,048 |
  | Balances of addresses that the client names, and of an xpub | 100 |
  | `/blocks`, `/block/latest`, `/block/heights`, `/block/height/:height` | 1; 64 with `notx` |
  | Blocks of a day, as Blockchain.info | 64 |
  | A raw block | a slice of 256 KiB |

  The first page of a long list is shorter, so that the answer starts
  sooner. The balances of an xpub are read at once, from Redis, and sent in
  pages.

  A list of one page is sent as one body. A longer one has no
  `Content-Length`. What can refuse a request is checked before the first
  byte; a failure after it ends the answer before it is complete.
- **A list leaves out what is not there.** A transaction or a block that the
  client names and the store does not have is not in the list, and is no
  error. One named twice is listed once.
- **Some lists are still read whole**, all of them bounded: the holders of a
  token, the double spend proofs of a transaction, and each of the raw
  blocks at a height.
- **Three answers of the Blockchain.info API are one object with a long list
  in it**: `/blockchain/multiaddr`, `/blockchain/rawaddr` and
  `/blockchain/unspent`. The rest of the object is sent first, and its list
  last, as it is read. In `/blockchain/multiaddr`, `txs` is therefore the last
  field.
- **Long lists go in a body.** The endpoints that take a list of
  addresses, blocks, heights or transactions also take it under `POST`,
  as a form (`application/x-www-form-urlencoded`), so that it does not
  have to fit in a URL. `/transactions` does not: `POST` there publishes
  a transaction.
- **A form has a largest size**: two lists of the most items (5,000) at
  128 bytes an item and 4,096 bytes spare, 1,284,096 bytes. A longer body
  is answered 413 `request-too-large` after reading no more than that.
- **A height above 4,294,967,295 names no block** and is answered like
  any height above the tip, on the native API. `/blockchain/block-height`
  and `/blockchain/rawblock` answer 400 for it, whatever its length.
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

## Unix sockets

A store with its proxy on the same machine needs no TCP port. On a Unix
socket, who may connect is set by the file's owner and mode, and nothing
on the network can reach the store by mistake. There are two ways to get
one:

- **`--socket PATH`**: the store makes the socket, with the mode `0660`
  (owner and group: `socketMode`), and removes it when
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

## CashTokens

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
  every fungible token that the address ever received, spent ones included,
  counted again each time they come back. It stops at 2^64 − 1, from then on
  meaning "at least this much" ([cashtokens.md](cashtokens.md#the-amount-received)).

The category is the id of the transaction whose output 0 the first
transaction of the tokens spent. Its endpoints:

```sh
curl 'http://localhost:3000/token/084c...93ae/holders?limit=10&offset=0'
curl 'http://localhost:3000/token/084c...93ae/unspent?limit=10'
curl 'http://localhost:3000/token/084c...93ae/transactions?limit=10'
```

- **`/holders`**: a token balance for each address that holds some of the
  category now, so tokens in the mempool count and tokens that the mempool
  spends do not. An address that gave away or burned all it held is not
  listed; its balance stays at `/address/:addr/tokens`. In the order of the
  addresses' bytes, a page at a time with `limit` and `offset`, which count
  holders. A page reads at most 250,000 balances, and one that needs more is
  refused with a 400 ([cashtokens.md](cashtokens.md#who-is-a-holder)).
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
[haskoin-client](https://github.com/jprupp/haskoin-client) has a
request for each endpoint (`GetAddrTokens`, `GetTokenHolders`,
`GetTokenUnspent` and `GetTokenTxs`), and `scriptTokens` reads the tokens of
a script. The API reference describes every field, with an example of
each answer.

