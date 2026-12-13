# Regtest test data from a real Bitcoin Core node

This folder holds a small chain as a Bitcoin Core node wrote it to disk, and
the same chain as that node describes it by RPC. The tests of the code that
reads the node's files compare the two. The files are the input, and the
node's description is the expected result.

The node was **Bitcoin Core v32.1.0** (`/Satoshi:32.1.0/`), on regtest.

## The files

| File | Content | Comes from |
|---|---|---|
| `blocks/xor.dat` | The 8-byte key that masks the files below | The node |
| `blocks/blk00000.dat` to `blk00004.dat` | The 5 block files, byte for byte | The node |
| `blocks/rev00000.dat` to `rev00004.dat` | The 5 undo files. `rev00004.dat` is cut, see below | The node |
| `chain.json` | The 241 blocks of the main chain, heights 0 to 240 | The node, by RPC |
| `stale.json` | The 9 blocks that are in the block files and not in the main chain | The node, by RPC |
| `files.json` | Where each block and each undo record is in the files | `generate.py`, from the files |
| `generate.py` | Makes all the files above, and checks them | |

The main chain has 530 transactions. The stale blocks have 17. The undo files
have 246 records: one for each block that the node connected, but the first
block of the chain.

## How the data was made

`generate.py` runs two regtest nodes in a temporary folder. Neither listens
to peers or connects to one.

- The **miner** makes every block and signs every transaction. Its files are
  thrown away.
- The **recorder** receives the blocks by the RPC `submitheader` and
  `submitblock`, as a node receives them from its peers. It is never told
  which block is valid, and it reorganises by itself when a branch has more
  work. Its files are the test data.

`generate.py` changes three blocks before it gives them to the two nodes,
because no RPC of the miner builds them. In blocks 22 and 121 it removes the
witness and the commitment output of the coinbase. In block 17 it replaces
the output script of the coinbase with the empty script. It then computes
the merkle root and the proof of work of the block again. Both nodes check
these blocks as they check any other block.

Four facts about the files are not what a mainnet node gives:

- The recorder runs with `-fastprune`. This debug option makes the node start
  a new block file when the current one would pass 64 KiB (128 MiB without
  the option). The node does not prune. Without the option, the whole chain
  would be in one file.
- With `-fastprune` the node reserves space in a block file 16 KiB at a time
  (16 MiB without the option). It reserves space in an undo file 1 MiB at a
  time, with or without the option. The sizes without the option are those
  of the source of v32.1 (`src/node/blockstorage.h`): no node was run
  without it.
- **`rev00004.dat` is cut.** The node left it at 1,048,576 bytes: 533 bytes
  of records, then 1,048,043 zero bytes that it had reserved. The zero bytes
  are removed, and nothing else. `files.json` gives that count as
  `zeros_cut`. To get the node's file again, add that many zero bytes at the
  end. The other four undo files were not cut: the node itself had cut them
  to their records when it left them for the next file.
- The block files are not cut. `blk00004.dat` ends with 12,958 zero bytes
  that the node reserved.

The reserved bytes are zero **on disk**: the node does not mask them. A
reader that unmasks the whole file sees the key there, repeated, and not
zeros.

The key of `xor.dat` is random: the node made it for a new data directory. It
is not all zeros. `files.json` holds it as `xor_key`.

## Make the data again

    python3 test/data/regtest/generate.py

The command takes `bitcoind` from the `PATH`, or from `--bitcoind FILE`. It
needs Python 3 and nothing else, and takes a few seconds. It writes this
folder again (`--out DIR` for another folder), then checks it. The two nodes
run in a temporary folder, or in an empty folder that `--workdir DIR` names,
which is kept. It stops both nodes when it ends, also on an error.

The chain is the same at each run: the private keys, the clock of the nodes
and the order of the blocks are fixed. So `chain.json` and `stale.json` do
not change between two runs of the same Bitcoin Core. `xor.dat` changes, and
with it every byte of the block and undo files.

After a run with a new version of Bitcoin Core, or a change to the scenario
of `generate.py`, update the version, the counts and the tables of this
file. The command prints the height of each case.

    python3 test/data/regtest/generate.py --check

checks the files that are here, with no node.

## What the check proves

The check reads the files with its own code and compares them with the JSON
files. It fails if one of these is false:

- A block file is a sequence of records: 4 magic bytes (`fabfb5da` on
  regtest), the length of the block in 4 bytes (little-endian), the block.
  After the last record there are only zero bytes on disk.
- An undo file is a sequence of records: the same magic bytes, the length of
  the undo data in 4 bytes, the undo data, a checksum of 32 bytes. The length
  does not count the checksum.
- The checksum is the double SHA-256 of the hash of the previous block (32
  bytes, in the byte order of the block header) followed by the undo data.
- Byte N of a block file or of an undo file is masked with byte N modulo 8
  of the key.
- The files hold each block of `chain.json` and of `stale.json` once, and no
  other block.
- The bytes of each block give the header, the size, the weight, the ids,
  the outputs and the outpoints that the node gave.
- The undo record of a block is in the undo file with the same number as its
  block file.
- Each block that was connected has one undo record, also when it was
  connected twice. The first block of the chain has none. A block that was
  never connected has none.
- The undo data of each block gives the same spent outputs as the node gave
  (`prevout`): height, coinbase flag, amount and script, for each input of
  each transaction but the coinbase, in order.
- In the run that makes the files only: the records of an undo file are in
  the order in which the recorder connected the blocks for the first time.

The undo data of a block, as the check decodes it:

1. The count of transactions without the coinbase (compact size).
2. For each transaction, its count of inputs (compact size).
3. For each input: `height × 2 + coinbase flag` as a Bitcoin Core `VARINT`;
   one byte `00` (always present here, because no spent output has height
   0); the compressed amount as a `VARINT`; the script.
4. The script starts with a `VARINT`, called its **form** below. Form 0: 20
   bytes follow, the script is pay to public key hash. Form 1: 20 bytes, pay
   to script hash. Forms 2 and 3: 32 bytes, pay to the compressed public key
   that starts with `02` or `03`. Forms 4 and 5: 32 bytes, pay to an
   uncompressed public key whose y is even (4) or odd (5). Any other value N:
   the script itself follows, and it has N − 6 bytes.

## The JSON files

A hash or an id is in hex, in the byte order that the node prints. An amount
is a whole number of satoshis. The node gives amounts as decimals of a coin,
and they were converted with exact decimal arithmetic.

### `chain.json`

An array of blocks, from height 0 to height 240. One block:

    {
      "height": 121,
      "hash": "31ea…",
      "previous": "258b…",          the hash of the block before; null at height 0
      "header": "0000…",            the 80 bytes of the header
      "tx_count": 2,
      "size": 575,                  bytes of the block as it is in the file
      "weight": 2300,
      "transactions": [ … ]         in the order of the block
    }

One transaction:

    {
      "txid": "97f6…",
      "wtxid": "97f6…",             equal to txid when no input has a witness
      "size": 407,                  bytes, with the witness
      "weight": 1628,
      "fee": 10000,                 null for a coinbase
      "inputs": [ … ],
      "outputs": [ … ]
    }

One input is either `{"coinbase": true}` or:

    {
      "coinbase": false,
      "txid": "a029…",              the outpoint it spends
      "vout": 0,
      "prevout": {                  the output it spends, as the node has it in its undo data
        "height": 1,                the block that made the output
        "from_coinbase": true,      the output is one of a coinbase
        "amount": 5000000000,
        "script": "76a9…"
      }
    }

One output:

    {
      "amount": 1000000000,
      "script": "76a9…",
      "type": "pubkeyhash",         the node's name for the kind of script
      "address": "mqxi…"            null when the node gives no address
    }

The values come from `getblock HASH 3` and `getblockheader HASH false`.

### `stale.json`

An array of the 9 stale blocks, by height, then by hash. A stale block has
the fields of a block of `chain.json`, and one more:

    "connected": true               the node connected the block, then replaced it

When `connected` is false, the node stored the block and never connected it.
It has no undo data for it. Its transactions then have `"fee": null`, and
their inputs have `"prevout": null`.

`connected` comes from two sources that must agree. `generate.py` asks the
recorder for its best block after each block it delivers. At the end,
`getchaintips` says `valid-fork` of a branch that was connected and
`valid-headers` of one that never was.

### `files.json`

This file does not come from the node. `generate.py` computes it from the
files, and the check proves each line: a block is named by the hash of its
header, and an undo record by its checksum.

    {
      "xor_key": "…",               the 8 bytes of xor.dat, in hex
      "block_files": [
        {
          "file": "blk00000.dat",
          "file_size": 55567,
          "records_end": 55567,     where the last record ends; zero bytes follow up to file_size
          "blocks": [               in the order of the file
            {"offset": 8, "size": 285, "hash": "0f91…"}
          ]
        }
      ],
      "undo_files": [
        {
          "file": "rev00000.dat",
          "file_size": 6253,
          "records_end": 6253,
          "zeros_cut": 0,           zero bytes removed from the end of the node's file
          "records": [              in the order of the file
            {"offset": 8, "size": 1, "checksum": "2228…", "block": "2dba…"}
          ]
        }
      ]
    }

`offset` is the place of the first byte of the block, or of the undo data,
in the file. The 4 magic bytes and the 4 bytes of the length are just before
it. `size` is the length of the block, or of the undo data without its
checksum. `block` is the hash of the block that the undo record belongs to.

## Where each case is

"tx 1" is the transaction at index 1 of the block: the first one after the
coinbase. A height followed by "stale" is a block of `stale.json`.

### Kinds of script

One coinbase pays each kind, at heights 1 to 17. Blocks 121 to 125 spend
these coinbases, so the undo files hold each kind.

| # | Kind of script | Node's `type` | Form in the undo data | Coinbase at height | Spent by |
|---|---|---|---|---|---|
| 0 | Pay to public key hash | `pubkeyhash` | 0 | 1 | 121, tx 1 |
| 1 | Pay to public key hash, of an uncompressed key | `pubkeyhash` | 0 | 2 | 122, tx 1 |
| 2 | Pay to script hash, 2-of-3 multisig | `scripthash` | 1 | 3 | 122, tx 2 |
| 3 | Pay to script hash, of a P2WPKH script | `scripthash` | 1 | 4 | 122, tx 3 |
| 4 | Pay to a compressed public key, `02` | `pubkey` | 2 | 5 | 123, tx 1, input 0 |
| 5 | Pay to a compressed public key, `03` | `pubkey` | 3 | 6 | 123, tx 1, input 1 |
| 6 | Pay to an uncompressed public key, y even | `pubkey` | 4 | 7 | 123, tx 2 |
| 7 | Pay to an uncompressed public key, y odd | `pubkey` | 5 | 8 | 123, tx 3 |
| 8 | P2WPKH | `witness_v0_keyhash` | raw, 22 bytes | 9 | 124, tx 1 |
| 9 | P2WSH, 2-of-3 multisig | `witness_v0_scripthash` | raw, 34 bytes | 10 | 124, tx 2 |
| 10 | P2TR | `witness_v1_taproot` | raw, 34 bytes | 11 | 124, tx 3 |
| 11 | Bare 1-of-2 multisig | `multisig` | raw, 71 bytes | 12 | 125, tx 1 |
| 12 | `OP_TRUE` | `nonstandard` | raw, 1 byte | 13 | 125, tx 3, input 0 |
| 13 | Bare 1-of-4 multisig of uncompressed keys | `multisig` | raw, 267 bytes | 14 | 125, tx 2 |
| 14 | Pay to anchor (witness version 1, 2 bytes) | `anchor` | raw, 4 bytes | 15 | 125, tx 3, input 1 |
| 15 | Witness version 2, 32 bytes | `witness_unknown` | raw, 34 bytes | 16 | 125, tx 3, input 2 |
| 16 | Empty script | `nonstandard` | raw, 0 bytes | 17 | 125, tx 3, input 3 |
| 17 | Pay to script hash, 1-of-15 multisig | `scripthash` | 1 | none | 130, tx 1 |
| 18 | P2WSH, 1-of-15 multisig | `witness_v0_scripthash` | raw, 34 bytes | none | 130, tx 1; 215, tx 1 |

The 267 bytes of kind 13 pass 252, so the length of the script takes 3 bytes
in the block. The same holds for the input scripts that spend kind 17, and
for the witness items that spend kind 18.

Tx 1 of block 126 has 302 outputs. Output N pays kind N modulo 19 for N
below 100, and kind (N − 1) modulo 19 for N from 101 to 300. Output 100 is an
`OP_RETURN` output and output 301 is P2WPKH. Tx 1 of block 130 spends outputs
0 to 280 but output 100. So the undo record of block 130 holds each kind at
least 14 times, as outputs that are not coinbases. Outputs 281 to 301 are
never spent: at least one of each kind.

### Amounts

Outputs 0 to 24 of tx 1 of block 126 have these amounts, in satoshis, in this
order: 0, 1, 10, 100, 1,000, 10,000, 100,000, 1,000,000, 10,000,000,
100,000,000 (1 coin), 1,000,000,000 (10 coins), 2, 9, 99, 546, 200,000,000,
250,000,000, 2,500,000,000 (25 coins), 123,456,789, 100,000,001, 99,999,999,
12,345,678, 87,654,321, 4,294,967,295, 4,294,967,296. Input N of tx 1 of
block 130 spends output N, for N from 0 to 24. So these amounts are in the
undo record of block 130, in this order. The other 255 amounts of that record
are between 1,000 and 2,000,000 satoshis.

A coinbase pays 50 coins up to height 149 and 25 coins from height 150. The
coinbases of blocks 132 and 133 also claim the fees: 5,000,117,345 and
5,000,000,777 satoshis. The miner took these two blocks from its mempool. In
every other block the coinbase pays the subsidy alone, and the fees of the
block are lost.

### Blocks and transactions

| Height | Case |
|---|---|
| 0 | The first block of regtest. It has no undo record. |
| 22 | A block with no witness data at all, as before SegWit: its coinbase has no witness and no commitment output. Coinbase only. |
| 121 | A block with no witness data at all, with a transaction. Tx 1 has version 1 and lock time 120. Its output 2 is an `OP_RETURN` output with 15 bytes of data. |
| 122 to 125 | The spends of each kind of coinbase (table above). Tx 2 of block 124 has version 3. Tx 3 of block 125 has four inputs that need no signature. |
| 126 | Tx 1 has 302 outputs. Output 100 is an `OP_RETURN` output with 297 bytes of data: its script has 301 bytes. |
| 127 | Three transactions that spend one another in the same block. Tx 2 spends output 0 of tx 1. Tx 3 spends output 0 of tx 2 and output 1 of tx 1. |
| 128 | Tx 1 has 256 outputs and no witness. |
| 129 | A block with a coinbase only. So are 219 blocks of the main chain. All but blocks 0 and 22 have a witness in their coinbase. |
| 130 | Tx 1 has 280 inputs, of every kind and of every special amount. Some inputs have a witness and some have none. |
| 131 | A block of 256 transactions. The count takes 3 bytes in the block (`fd0001`) and in the undo record (`fdff00`). Tx 1, 3, 5… spend P2WPKH. Tx 2, 4, 6… spend pay to public key hash and have no witness. |
| 132 | A block from the mempool. Tx 3 spends output 0 of tx 1. The coinbase claims the fees. |
| 133 | A block from the mempool. The coinbase claims the fee. |
| 204 | Tx 1 spends the coinbases of heights 70 and 71, and two outputs of block 123 that pay to an uncompressed public key and are not coinbases. |
| 209 | Tx 1 has 255 inputs and no witness. Its output 1 is an `OP_RETURN` output with 80 bytes of data. |
| 215, 216 | Spends of outputs of blocks 124, 125 and 130. |

All the blocks not named in this file have a coinbase only. Their coinbases
pay, in turn, pay to public key hash, P2WPKH, P2TR, pay to script hash,
P2WSH and pay to a compressed public key. Most of them are never spent.

### Blocks out of height order

The recorder got these blocks in another order than their heights, after
their headers. A block file holds them in the order they came. An undo file
holds their records in height order, because the node connected them in that
order.

| Heights | Order in which the recorder got them | Block file |
|---|---|---|
| 30 to 32 | 32, 31, 30 | `blk00000.dat` |
| 60 to 65 | 61, 60, 65, 63, 64, 62 | `blk00000.dat` |
| 128 to 131 | 131, 130, 129, 128 | 131 in `blk00001.dat`; 130, 129, 128 in `blk00002.dat` |
| 214 to 217 | 217, 215, 216, 214 | `blk00003.dat` |

Block 131 is in a file with a lower number than blocks 128 to 130. So the
undo record of 131 is in `rev00001.dat`, and the node wrote it after the
records of 128 to 130 in `rev00002.dat`.

### Reorganisations and stale blocks

| Heights | What happened | Stale blocks |
|---|---|---|
| 40, 41 | Block 40 was connected. Two rival blocks 40 and 41 replaced it: a reorganisation of depth 1. Then blocks 41 and 42 came on the first block 40 and replaced the rivals: a reorganisation of depth 2. | 40 stale, 41 stale: connected |
| 50, 51 | Two blocks came when the main chain was at height 52. They had less work, so the node stored them and never connected them. | 50 stale, 51 stale: never connected |
| 205 to 208 | Three blocks with transactions were connected. Four blocks replaced them: a reorganisation of depth 3. | 205 stale, 206 stale, 207 stale: connected |
| 210, 211 | A block with a transaction was connected. Two blocks replaced it: a reorganisation of depth 1. | 210 stale: connected |
| 212 | A block with two transactions came when the main chain was at height 213. The node never connected it. | 212 stale: never connected |

All the blocks of the first two rows have a coinbase only.

- Block 40 of the main chain was connected twice. It has one undo record,
  written the first time. In `rev00000.dat` the records are in this order:
  40, 40 stale, 41 stale, 41, 42.
- Block 40 and block 40 stale have the same parent and spend nothing. So
  their undo records are the same bytes, checksum included. The same holds
  for block 210 and block 210 stale: tx 1 of each spends the same output,
  another way. The checksum of an undo record does not tell such blocks
  apart.
- Stale block 205 has two transactions after its coinbase. Tx 1 is also
  tx 1 of block 206 of the main chain. Tx 2 spends an output that tx 1 of
  block 205 of the main chain spends another way.
- Stale block 206 has two transactions after its coinbase. Tx 1 is also
  tx 1 of block 207 of the main chain. Tx 2 spends output 0 of tx 1 of block
  123, which the main chain never spends.
- Tx 1 of stale block 207 is also tx 2 of block 207 of the main chain.
- Stale block 212 spends, in tx 1, an output that tx 1 of block 212 of the
  main chain spends another way.

### Which block is in which file

| File | Blocks, in the order of the file |
|---|---|
| `blk00000.dat` | 0 to 29; 32, 31, 30; 33 to 40; 40 stale, 41 stale; 41 to 52; 50 stale, 51 stale; 53 to 59; 61, 60, 65, 63, 64, 62; 66 to 127 |
| `blk00001.dat` | 131 |
| `blk00002.dat` | 130, 129, 128; 132 to 149 |
| `blk00003.dat` | 150 to 204; 205 stale, 206 stale, 207 stale; 205 to 209; 210 stale; 210 to 213; 212 stale; 217, 215, 216, 214; 218 to 227 |
| `blk00004.dat` | 228 to 240, then 12,958 zero bytes |

| File | Undo records, in the order of the file |
|---|---|
| `rev00000.dat` | 1 to 40; 40 stale, 41 stale; 41 to 127 |
| `rev00001.dat` | 131 |
| `rev00002.dat` | 128 to 130; 132 to 149 |
| `rev00003.dat` | 150 to 204; 205 stale, 206 stale, 207 stale; 205 to 209; 210 stale; 210 to 227 |
| `rev00004.dat` | 228 to 240 |

## What the data does not hold

- A block file of the size of mainnet, or a block larger than 64 KiB.
- A data directory with no `xor.dat`, or with a key of zeros.
- Files of a pruned node.
- Two transactions with the same id (the two cases of 2010 on mainnet).
- A spent output of height 0: on every network the coinbase of the first
  block cannot be spent.
