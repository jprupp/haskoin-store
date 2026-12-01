#!/usr/bin/env python3
"""The address file of the regtest chain, from `chain.json` alone.

This program shares no code with the indexer. It writes the address file and
its table of first keys by the documented layouts
(`Haskoin.Indexer.Files.Address.Record` and `Haskoin.Indexer.Files.Sorted`),
and prints the numbers that the tests of step 4 of the first build write out
as literals (`test/Haskoin/Indexer/Build/AddressesSpec.hs`).

    python3 -B address_file.py                 print the numbers
    python3 -B address_file.py --write FOLDER  also write `addresses` and
                                               `addresses.keys` in FOLDER
    python3 -B address_file.py KEY ...         also print the record of each
                                               address key, given in hex

Python 3 standard library only.
"""

import collections
import hashlib
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
BLOCK = 4096
HISTORY_BLOCK = 1024


def vlq(n):
    """A number in groups of 7 bits, the most significant group first."""
    out = [n & 0x7F]
    n >>= 7
    while n:
        out.append(0x80 | (n & 0x7F))
        n >>= 7
    return bytes(reversed(out))


def address_key(script_hex):
    """The first 12 bytes of the SHA-256 of an output script."""
    return hashlib.sha256(bytes.fromhex(script_hex)).digest()[:12]


def read_chain(chain):
    """What each address key received and the transactions of its history."""
    funded = collections.defaultdict(list)  # key -> (tx, position, amount, outpoint)
    history = collections.defaultdict(set)  # key -> transaction numbers
    spends = collections.defaultdict(int)  # key -> inputs that spend from it
    owner = {}  # outpoint -> key, or None for an output without an address
    spent = set()
    number = 0
    for block in chain:
        position = 0
        for tx in block["transactions"]:
            for vin in tx["inputs"]:
                if vin.get("txid") is None:
                    continue
                outpoint = (vin["txid"], vin["vout"])
                spent.add(outpoint)
                if owner[outpoint] is not None:
                    history[owner[outpoint]].add(number)
                    spends[owner[outpoint]] += 1
            for vout, out in enumerate(tx["outputs"]):
                key = None
                if out.get("address") is not None:
                    key = address_key(out["script"])
                    funded[key].append((number, position, out["amount"], (tx["txid"], vout)))
                    history[key].add(number)
                owner[(tx["txid"], vout)] = key
                position += 1
            number += 1
    return funded, history, spends, spent, len(owner), number


def record(key, fundings, txs, spent):
    """The record of an address: its start, its unspent outputs, its history."""
    unspent = sorted((f for f in fundings if f[3] not in spent), key=lambda f: (-f[0], f[1]))
    txs = sorted(txs, reverse=True)
    body = vlq(len(txs)) + vlq(len(unspent)) + vlq(sum(f[2] for f in fundings))
    if unspent:
        body += vlq(sum(f[2] for f in unspent))
    for tx, position, amount, _ in unspent:
        body += tx.to_bytes(4, "big") + position.to_bytes(4, "big") + amount.to_bytes(8, "big")
    # Blocks of 1,024 numbers counted from the oldest: the newest block is
    # the one that can have fewer
    first = (len(txs) - 1) % HISTORY_BLOCK + 1
    blocks = [txs[:first]] + [txs[i : i + HISTORY_BLOCK] for i in range(first, len(txs), HISTORY_BLOCK)]
    encoded = [b[0].to_bytes(4, "big") + b"".join(vlq(a - c) for a, c in zip(b, b[1:])) for b in blocks]
    if len(blocks) > 1:
        for b, e in zip(blocks, encoded):
            body += b[0].to_bytes(4, "big") + len(e).to_bytes(2, "big")
    body += b"".join(encoded)
    return key + vlq(len(body)) + body


def first_keys(keys, records):
    """The table: a block starts at a record that would end past 4,096 bytes."""
    table, offset, start = b"", 0, 0
    for key, bytes_ in zip(keys, records):
        if offset == 0 or offset + len(bytes_) - start > BLOCK:
            table += key + offset.to_bytes(6, "big")
            start = offset
        offset += len(bytes_)
    return table


def main():
    chain = json.load(open(HERE / "chain.json"))
    funded, history, spends, spent, outputs, txs = read_chain(chain)
    keys = sorted(funded)
    records = [record(key, funded[key], history[key], spent) for key in keys]
    data = b"".join(records)
    table = first_keys(keys, records)
    unspent = [f for key in keys for f in funded[key] if f[3] not in spent]
    print("chain:", len(chain), "blocks,", txs, "transactions,", outputs, "outputs")
    print("addresses:", len(keys))
    print("file:", len(data), "bytes, SHA-256", hashlib.sha256(data).hexdigest())
    print("table:", len(table), "bytes,", table.hex())
    print("funding records:", sum(len(f) for f in funded.values()))
    print("history records:", sum(spends.values()))
    print("transactions of the histories:", sum(len(h) for h in history.values()))
    print("unspent outputs:", len(unspent), "balance:", sum(f[2] for f in unspent))
    print("received:", sum(f[2] for key in keys for f in funded[key]))
    for buckets in (1, 4, 7):
        fundings, histories = [0] * buckets, [0] * buckets
        for key in keys:
            bucket = int.from_bytes(key[:4], "big") * buckets >> 32
            fundings[bucket] += len(funded[key])
            histories[bucket] += spends[key]
        print(buckets, "buckets: funding records", fundings, "history records", histories)
    arguments = sys.argv[1:]
    if arguments[:1] == ["--write"]:
        folder = pathlib.Path(arguments[1])
        (folder / "addresses").write_bytes(data)
        (folder / "addresses.keys").write_bytes(table)
        arguments = arguments[2:]
    for wanted in arguments:
        key = bytes.fromhex(wanted)
        print(wanted, "record:", record(key, funded[key], history[key], spent).hex())
        print("  transactions:", sorted(history[key], reverse=True))
        print("  funding records (transaction, position, amount, unspent):", [(f[0], f[1], f[2], f[3] not in spent) for f in funded[key]])


if __name__ == "__main__":
    main()
