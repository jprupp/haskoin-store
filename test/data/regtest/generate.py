#!/usr/bin/env python3
"""Make the regtest test data of haskoin-indexer with a real Bitcoin Core node.

Two regtest nodes run in a temporary folder, with no connection to any peer:

- the miner makes every block and signs every transaction. Its files are
  thrown away;
- the recorder only receives the blocks, by `submitheader` and `submitblock`,
  as a node receives them from its peers. Its block files, undo files and
  `xor.dat` are the test data, and it describes the chain by RPC.

The script then reads the files back and checks them against what the
recorder said (see `verify`).

    python3 generate.py            make everything again, then check it
    python3 generate.py --check    only check the files that are here

Python 3 standard library only. The README beside this script says what the
chain holds.
"""

import argparse
import base64
import dataclasses
import decimal
import hashlib
import http.client
import json
import pathlib
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
BTC = 100_000_000
REGTEST_MAGIC = bytes.fromhex("fabfb5da")
REGTEST_TARGET = 0x7FFFFF << (8 * (0x20 - 3))  # the target of nBits 0x207fffff
FIRST_BLOCK_TIME = 1_750_000_000  # the clock of both nodes starts here
BLOCK_INTERVAL = 600
COINBASE_MATURITY = 100


# --------------------------------------------------------------------------
# Bytes: hashes, integers, scripts
# --------------------------------------------------------------------------


def sha256d(data):
    return hashlib.sha256(hashlib.sha256(data).digest()).digest()


def shown(digest):
    """A hash as the node prints it: the bytes in reverse order, in hex."""
    return digest[::-1].hex()


def unshown(text):
    return bytes.fromhex(text)[::-1]


def base58check(payload):
    data = payload + sha256d(payload)[:4]
    number, text = int.from_bytes(data, "big"), ""
    while number:
        number, digit = divmod(number, 58)
        text = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"[digit] + text
    return "1" * (len(data) - len(data.lstrip(b"\0"))) + text


def compact_size(number):
    if number < 0xFD:
        return bytes([number])
    if number <= 0xFFFF:
        return b"\xfd" + struct.pack("<H", number)
    if number <= 0xFFFFFFFF:
        return b"\xfe" + struct.pack("<I", number)
    return b"\xff" + struct.pack("<Q", number)


def with_size(data):
    return compact_size(len(data)) + data


class Reader:
    """Reads the fields of a serialised value one after the other."""

    def __init__(self, data):
        self.data, self.pos = data, 0

    def take(self, count):
        if self.pos + count > len(self.data):
            raise ValueError("read past the end")
        self.pos += count
        return self.data[self.pos - count : self.pos]

    def integer(self, width):
        return int.from_bytes(self.take(width), "little")

    def compact_size(self):
        first = self.integer(1)
        return first if first < 0xFD else self.integer({0xFD: 2, 0xFE: 4, 0xFF: 8}[first])

    def sized(self):
        return self.take(self.compact_size())

    def core_varint(self):
        """The VARINT of Bitcoin Core's serialize.h, which the undo data uses."""
        number = 0
        while True:
            byte = self.integer(1)
            number = (number << 7) | (byte & 0x7F)
            if not byte & 0x80:
                return number
            number += 1

    def at_end(self):
        return self.pos == len(self.data)


OP_TRUE = b"\x51"
OP_RETURN = b"\x6a"
OP_CHECKSIG = b"\xac"
OP_CHECKMULTISIG = b"\xae"
WITNESS_COMMITMENT = bytes.fromhex("6a24aa21a9ed")


def push(data):
    """The script that pushes `data` on the stack."""
    if len(data) < 0x4C:
        return bytes([len(data)]) + data
    if len(data) <= 0xFF:
        return b"\x4c" + bytes([len(data)]) + data
    return b"\x4d" + struct.pack("<H", len(data)) + data


def small_number(number):
    return bytes([0x50 + number])  # OP_1 to OP_16


def multisig_script(needed, pubkeys):
    keys = b"".join(push(pubkey) for pubkey in pubkeys)
    return small_number(needed) + keys + small_number(len(pubkeys)) + OP_CHECKMULTISIG


# --------------------------------------------------------------------------
# Transactions and blocks
# --------------------------------------------------------------------------


@dataclasses.dataclass
class TxIn:
    txid: str
    vout: int
    script_sig: bytes = b""
    sequence: int = 0xFFFFFFFF
    witness: list = dataclasses.field(default_factory=list)


@dataclasses.dataclass
class TxOut:
    amount: int
    script: bytes


@dataclasses.dataclass
class Tx:
    version: int
    inputs: list
    outputs: list
    locktime: int = 0

    def has_witness(self):
        return any(txin.witness for txin in self.inputs)

    def serialize(self, witness=True):
        witness = witness and self.has_witness()
        parts = [struct.pack("<i", self.version), b"\x00\x01" if witness else b""]
        parts.append(compact_size(len(self.inputs)))
        for txin in self.inputs:
            parts += [unshown(txin.txid), struct.pack("<I", txin.vout)]
            parts += [with_size(txin.script_sig), struct.pack("<I", txin.sequence)]
        parts.append(compact_size(len(self.outputs)))
        for txout in self.outputs:
            parts += [struct.pack("<q", txout.amount), with_size(txout.script)]
        if witness:
            for txin in self.inputs:
                parts.append(compact_size(len(txin.witness)))
                parts += [with_size(item) for item in txin.witness]
        parts.append(struct.pack("<I", self.locktime))
        return b"".join(parts)

    def hex(self):
        return self.serialize().hex()

    def txid(self):
        return shown(sha256d(self.serialize(witness=False)))

    def wtxid(self):
        return shown(sha256d(self.serialize()))

    def weight(self):
        return 3 * len(self.serialize(witness=False)) + len(self.serialize())

    @staticmethod
    def read(reader):
        version = int.from_bytes(reader.take(4), "little", signed=True)
        count = reader.compact_size()
        segwit = count == 0  # the marker byte, where a count of inputs would be
        if segwit:
            if reader.integer(1) != 1:
                raise ValueError("unknown transaction flag")
            count = reader.compact_size()
        inputs = []
        for _ in range(count):
            txid, vout = shown(reader.take(32)), reader.integer(4)
            inputs.append(TxIn(txid, vout, reader.sized(), reader.integer(4)))
        outputs = [TxOut(reader.integer(8), reader.sized()) for _ in range(reader.compact_size())]
        if segwit:
            for txin in inputs:
                txin.witness = [reader.sized() for _ in range(reader.compact_size())]
        return Tx(version, inputs, outputs, reader.integer(4))

    @staticmethod
    def parse(data):
        reader = Reader(data)
        tx = Tx.read(reader)
        if not reader.at_end():
            raise ValueError("bytes left after the transaction")
        return tx


@dataclasses.dataclass
class Block:
    header: bytes
    txs: list

    def hash(self):
        return shown(sha256d(self.header))

    def previous(self):
        return shown(self.header[4:36])

    def serialize(self):
        return self.header + compact_size(len(self.txs)) + b"".join(tx.serialize() for tx in self.txs)

    def weight(self):
        return 4 * (80 + len(compact_size(len(self.txs)))) + sum(tx.weight() for tx in self.txs)

    @staticmethod
    def parse(data):
        reader = Reader(data)
        header = reader.take(80)
        block = Block(header, [Tx.read(reader) for _ in range(reader.compact_size())])
        if not reader.at_end():
            raise ValueError("bytes left after the block")
        return block


def merkle_root(txids):
    row = [unshown(txid) for txid in txids]
    while len(row) > 1:
        if len(row) % 2:
            row.append(row[-1])
        row = [sha256d(row[i] + row[i + 1]) for i in range(0, len(row), 2)]
    return row[0]


def with_proof_of_work(header):
    """The header with the first nonce that meets the regtest target."""
    for nonce in range(1 << 32):
        candidate = header[:76] + struct.pack("<I", nonce)
        if int.from_bytes(sha256d(candidate), "little") <= REGTEST_TARGET:
            return candidate
    raise ValueError("no nonce found")


def sealed(block):
    """The block with the header that fits its transactions after a change to its coinbase."""
    root = merkle_root([tx.txid() for tx in block.txs])
    return Block(with_proof_of_work(block.header[:36] + root + block.header[68:]), block.txs)


def without_witness_data(block):
    """The same block as a node made it before SegWit.

    The miner always adds a witness and a witness commitment to its coinbase.
    A block whose transactions have no witness is valid without them, and is
    then serialised in the old format from start to end.
    """
    if any(tx.has_witness() for tx in block.txs[1:]):
        raise ValueError("a transaction of this block has a witness")
    coinbase = block.txs[0]
    coinbase.inputs[0].witness = []
    coinbase.outputs = [out for out in coinbase.outputs if not out.script.startswith(WITNESS_COMMITMENT)]
    return sealed(block)


def paying_to(block, script):
    """The same block with a coinbase that pays to `script`."""
    block.txs[0].outputs[0].script = script
    return sealed(block)


# --------------------------------------------------------------------------
# A Bitcoin Core node
# --------------------------------------------------------------------------


class RpcError(Exception):
    pass


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def to_satoshis(amount):
    """An amount of the node, in decimal coins, as an exact count of satoshis."""
    satoshis = decimal.Decimal(amount) * BTC
    if satoshis != satoshis.to_integral_value():
        raise ValueError(f"{amount} is not a whole number of satoshis")
    return int(satoshis)


def to_coins(satoshis):
    """A count of satoshis as the decimal string that the RPC takes."""
    return f"{satoshis // BTC}.{satoshis % BTC:08d}"


class Node:
    """A regtest `bitcoind` of our own, in its own data directory.

    It listens to no peer and connects to none. Its RPC port is a free port
    of the loopback interface, and each call carries the cookie of its own
    data directory, so a call can reach no other node.
    """

    def __init__(self, bitcoind, datadir, *options):
        datadir.mkdir(parents=True)
        self.datadir, self.port = datadir, free_port()
        command = [bitcoind, "-regtest", f"-datadir={datadir}", f"-rpcport={self.port}"]
        command += ["-listen=0", "-connect=0", "-dnsseed=0", "-fixedseeds=0", "-disablewallet"]
        # no port asked of the router (NAT-PMP, PCP) and no onion service,
        # as every node of the tests ('quietNetwork' of the integration
        # tests): -listen=0 turns them off too, and these say it
        command += ["-natpmp=0", "-listenonion=0"]
        command += ["-server=1", "-printtoconsole=0", *options]
        self.process = subprocess.Popen(command)
        try:
            self._wait_until_ready()
        except BaseException:
            self.stop()  # never leave a node running
            raise

    def _wait_until_ready(self):
        deadline = time.monotonic() + 120
        while True:
            if self.process.poll() is not None:
                raise RuntimeError(f"bitcoind stopped at once: see {self.datadir}/regtest/debug.log")
            try:
                return self.call("getblockcount")
            except (OSError, RpcError):
                if time.monotonic() > deadline:
                    raise
                time.sleep(0.2)

    def call(self, method, *params):
        cookie = (self.datadir / "regtest" / ".cookie").read_bytes()
        headers = {"Authorization": "Basic " + base64.b64encode(cookie).decode()}
        body = json.dumps({"jsonrpc": "1.0", "id": 0, "method": method, "params": params})
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=300)
        try:
            connection.request("POST", "/", body, headers)
            text = connection.getresponse().read()
        finally:
            connection.close()
        try:
            # Amounts stay exact decimals: never a binary floating point number.
            reply = json.loads(text, parse_float=decimal.Decimal)
        except ValueError:
            raise RpcError(f"{method}: {text[:200]!r}") from None
        if reply["error"] is not None:
            raise RpcError(f"{method}: {reply['error']}")
        return reply["result"]

    def __getattr__(self, method):
        return lambda *params: self.call(method, *params)

    def stop(self):
        if self.process.poll() is None:
            try:
                self.call("stop")
                self.process.wait(timeout=120)
            except (OSError, RpcError, subprocess.TimeoutExpired):
                self.process.kill()
                self.process.wait()


# --------------------------------------------------------------------------
# Keys, kinds of output, and transactions that spend them
# --------------------------------------------------------------------------


@dataclasses.dataclass(frozen=True)
class Key:
    wif: str
    pubkey: bytes


@dataclasses.dataclass(frozen=True)
class Lock:
    """One kind of output script, with what it takes to spend it."""

    kind: str
    script: bytes
    keys: tuple = ()  # the private keys that sign, in WIF
    redeem_script: bytes = None
    witness_script: bytes = None
    script_sig: bytes = b""  # for a script that anyone can spend


@dataclasses.dataclass(frozen=True)
class Coin:
    """An output that the scenario can spend."""

    txid: str
    vout: int
    amount: int
    lock: Lock


def total(coins):
    return sum(coin.amount for coin in coins)


class Kit:
    """The keys and the kinds of output of the scenario.

    The private keys are hashes of fixed texts, so each run makes the same
    scripts. The node derives each public key, address and signature: this
    script holds no elliptic curve code.
    """

    def __init__(self, node):
        self.node, self.keys_made = node, 0
        a, b = self.key(), self.key()
        even, odd = self.key(odd=False), self.key(odd=True)
        long_even, long_odd = self.key(False, odd=False), self.key(False, odd=True)
        three = [self.key() for _ in range(3)]
        fifteen = [self.key() for _ in range(15)]
        long_four = [long_even, long_odd, self.key(False), self.key(False)]
        taproot = self.key(odd=False)
        future_program = hashlib.sha256(b"haskoin-indexer: a witness program of version 2").digest()

        self.pkh_a = self.pkh("p2pkh", a)
        self.pkh_b = self.pkh("p2pkh", b)
        self.pkh_long = self.pkh("p2pkh of an uncompressed key", long_even)
        self.sh_multisig = self.sh_multisig_of("p2sh, 2-of-3 multisig", 2, three)
        self.sh_wpkh = self.sh_wpkh_of("p2sh-p2wpkh", b)
        self.pk_even = self.pk("p2pk, compressed key 02", even)
        self.pk_odd = self.pk("p2pk, compressed key 03", odd)
        self.pk_long_even = self.pk("p2pk, uncompressed key, y even", long_even)
        self.pk_long_odd = self.pk("p2pk, uncompressed key, y odd", long_odd)
        self.wpkh_a = self.wpkh("p2wpkh", a)
        self.wpkh_b = self.wpkh("p2wpkh", b)
        self.wsh_multisig = self.wsh_multisig_of("p2wsh, 2-of-3 multisig", 2, three)
        self.tr = self.rawtr("p2tr", taproot)
        self.multisig = self.bare_multisig("bare 1-of-2 multisig, 71 bytes", 1, three[:2])
        self.multisig_long = self.bare_multisig("bare 1-of-4 multisig of uncompressed keys, 267 bytes", 1, long_four)
        self.op_true = Lock("OP_TRUE, 1 byte", OP_TRUE)
        self.anchor = Lock("pay to anchor (witness v1, 2 bytes)", bytes.fromhex("51024e73"))
        self.future = Lock("witness v2 program, 32 bytes", b"\x52" + push(future_program))
        self.empty = Lock("empty script", b"", script_sig=OP_TRUE)
        self.sh_multisig_15 = self.sh_multisig_of("p2sh, 1-of-15 multisig", 1, fifteen)
        self.wsh_multisig_15 = self.wsh_multisig_of("p2wsh, 1-of-15 multisig", 1, fifteen)

        # One coinbase pays each of these, at heights 1 to 17 in this order.
        self.coinbase_kinds = [
            self.pkh_a, self.pkh_long, self.sh_multisig, self.sh_wpkh,
            self.pk_even, self.pk_odd, self.pk_long_even, self.pk_long_odd,
            self.wpkh_a, self.wsh_multisig, self.tr, self.multisig, self.op_true,
            self.multisig_long, self.anchor, self.future, self.empty,
        ]  # fmt: skip
        self.every_kind = self.coinbase_kinds + [self.sh_multisig_15, self.wsh_multisig_15]
        # The other coinbases pay these in turn.
        self.usual_kinds = [self.pkh_a, self.wpkh_a, self.tr, self.sh_wpkh, self.wsh_multisig, self.pk_even]

    def key(self, compressed=True, odd=None):
        """The next key, or the next one whose public key has the parity asked."""
        while True:
            secret = hashlib.sha256(b"haskoin-indexer regtest key %d" % self.keys_made).digest()
            self.keys_made += 1
            wif = base58check(b"\xef" + secret + (b"\x01" if compressed else b""))
            described = self.node.getdescriptorinfo(f"pk({wif})")["descriptor"]
            pubkey = bytes.fromhex(re.fullmatch(r"pk\(([0-9a-f]+)\)#\w+", described).group(1))
            if len(pubkey) != (33 if compressed else 65):
                raise ValueError("the node gave a public key of another form")
            if odd is None or odd == bool(pubkey[-1] & 1 if not compressed else pubkey[0] == 3):
                return Key(wif, pubkey)

    def _from_descriptor(self, kind, descriptor, keys, **scripts):
        """A lock whose script the node derives from a descriptor with an address."""
        checked = self.node.getdescriptorinfo(descriptor)["descriptor"]
        [address] = self.node.deriveaddresses(checked)
        script = bytes.fromhex(self.node.validateaddress(address)["scriptPubKey"])
        return Lock(kind, script, tuple(key.wif for key in keys), **scripts)

    def pkh(self, kind, key):
        return self._from_descriptor(kind, f"pkh({key.pubkey.hex()})", [key])

    def wpkh(self, kind, key):
        return self._from_descriptor(kind, f"wpkh({key.pubkey.hex()})", [key])

    def sh_wpkh_of(self, kind, key):
        redeem = self.wpkh(kind, key).script
        return self._from_descriptor(kind, f"sh(wpkh({key.pubkey.hex()}))", [key], redeem_script=redeem)

    def rawtr(self, kind, key):
        # The output key is the public key itself, with no tweak: the node
        # signs for it with the private key alone.
        return self._from_descriptor(kind, f"rawtr({key.pubkey[1:].hex()})", [key])

    def _multi(self, needed, keys):
        return f"multi({needed},{','.join(key.pubkey.hex() for key in keys)})"

    def sh_multisig_of(self, kind, needed, keys):
        redeem = multisig_script(needed, [key.pubkey for key in keys])
        return self._from_descriptor(kind, f"sh({self._multi(needed, keys)})", keys[:needed], redeem_script=redeem)

    def wsh_multisig_of(self, kind, needed, keys):
        script = multisig_script(needed, [key.pubkey for key in keys])
        return self._from_descriptor(kind, f"wsh({self._multi(needed, keys)})", keys[:needed], witness_script=script)

    def pk(self, kind, key):
        return Lock(kind, push(key.pubkey) + OP_CHECKSIG, (key.wif,))

    def bare_multisig(self, kind, needed, keys):
        script = multisig_script(needed, [key.pubkey for key in keys])
        return Lock(kind, script, tuple(key.wif for key in keys[:needed]))

    def data(self, payload):
        return Lock("OP_RETURN data", OP_RETURN + push(payload))

    def pay(self, coins, outputs, version=2, locktime=0, sequence=0xFFFFFFFF):
        """A signed transaction that spends `coins`, and its outputs as coins.

        `outputs` is a list of (amount, lock). The fee is what is left over.
        """
        if total(coins) < sum(amount for amount, _ in outputs):
            raise ValueError("the outputs are worth more than the inputs")
        inputs = [TxIn(coin.txid, coin.vout, sequence=sequence) for coin in coins]
        tx = Tx(version, inputs, [TxOut(amount, lock.script) for amount, lock in outputs], locktime)
        tx = self._signed(tx, coins)
        txid = tx.txid()
        return tx, [Coin(txid, vout, amount, lock) for vout, (amount, lock) in enumerate(outputs)]

    def _signed(self, tx, coins):
        keys = sorted({wif for coin in coins for wif in coin.lock.keys})
        if keys:
            # The RPC refuses an empty script: the node then looks for that
            # output in its own chain, where it must be.
            spent = [self._spent(coin) for coin in coins if coin.lock.script]
            result = self.node.signrawtransactionwithkey(tx.hex(), keys, spent)
            tx = Tx.parse(bytes.fromhex(result["hex"]))
            keyless = {(coin.txid, coin.vout) for coin in coins if not coin.lock.keys}
            failures = [e for e in result.get("errors", []) if (e["txid"], e["vout"]) not in keyless]
            if failures:
                raise RuntimeError(f"the node could not sign: {failures}")
        for txin, coin in zip(tx.inputs, coins):
            if not coin.lock.keys:
                txin.script_sig, txin.witness = coin.lock.script_sig, []
        return tx

    @staticmethod
    def _spent(coin):
        """What `signrawtransactionwithkey` must know of a spent output."""
        spent = {"txid": coin.txid, "vout": coin.vout, "amount": to_coins(coin.amount)}
        spent["scriptPubKey"] = coin.lock.script.hex()
        if coin.lock.redeem_script is not None:
            spent["redeemScript"] = coin.lock.redeem_script.hex()
        if coin.lock.witness_script is not None:
            spent["witnessScript"] = coin.lock.witness_script.hex()
        return spent


# --------------------------------------------------------------------------
# The two nodes: mine on one, deliver to the other
# --------------------------------------------------------------------------


@dataclasses.dataclass(frozen=True)
class Mined:
    """A block of the miner."""

    hash: str
    height: int
    previous: str
    raw: bytes
    coinbase: Coin  # its first output


class Chain:
    """Mines blocks on the miner and delivers them to the recorder.

    The miner can leave its best chain for another branch (`checkout`), so
    the scenario can make competing blocks. The recorder gets every block the
    way a node gets it from a peer, and is never told which one is valid.
    """

    def __init__(self, miner, recorder, kit):
        self.miner, self.recorder, self.kit = miner, recorder, kit
        self.time = FIRST_BLOCK_TIME
        genesis_hash = miner.getblockhash(0)
        genesis = Mined(genesis_hash, 0, None, bytes.fromhex(miner.getblock(genesis_hash, 0)), None)
        self.blocks = {genesis.hash: genesis}
        self.tip = genesis  # of the miner
        self.coinbase = {}  # height -> coinbase coin, for the blocks mined as the main chain
        self.delivered = []  # hashes, in the order the recorder got the blocks
        self.connected = [genesis.hash]  # hashes, in the order the recorder first connected them
        self.cases = []  # (heights, text): where each special case is

    def case(self, text, *blocks):
        self.cases.append((sorted({block.height for block in blocks}), text))

    def mine(self, lock=None, txs=(), main=True, old_format=False, from_mempool=False):
        """One more block on the miner's tip. The recorder does not get it yet.

        The miner puts `txs` in the block in this order, and its coinbase then
        claims no fee. With `from_mempool`, the miner takes them from its
        mempool as a real miner does: it orders them, and claims their fees.
        """
        self.time += BLOCK_INTERVAL
        self.miner.setmocktime(self.time)
        height = self.tip.height + 1
        lock = lock or self.kit.usual_kinds[height % len(self.kit.usual_kinds)]
        block = self._from_mempool(lock, txs) if from_mempool else self._with(lock, txs, old_format)
        coinbase = Coin(block.txs[0].txid(), 0, block.txs[0].outputs[0].amount, lock)
        mined = Mined(block.hash(), height, block.previous(), block.serialize(), coinbase)
        if self.miner.getbestblockhash() != mined.hash or mined.previous != self.tip.hash:
            raise RuntimeError("the new block is not the tip of the miner")
        self.blocks[mined.hash] = self.tip = mined
        if main:
            self.coinbase[height] = coinbase
        return mined

    def _with(self, lock, txs, old_format):
        """A block of the miner with exactly `txs`, in this order."""
        # The node has no descriptor for an empty script: it pays to a
        # placeholder, and the script is changed in the block it returns.
        payout = f"raw({(lock.script or OP_TRUE).hex()})"
        made = self.miner.generateblock(payout, [tx.hex() for tx in txs], False)
        block = Block.parse(bytes.fromhex(made["hex"]))
        if not lock.script:
            block = paying_to(block, lock.script)
        if old_format:
            block = without_witness_data(block)
        refusal = self.miner.submitblock(block.serialize().hex())
        if refusal is not None:
            raise RuntimeError(f"the miner refused its block: {refusal}")
        return block

    def _from_mempool(self, lock, txs):
        """A block that the miner builds from its mempool, which must hold `txs` alone."""
        for tx in txs:
            self.miner.sendrawtransaction(tx.hex(), 0)  # 0: no limit on the fee
        [block_hash] = self.miner.generatetodescriptor(1, f"raw({lock.script.hex()})")
        block = Block.parse(bytes.fromhex(self.miner.getblock(block_hash, 0)))
        if sorted(tx.txid() for tx in block.txs[1:]) != sorted(tx.txid() for tx in txs):
            raise RuntimeError("the miner did not take exactly the transactions given")
        return block

    def checkout(self, target):
        """Make `target`, a block mined before, the tip of the miner again."""
        here, there, left = self.tip, target, None
        while here.hash != there.hash:  # walk both back to the block they share
            if here.height >= there.height:
                left, here = here, self.blocks[here.previous]
            else:
                there = self.blocks[there.previous]
        if left is not None:
            self.miner.invalidateblock(left.hash)
        if target.hash != here.hash:
            self.miner.reconsiderblock(target.hash)
        if self.miner.getbestblockhash() != target.hash:
            raise RuntimeError("the miner did not move to the block asked")
        self.tip = target

    def announce(self, blocks):
        """Give the recorder the headers alone, as a peer does before the blocks."""
        for block in blocks:
            self.recorder.submitheader(block.raw[:80].hex())

    def deliver(self, blocks):
        """Give the recorder the blocks, in this order."""
        for block in blocks:
            self.recorder.setmocktime(self.time)
            answer = self.recorder.submitblock(block.raw.hex())
            if answer not in (None, "inconclusive"):  # inconclusive: stored, not connected
                raise RuntimeError(f"the recorder refused block {block.height}: {answer}")
            self.delivered.append(block.hash)
            self._note_connected()

    def _note_connected(self):
        """Record the blocks that just joined the best chain of the recorder."""
        fresh, cursor = [], self.recorder.getbestblockhash()
        while cursor not in self.connected:
            fresh.append(cursor)
            cursor = self.blocks[cursor].previous
        self.connected += reversed(fresh)

    def extend(self, lock=None, txs=(), **how):
        """Mine one block of the main chain and deliver it."""
        block = self.mine(lock, txs, **how)
        self.deliver([block])
        return block

    def fill_to(self, height):
        """Mine and deliver blocks with a coinbase only, up to `height`."""
        while self.tip.height < height:
            self.extend()

    def mature(self, height):
        """The coinbase of the main chain at `height`, checked as spendable in the next block."""
        if self.tip.height + 1 - height < COINBASE_MATURITY:
            raise ValueError(f"the coinbase of block {height} is not mature")
        return self.coinbase[height]


# --------------------------------------------------------------------------
# The scenario: what the chain holds
# --------------------------------------------------------------------------


SPECIAL_AMOUNTS = [  # one for each path of the amount compression of the undo data, and more
    0, *(10**exponent for exponent in range(10)),  # 1 satoshi to 10 coins
    2, 9, 99, 546, 2 * BTC, 25 * BTC // 10, 25 * BTC, 123_456_789, 100_000_001, 99_999_999,
    12_345_678, 87_654_321, 0xFFFFFFFF, 0x100000000,
]  # fmt: skip
FEE = 10_000


class Scenario:
    """The chain of the test data, step by step. The README lists the same cases."""

    def __init__(self, chain, kit):
        self.chain, self.kit = chain, kit
        self.kept = {}  # outputs that a later step spends, by name

    def run(self):
        self.coinbase_of_every_kind()  # heights 1 to 22
        self.early_disorder_and_stale_blocks()  # heights 23 to 65
        self.chain.fill_to(120)  # the coinbases of the first step are mature
        self.spends_of_every_kind()  # heights 121 to 125
        self.large_transactions()  # heights 126 to 131
        self.blocks_from_the_mempool()  # heights 132 and 133
        self.chain.fill_to(203)
        self.stale_blocks_with_transactions()  # heights 204 to 213
        self.late_disorder()  # heights 214 to 217
        self.chain.fill_to(240)

    def coinbase_of_every_kind(self):
        chain, k = self.chain, self.kit
        for lock in k.coinbase_kinds:
            chain.case(f"coinbase pays: {lock.kind}", chain.extend(lock))
        chain.fill_to(21)
        block = chain.extend(k.pkh_a, old_format=True)
        chain.case("block with no witness data at all, coinbase only", block)

    def early_disorder_and_stale_blocks(self):
        """Blocks with a coinbase only: out of order, replaced, never connected."""
        chain, k = self.chain, self.kit
        chain.fill_to(29)
        group = [chain.mine() for _ in range(3)]
        chain.announce(group)
        chain.deliver(reversed(group))
        chain.case("blocks received in the order 32, 31, 30", *group)

        chain.fill_to(39)
        fork = chain.tip
        first = chain.extend(k.pkh_a)
        chain.checkout(fork)
        rivals = [chain.mine(k.pkh_b, main=False) for _ in range(2)]
        chain.deliver(rivals)  # depth 1: the rivals replace `first`
        chain.checkout(first)
        back = [chain.mine(k.wpkh_a) for _ in range(2)]
        chain.deliver(back)  # depth 2: `first` is connected a second time
        chain.case("stale blocks that replaced block 40 (reorganisation of depth 1), then were replaced", *rivals)
        chain.case("block connected, replaced, then connected again: it has one undo record", first)
        chain.case("blocks that replaced the stale blocks 40 and 41 (reorganisation of depth 2)", *back)

        chain.fill_to(52)
        main_tip = chain.tip
        chain.checkout(chain.blocks[chain.recorder.getblockhash(49)])
        unused = [chain.mine(k.pkh_b, main=False) for _ in range(2)]
        chain.deliver(unused)  # less work than the best chain: stored only
        chain.checkout(main_tip)
        chain.case("stale blocks received and never connected, coinbase only", *unused)

        chain.fill_to(59)
        group = [chain.mine() for _ in range(6)]
        chain.announce(group)
        chain.deliver([group[i] for i in (1, 0, 5, 3, 4, 2)])
        chain.case("blocks received in the order 61, 60, 65, 63, 64, 62", *group)

    def spends_of_every_kind(self):
        """Each coinbase of heights 1 to 17 is spent, so the undo files hold each kind."""
        chain, k, cb, kept = self.chain, self.kit, self.chain.mature, self.kept
        old, _ = k.pay(
            [cb(1)],
            [(10 * BTC, k.pkh_b), (1 * BTC, k.pk_even), (0, k.data(b"haskoin-indexer")),
             (150_000_000, k.multisig), (2 * BTC, k.sh_multisig), (3_549_990_000, k.pkh_a)],
            version=1, locktime=120, sequence=0xFFFFFFFE,
        )  # fmt: skip
        block = chain.extend(k.pkh_a, [old], old_format=True)
        chain.case("block with no witness data at all, with a transaction (version 1, lock time 120)", block)
        chain.case("spends a coinbase p2pkh; makes an OP_RETURN output of 15 bytes", block)

        t1, (kept["wpkh"],) = k.pay([cb(2)], [(50 * BTC - FEE, k.wpkh_a)])
        t2, (kept["tr"], kept["wsh"]) = k.pay([cb(3)], [(30 * BTC, k.tr), (20 * BTC - FEE, k.wsh_multisig)])
        t3, (kept["pool 1"], kept["pool 2"]) = k.pay([cb(4)], [(25 * BTC, k.pkh_a), (25 * BTC - FEE, k.wpkh_b)])
        block = chain.extend(txs=[t1, t2, t3])
        chain.case("spends coinbases: p2pkh of an uncompressed key, p2sh multisig, p2sh-p2wpkh", block)

        t1, (kept["sh-wpkh"],) = k.pay([cb(5), cb(6)], [(100 * BTC - FEE, k.sh_wpkh)])
        t2, (kept["pk long odd"],) = k.pay([cb(7)], [(50 * BTC - FEE, k.pk_long_odd)])
        t3, (kept["pk long even"],) = k.pay([cb(8)], [(50 * BTC - FEE, k.pk_long_even)])
        block = chain.extend(txs=[t1, t2, t3])
        chain.case("spends coinbases: p2pk with keys 02 and 03 (one transaction), uncompressed y even, y odd", block)

        t1, (kept["pkh"], _) = k.pay([cb(9)], [(20 * BTC, k.pkh_b), (30 * BTC - FEE, k.wpkh_a)])
        t2, (kept["wsh 15"],) = k.pay([cb(10)], [(50 * BTC - FEE, k.wsh_multisig_15)], version=3)
        t3, (kept["tr 2"],) = k.pay([cb(11)], [(50 * BTC - FEE, k.tr)])
        block = chain.extend(txs=[t1, t2, t3])
        chain.case("spends coinbases: p2wpkh, p2wsh, p2tr (the second transaction has version 3)", block)

        t1, _ = k.pay([cb(12)], [(50 * BTC - FEE, k.op_true)])
        t2, _ = k.pay([cb(14)], [(50 * BTC - FEE, k.multisig_long)])
        t3, (kept["free"],) = k.pay([cb(13), cb(15), cb(16), cb(17)], [(200 * BTC - FEE, k.wpkh_a)])
        block = chain.extend(txs=[t1, t2, t3])
        chain.case("spends coinbases: bare multisig of 71 and of 267 bytes, OP_TRUE, pay to anchor, "
                   "witness v2, empty script", block)  # fmt: skip

    def large_transactions(self):
        """Counts above 252, which take 3 bytes, and every kind and amount as a spent output."""
        chain, k, cb, kept = self.chain, self.kit, self.chain.mature, self.kept
        # 126: many outputs, of every kind and of every special amount.
        amounts = SPECIAL_AMOUNTS + [1_000 + (n * 7_919) % 1_999_000 for n in range(300 - len(SPECIAL_AMOUNTS))]
        outputs = [(amount, k.every_kind[n % len(k.every_kind)]) for n, amount in enumerate(amounts)]
        outputs.insert(100, (0, k.data(bytes(range(256)) + b"an OP_RETURN output longer than 252 bytes")))
        funds = [cb(18), cb(19), cb(20)]
        outputs.append((total(funds) - sum(amount for amount, _ in outputs) - 123_457, k.wpkh_a))
        fan_out, fanned = k.pay(funds, outputs)
        block = chain.extend(txs=[fan_out])
        chain.case(f"transaction with {len(outputs)} outputs: every kind of script, every special amount", block)

        # 127: three transactions that spend one another in the same block.
        t1, (a0, a1) = k.pay([cb(21)], [(30 * BTC, k.wpkh_a), (20 * BTC - FEE, k.pkh_a)])
        t2, (b0, _) = k.pay([a0], [(10 * BTC, k.pk_odd), (20 * BTC - FEE, k.wpkh_b)])
        t3, _ = k.pay([b0, a1], [(30 * BTC - 2 * FEE, k.tr)])
        block = chain.extend(txs=[t1, t2, t3])
        chain.case("transactions that spend outputs made earlier in the same block", block)

        # 128: one output for each transaction of block 131.
        small = [(10_000_000 + n, k.pkh_a if n % 2 else k.wpkh_a) for n in range(255)]
        change = total([cb(22)]) - sum(amount for amount, _ in small) - FEE
        fan_out_2, smalls = k.pay([cb(22)], small + [(change, k.pkh_a)])
        # 130: many inputs, which spend the outputs of 126 but the last 20.
        spendable = [coin for coin in fanned[:281] if coin.lock.script[:1] != OP_RETURN]
        fan_in, (kept["big"],) = k.pay(spendable, [(total(spendable) - 54_321, k.wpkh_b)])
        # 131: 255 transactions and the coinbase.
        many = [k.pay([coin], [(coin.amount - 500 - n, k.pkh_b)]) for n, coin in enumerate(smalls[:255])]
        kept["many"] = [coin for _, (coin,) in many]
        group = [chain.mine(txs=[fan_out_2]), chain.mine(k.tr), chain.mine(txs=[fan_in]),
                 chain.mine(txs=[tx for tx, _ in many])]  # fmt: skip
        chain.announce(group)
        chain.deliver(reversed(group))
        chain.case("blocks received in the order 131, 130, 129, 128", *group)
        chain.case("transaction with 256 outputs", group[0])
        chain.case("block with a coinbase only (as are most blocks not named here)", group[1])
        chain.case(f"transaction with {len(spendable)} inputs: every kind of script, every special amount, "
                   "inputs with and without witness", group[2])  # fmt: skip
        chain.case("block of 256 transactions; half spend p2pkh with no witness, half spend p2wpkh", group[3])

    def blocks_from_the_mempool(self):
        """The miner orders the transactions, and its coinbase claims their fees."""
        chain, k, kept = self.chain, self.kit, self.kept
        t1, (c0, _) = k.pay([kept["pool 1"]], [(12 * BTC, k.wpkh_b), (13 * BTC - 100_000, k.pkh_a)])
        t2, _ = k.pay([c0], [(12 * BTC - 5_000, k.tr)])
        t3, (c1, _) = k.pay([kept["pool 2"]], [(5 * BTC, k.sh_wpkh), (20 * BTC - FEE - 12_345, k.wpkh_a)])
        block = chain.extend(k.wpkh_a, [t1, t2, t3], from_mempool=True)
        chain.case("coinbase that claims the fees: 50 coins + 117,345 satoshis (blocks from the mempool; "
                   "in every other block the coinbase leaves the fees unclaimed)", block)  # fmt: skip
        t1, _ = k.pay([c1], [(5 * BTC - 777, k.pkh_b)])
        block = chain.extend(k.pkh_a, [t1], from_mempool=True)
        chain.case("coinbase that claims the fees: 50 coins + 777 satoshis", block)

    def stale_blocks_with_transactions(self):
        chain, k, cb, kept = self.chain, self.kit, self.chain.mature, self.kept
        # 204: coinbases made above height 63, and p2pk outputs that are not coinbases.
        spent = [cb(70), cb(71), kept["pk long even"], kept["pk long odd"]]
        t1, (r1, r2, r3, r4, _) = k.pay(spent, [(40 * BTC, k.wpkh_a), (40 * BTC, k.wpkh_a), (40 * BTC, k.pkh_a),
                                                (40 * BTC, k.pkh_a), (40 * BTC - 3 * FEE, k.tr)])  # fmt: skip
        fork = chain.extend(txs=[t1])
        chain.case("spends coinbases of heights 70 and 71, and two p2pk outputs that are not coinbases", fork)

        # 205 to 208: a reorganisation of depth 3.
        x, (x0, _) = k.pay([r1], [(15 * BTC, k.wpkh_b), (25 * BTC - FEE, k.pkh_b)])
        y, _ = k.pay([r2], [(40 * BTC - FEE, k.pkh_b)])
        y_rival, (y0,) = k.pay([r2], [(40 * BTC - 3 * FEE, k.wsh_multisig)])
        z, (z0,) = k.pay([x0], [(15 * BTC - FEE, k.wpkh_a)])
        w, _ = k.pay([r3, kept["tr"]], [(70 * BTC - FEE, k.sh_multisig_15)])
        v, _ = k.pay([y0, kept["wsh"]], [(60 * BTC - 5 * FEE, k.pk_even)])
        u, _ = k.pay([kept["sh-wpkh"]], [(100 * BTC - 2 * FEE, k.wpkh_a)])  # in a stale block only
        stale = [chain.mine(k.pkh_b, txs, main=False) for txs in ([x, y], [z, u], [w])]
        chain.deliver(stale)
        chain.checkout(fork)
        main = [chain.mine(txs=txs) for txs in ([y_rival], [x], [z, w], [v])]
        chain.deliver(main)
        chain.case("stale blocks with transactions, connected then replaced (reorganisation of depth 3). The "
                   "second transaction of 206 spends an output that the main chain never spends", *stale)  # fmt: skip
        chain.case("blocks that replaced them: the transaction of 205 spends the same output as one of stale "
                   "block 205, another way; those of 206 and 207 are also in the stale blocks, at other "
                   "heights", *main)  # fmt: skip

        # 209: many inputs with no witness.
        t1, _ = k.pay(kept["many"], [(total(kept["many"]) - 99_999, k.wpkh_a), (0, k.data(bytes(80)))], version=1)
        fork = chain.extend(txs=[t1])
        chain.case(f"transaction with {len(kept['many'])} inputs and no witness", fork)

        # 210 and 211: a reorganisation of depth 1.
        q, _ = k.pay([r4], [(40 * BTC - FEE, k.wpkh_a)])
        q_rival, _ = k.pay([r4], [(40 * BTC - 2 * FEE, k.tr)])
        stale = chain.mine(k.pkh_b, [q], main=False)
        chain.deliver([stale])
        chain.checkout(fork)
        main = [chain.mine(txs=[q_rival]), chain.mine()]
        chain.deliver(main)
        chain.case("stale block with a transaction, connected then replaced (reorganisation of depth 1)", stale)
        chain.case("blocks that replaced it. The transaction of 210 spends the same output as the one of stale "
                   "block 210, so both blocks have the same undo data and the same checksum", *main)  # fmt: skip

        # 212: a block with transactions that the recorder never connects.
        fork = chain.tip
        t1, _ = k.pay([kept["wpkh"]], [(50 * BTC - 2 * FEE, k.pkh_a)])
        main = [chain.extend(txs=[t1]), chain.extend()]
        chain.checkout(fork)
        t1, _ = k.pay([kept["wpkh"], kept["pkh"]], [(70 * BTC - 3 * FEE, k.wpkh_b)])
        t2, _ = k.pay([z0], [(15 * BTC - 2 * FEE, k.tr)])
        unused = chain.mine(k.pkh_b, [t1, t2], main=False)
        chain.deliver([unused])  # less work than the best chain: stored only
        chain.checkout(main[-1])
        chain.case("stale block with two transactions, received and never connected", unused)

    def late_disorder(self):
        chain, k, kept = self.chain, self.kit, self.kept
        t1, _ = k.pay([kept["wsh 15"], kept["tr 2"]], [(100 * BTC - 3 * FEE, k.wpkh_a)])
        funds = [kept["free"], kept["big"]]
        t2, _ = k.pay(funds, [(100 * BTC, k.pkh_a), (total(funds) - 100 * BTC - FEE, k.tr)])
        group = [chain.mine(), chain.mine(txs=[t1]), chain.mine(txs=[t2]), chain.mine()]
        chain.announce(group)
        chain.deliver([group[i] for i in (3, 1, 2, 0)])
        chain.case("blocks received in the order 217, 215, 216, 214", *group)


# --------------------------------------------------------------------------
# What the recorder says of its blocks
# --------------------------------------------------------------------------


def describe_block(node, block_hash):
    block = node.getblock(block_hash, 3)
    return {
        "height": block["height"],
        "hash": block["hash"],
        "previous": block.get("previousblockhash"),
        "header": node.getblockheader(block_hash, False),
        "tx_count": block["nTx"],
        "size": block["size"],
        "weight": block["weight"],
        "transactions": [describe_tx(tx) for tx in block["tx"]],
    }


def describe_tx(tx):
    return {
        "txid": tx["txid"],
        "wtxid": tx["hash"],
        "size": tx["size"],
        "weight": tx["weight"],
        "fee": to_satoshis(tx["fee"]) if "fee" in tx else None,
        "inputs": [describe_input(txin) for txin in tx["vin"]],
        "outputs": [describe_output(txout) for txout in tx["vout"]],
    }


def describe_input(txin):
    if "coinbase" in txin:
        return {"coinbase": True}
    spent = txin.get("prevout")  # absent when the node has no undo data for the block
    prevout = spent and {
        "height": spent["height"],
        "from_coinbase": spent["generated"],
        "amount": to_satoshis(spent["value"]),
        "script": spent["scriptPubKey"]["hex"],
    }
    return {"coinbase": False, "txid": txin["txid"], "vout": txin["vout"], "prevout": prevout}


def describe_output(txout):
    script = txout["scriptPubKey"]
    return {
        "amount": to_satoshis(txout["value"]),
        "script": script["hex"],
        "type": script["type"],
        "address": script.get("address"),
    }


def describe_chain(chain):
    """The main chain and the stale blocks, as the recorder describes them."""
    node = chain.recorder
    main = [describe_block(node, node.getblockhash(height)) for height in range(node.getblockcount() + 1)]
    on_main = {block["hash"] for block in main}
    stale = []
    for block_hash in chain.delivered:
        if block_hash not in on_main:
            stale.append({"connected": block_hash in chain.connected, **describe_block(node, block_hash)})
    stale.sort(key=lambda block: (block["height"], block["hash"]))
    check_chain_tips(node, stale)
    return main, stale


def check_chain_tips(node, stale):
    """The node's own word on each stale branch must agree with what we saw."""
    connected = {block["hash"]: block["connected"] for block in stale}
    for tip in node.getchaintips():
        if tip["status"] == "active":
            continue
        if tip["status"] not in ("valid-fork", "valid-headers"):
            raise RuntimeError(f"a branch of the recorder is {tip['status']}")
        # valid-fork: fully validated, so connected once. valid-headers: never.
        if connected[tip["hash"]] != (tip["status"] == "valid-fork"):
            raise RuntimeError(f"the recorder says {tip['status']} of block {tip['hash']}")


# --------------------------------------------------------------------------
# The files of the recorder
# --------------------------------------------------------------------------


def unmask(data, key):
    """Bitcoin Core masks byte N of a file with byte N modulo 8 of the key."""
    if not data:
        return data
    mask = (key * (len(data) // len(key) + 1))[: len(data)]
    return (int.from_bytes(data, "big") ^ int.from_bytes(mask, "big")).to_bytes(len(data), "big")


def records(data, trailer):
    """The records of an unmasked file: (offset of the content, its length).

    A record is the 4 magic bytes, a length of 4 bytes, the content, and a
    trailer of fixed size (the checksum of an undo record). Returns also the
    offset where the records end.
    """
    found, pos = [], 0
    while data[pos : pos + 4] == REGTEST_MAGIC:
        size = int.from_bytes(data[pos + 4 : pos + 8], "little")
        found.append((pos + 8, size))
        pos += 8 + size + trailer
    if pos > len(data):
        raise ValueError("the last record is cut")
    return found, pos


def trailer_of(name):
    return 32 if name.startswith("rev") else 0


def copy_block_files(source, target):
    """Copy `xor.dat`, the block files and the undo files of the recorder.

    A block file is copied whole. An undo file loses the zero bytes that the
    node reserved after its last record (1 MiB at a time), and nothing else.
    Returns the count of bytes cut from each undo file.
    """
    cut = {}
    if target.exists():
        shutil.rmtree(target)
    target.mkdir(parents=True)
    key = (source / "xor.dat").read_bytes()
    for path in sorted(source.iterdir()):
        if path.name == "xor.dat" or re.fullmatch(r"blk\d{5}\.dat", path.name):
            shutil.copyfile(path, target / path.name)
        elif re.fullmatch(r"rev\d{5}\.dat", path.name):
            data = path.read_bytes()
            _, end = records(unmask(data, key), trailer_of(path.name))
            if any(data[end:]):
                raise RuntimeError(f"{path.name}: bytes that are not zero after the last record")
            (target / path.name).write_bytes(data[:end])
            cut[path.name] = len(data) - end
        elif path.name not in ("index", ".lock"):
            raise RuntimeError(f"unexpected file in the blocks folder: {path.name}")
    return cut


def read_block_files(folder):
    """The unmasked content and the records of each file: name -> (data, records, end)."""
    key = (folder / "xor.dat").read_bytes()
    files = {}
    for path in sorted(folder.glob("*.dat")):
        if path.name != "xor.dat":
            data = unmask(path.read_bytes(), key)
            files[path.name] = (data, *records(data, trailer_of(path.name)))
    return key, files


def survey(folder, zeros_cut, connected=()):
    """Where each block and each undo record is in the files (`files.json`).

    Nothing here comes from the node: a block is named by the hash of its
    header, and an undo record by the block whose parent gives its checksum.
    `zeros_cut` is what `copy_block_files` returned, and `connected` the order
    in which the recorder connected the blocks (see `undo_owners`).
    """
    key, files = read_block_files(folder)
    layout = {"xor_key": key.hex(), "block_files": [], "undo_files": []}
    parents = {}  # number of a file -> hash of each of its blocks -> hash of the parent, as bytes
    for name, (data, found, end) in files.items():  # the block files come first
        sizes = {"file": name, "file_size": len(data), "records_end": end}
        if name.startswith("blk"):
            headers = [data[offset : offset + 80] for offset, _ in found]
            hashes = [shown(sha256d(header)) for header in headers]
            parents[name[3:]] = {block_hash: header[4:36] for block_hash, header in zip(hashes, headers)}
            blocks = [{"offset": offset, "size": size, "hash": h} for (offset, size), h in zip(found, hashes)]
            layout["block_files"].append({**sizes, "blocks": blocks})
        else:
            undos = [(data[offset : offset + size], data[offset + size : offset + size + 32]) for offset, size in found]
            owners = undo_owners(undos, parents.get(name[3:], {}), connected)
            entries = [
                {"offset": offset, "size": size, "checksum": checksum.hex(), "block": owner}
                for (offset, size), (_, checksum), owner in zip(found, undos, owners)
            ]
            layout["undo_files"].append({**sizes, "zeros_cut": zeros_cut[name], "records": entries})
    return layout


def undo_owners(undos, parents, connected):
    """The block of each undo record of a file, given as (undo data, checksum).

    It is a block of the block file of the same number, whose parent gives the
    checksum. Two blocks with the same parent and the same spent outputs give
    the same checksum: the one connected first then owns the first record.
    When `connected` is empty, it is the first in the block file.
    """
    rank = {block_hash: index for index, block_hash in enumerate(connected)}
    owners = []
    for undo, checksum in undos:
        fits = [h for h, parent in parents.items() if h not in owners and sha256d(parent + undo) == checksum]
        if not fits:
            raise RuntimeError("no block gives the checksum of an undo record")
        owners.append(min(fits, key=lambda block_hash: rank.get(block_hash, len(rank))))
    return owners


# --------------------------------------------------------------------------
# The undo data, decoded to compare it with what the node said
# --------------------------------------------------------------------------

SECP256K1_P = 2**256 - 2**32 - 977


def decompress_amount(code):
    """The inverse of CompressAmount, of Bitcoin Core's compressor.cpp."""
    if code == 0:
        return 0
    code -= 1
    code, exponent = divmod(code, 10)
    if exponent < 9:
        code, digit = divmod(code, 9)
        amount = code * 10 + digit + 1
    else:
        amount = code + 1
    return amount * 10**exponent


def read_compressed_script(reader):
    """A script of the undo data: (the form it is stored in, the full script)."""
    form = reader.core_varint()
    if form == 0:
        return form, b"\x76\xa9\x14" + reader.take(20) + b"\x88\xac"
    if form == 1:
        return form, b"\xa9\x14" + reader.take(20) + b"\x87"
    if form in (2, 3):
        return form, push(bytes([form]) + reader.take(32)) + OP_CHECKSIG
    if form in (4, 5):
        x = reader.take(32)
        y = pow(int.from_bytes(x, "big") ** 3 + 7, (SECP256K1_P + 1) // 4, SECP256K1_P)
        if y % 2 != form % 2:
            y = SECP256K1_P - y
        return form, push(b"\x04" + x + y.to_bytes(32, "big")) + OP_CHECKSIG
    return "raw", reader.take(form - 6)  # forms 0 to 5 are taken, so the length is stored plus 6


def read_block_undo(data):
    """The spent outputs of a block: one list for each transaction but the coinbase."""
    reader = Reader(data)
    block = []
    for _ in range(reader.compact_size()):
        spent = []
        for _ in range(reader.compact_size()):
            code = reader.core_varint()
            height, from_coinbase = code >> 1, bool(code & 1)
            if height > 0 and reader.core_varint() != 0:  # a version field that old nodes wrote
                raise ValueError("the undo data has a version that is not 0")
            amount = decompress_amount(reader.core_varint())
            form, script = read_compressed_script(reader)
            spent.append({"height": height, "from_coinbase": from_coinbase, "amount": amount,
                          "script": script.hex(), "form": form})  # fmt: skip
        block.append(spent)
    if not reader.at_end():
        raise ValueError("bytes left after the undo data")
    return block


# --------------------------------------------------------------------------
# The check of the files against the node's description
# --------------------------------------------------------------------------


def load(folder, name):
    return json.loads((folder / name).read_text())


def save(folder, name, value):
    (folder / name).write_text(json.dumps(value, indent=1) + "\n")


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def check_block_bytes(raw, told):
    """The bytes of a block against the node's description of it."""
    block = Block.parse(raw)
    where = f"block {told['height']} {told['hash']}"
    require(raw[:80].hex() == told["header"], f"{where}: header")
    require(block.previous() == (told["previous"] or "00" * 32), f"{where}: previous hash")
    require(len(raw) == told["size"] and block.weight() == told["weight"], f"{where}: size or weight")
    require(len(block.txs) == told["tx_count"] == len(told["transactions"]), f"{where}: count of transactions")
    require(merkle_root([tx.txid() for tx in block.txs]) == raw[36:68], f"{where}: merkle root")
    for tx, tx_told in zip(block.txs, told["transactions"]):
        mine = (tx.txid(), tx.wtxid(), len(tx.serialize()), tx.weight())
        require(mine == (tx_told["txid"], tx_told["wtxid"], tx_told["size"], tx_told["weight"]), f"{where}: ids")
        outputs = [(out.amount, out.script.hex()) for out in tx.outputs]
        require(outputs == [(out["amount"], out["script"]) for out in tx_told["outputs"]], f"{where}: outputs")
        if tx_told["inputs"][0]["coinbase"]:
            inputs_told = [("00" * 32, 0xFFFFFFFF)]
        else:
            inputs_told = [(txin["txid"], txin["vout"]) for txin in tx_told["inputs"]]
        require([(txin.txid, txin.vout) for txin in tx.inputs] == inputs_told, f"{where}: inputs")


def check_undo_bytes(undo, told):
    """The undo data of a block against the spent outputs that the node gave."""
    where = f"undo of block {told['height']} {told['hash']}"
    decoded = read_block_undo(undo)
    expected = [[txin["prevout"] for txin in tx["inputs"]] for tx in told["transactions"][1:]]
    plain = [[{key: coin[key] for key in coin if key != "form"} for coin in spent] for spent in decoded]
    require(plain == expected, f"{where}: spent outputs")
    for tx, spent in zip(told["transactions"][1:], decoded):
        paid = sum(out["amount"] for out in tx["outputs"])
        require(tx["fee"] == sum(coin["amount"] for coin in spent) - paid, f"{where}: fee")
    return [coin for spent in decoded for coin in spent]


def was_connected(block):
    return block.get("connected", True)  # only a stale block has the field


def check_descriptions(main, stale, described):
    """The two JSON files alone: one chain from the first block, and stale blocks tied to it."""
    require(len(described) == len(main) + len(stale), "a block is described twice")
    require([block["height"] for block in main] == list(range(len(main))), "main chain: heights")
    for below, above in zip(main, main[1:]):
        require(above["previous"] == below["hash"], f"main chain: block {above['height']} does not follow")
    for block in stale:
        parent = described[block["previous"]]
        require(parent["height"] + 1 == block["height"], f"stale block {block['hash']}: height")
        require(was_connected(parent) or not block["connected"], "connected block on a parent that was not")


def check_layout(folder, layout, connected):
    """`files.json` against a new survey of the files."""
    zeros_cut = {entry["file"]: entry["zeros_cut"] for entry in layout["undo_files"]}
    found = survey(folder / "blocks", zeros_cut, connected or ())
    if connected is None:
        # Two blocks can give the same checksum, and only the run that made
        # the files knows which was connected first. So take the owner that
        # files.json names: `check_undo_records` checks it.
        for entry, written in zip(found["undo_files"], layout["undo_files"]):
            for record, known in zip(entry["records"], written["records"]):
                record["block"] = known["block"]
    require(found == layout, "files.json does not match the files")


def check_reserve(files, key):
    """What follows the last record of each file. Returns the count of these bytes.

    It is the space that the node reserved ahead: zero bytes on disk, which
    the mask does not cover.
    """
    count = 0
    for name, (data, _, end) in files.items():
        on_disk = unmask(data[end:], key[end % 8 :] + key[: end % 8])
        require(not any(on_disk), f"{name}: bytes that are not zero after the last record")
        count += len(on_disk)
    return count


def check_blocks(layout, files, described):
    """Each block of the files against its description. Returns the file of each block."""
    file_of = {}
    for entry in layout["block_files"]:
        data = files[entry["file"]][0]
        for record in entry["blocks"]:
            block_hash = record["hash"]
            require(block_hash in described, f"{entry['file']}: block {block_hash} is not described")
            require(block_hash not in file_of, f"block {block_hash} is in the files twice")
            check_block_bytes(data[record["offset"] : record["offset"] + record["size"]], described[block_hash])
            file_of[block_hash] = entry["file"]
    require(set(file_of) == set(described), "a described block is not in the files")
    return file_of


def check_undo_records(layout, files, described, file_of, connected):
    """Each undo record against the block that owns it. Returns the spent outputs."""
    spent, owners = [], []
    for entry in layout["undo_files"]:
        data = files[entry["file"]][0]
        for record in entry["records"]:
            block = described[record["block"]]
            where = f"undo record of block {block['height']} {block['hash']}"
            require(file_of[block["hash"]][3:] == entry["file"][3:], f"{where}: in a file of another number")
            require(was_connected(block), f"{where}: the block was never connected")
            undo = data[record["offset"] : record["offset"] + record["size"]]
            require(sha256d(unshown(block["previous"]) + undo).hex() == record["checksum"], f"{where}: checksum")
            spent += check_undo_bytes(undo, block)
            owners.append(block["hash"])
        if connected is not None:
            order = [connected.index(record["block"]) for record in entry["records"]]
            require(order == sorted(order), f"{entry['file']}: records not in the order of connection")
    # Every block that was connected has one record, but the first block of the chain.
    expected = {block["hash"] for block in described.values() if was_connected(block) and block["previous"]}
    require(len(owners) == len(set(owners)) and set(owners) == expected, "connected blocks and undo records differ")
    return spent


def verify(folder, connected=None):
    """Check the files of `folder` against its JSON files. Returns a report.

    `connected` is the order in which the recorder connected the blocks, known
    only in the run that made the files.
    """
    main, stale, layout = (load(folder, name) for name in ("chain.json", "stale.json", "files.json"))
    described = {block["hash"]: block for block in main + stale}
    check_descriptions(main, stale, described)
    key, files = read_block_files(folder / "blocks")
    require(len(key) == 8 and any(key), "xor.dat: the key must be 8 bytes that are not all zero")
    check_layout(folder, layout, connected)
    reserve = check_reserve(files, key)
    file_of = check_blocks(layout, files, described)
    spent = check_undo_records(layout, files, described, file_of, connected)
    return coverage(main, stale, layout, spent, reserve)


# The node's names for the kinds of script that the undo files must hold.
SPENT_KINDS = {"pubkey", "pubkeyhash", "scripthash", "multisig", "nonstandard", "anchor", "witness_unknown",
               "witness_v0_keyhash", "witness_v0_scripthash", "witness_v1_taproot"}  # fmt: skip


def tally(values):
    counts = {}
    for value in values:
        counts[value] = counts.get(value, 0) + 1
    return dict(sorted(counts.items()))


def coverage(main, stale, layout, spent, reserve):
    """What the test data holds, with a check that each case it is made for is there."""
    facts = measure(main, stale, layout, spent)
    facts["bytes reserved by the node after the last record, all files"] = reserve
    require(facts["block files"] >= 3 and facts["undo files"] >= 3, "too few files")
    require(facts["places where a block file holds a main-chain block before a lower one"] >= 3, "blocks in order")
    forms = set(facts["spent outputs in the undo files, by stored form"])
    require(forms == {"0", "1", "2", "3", "4", "5", "raw"}, "a form of the undo data is missing")
    spent_kinds = facts["spent outputs in the undo files, by the node's name for the script"]
    require(set(spent_kinds) >= SPENT_KINDS, "a kind of script is never spent")
    unspent_kinds = facts["outputs of the main chain that it never spends, by the node's name for the script"]
    require(len(unspent_kinds) >= 5 and "nulldata" in unspent_kinds, "too few kinds of output never spent")
    require(all(facts["spent amounts of 0 and of 1 satoshi"]), "no spent amount of 0 or of 1 satoshi")
    require(0 < facts["stale blocks never connected"] < facts["stale blocks"], "stale blocks of both sorts needed")
    require(facts["most transactions in a block"] > 252, "no block with more than 252 transactions")
    require(facts["most inputs in a transaction"] > 252, "no transaction with more than 252 inputs")
    require(facts["most outputs in a transaction"] > 252, "no transaction with more than 252 outputs")
    require(facts["blocks with no witness data"] >= 2, "no block without witness data")
    return facts


def measure(main, stale, layout, spent):
    height_of = {block["hash"]: block["height"] for block in main}
    in_file_order = [
        [height_of.get(record["hash"]) for record in entry["blocks"]] for entry in layout["block_files"]
    ]
    out_of_order = sum(
        1 for heights in in_file_order for a, b in zip(heights, heights[1:]) if a is not None and b is not None and a > b
    )
    forms = tally(str(coin["form"]) for coin in spent)
    txs = [tx for block in main for tx in block["transactions"]]
    outputs = [out for tx in txs for out in tx["outputs"]]
    kind_of = {out["script"]: out["type"] for block in main + stale for tx in block["transactions"] for out in tx["outputs"]}
    spent_kinds = tally(kind_of[coin["script"]] for coin in spent)
    spent_on_main = {(txin["txid"], txin["vout"]) for tx in txs for txin in tx["inputs"] if not txin["coinbase"]}
    unspent_kinds = tally(
        out["type"] for tx in txs for vout, out in enumerate(tx["outputs"]) if (tx["txid"], vout) not in spent_on_main
    )
    return {
        "blocks of the main chain": len(main),
        "stale blocks": len(stale),
        "stale blocks never connected": sum(not block["connected"] for block in stale),
        "block files": len(layout["block_files"]),
        "undo files": len(layout["undo_files"]),
        "undo records": sum(len(entry["records"]) for entry in layout["undo_files"]),
        "places where a block file holds a main-chain block before a lower one": out_of_order,
        "transactions of the main chain": len(txs),
        "transactions with witness data": sum(tx["txid"] != tx["wtxid"] for tx in txs),
        "blocks with no witness data": sum(block["size"] * 4 == block["weight"] for block in main),
        "blocks with a coinbase only": sum(block["tx_count"] == 1 for block in main),
        "most transactions in a block": max(block["tx_count"] for block in main),
        "most inputs in a transaction": max(len(tx["inputs"]) for tx in txs),
        "most outputs in a transaction": max(len(tx["outputs"]) for tx in txs),
        "spent outputs in the undo files, by stored form": forms,
        "spent outputs in the undo files, by the node's name for the script": spent_kinds,
        "spent outputs that come from a coinbase": sum(coin["from_coinbase"] for coin in spent),
        "longest script stored raw in the undo files": max(len(c["script"]) // 2 for c in spent if c["form"] == "raw"),
        "spent amounts of 0 and of 1 satoshi": [sum(coin["amount"] == n for coin in spent) for n in (0, 1)],
        "outputs of the main chain that it never spends, by the node's name for the script": unspent_kinds,
        "OP_RETURN outputs that are not a witness commitment": sum(
            out["script"].startswith("6a") and not out["script"].startswith(WITNESS_COMMITMENT.hex()) for out in outputs
        ),
    }


# --------------------------------------------------------------------------
# The command
# --------------------------------------------------------------------------


def generate(bitcoind, workdir, out):
    miner = recorder = None
    try:
        miner = Node(bitcoind, workdir / "miner")
        # -fastprune makes a block file end after 64 KiB and not 128 MiB, so
        # this small chain fills several files. It does not prune.
        recorder = Node(bitcoind, workdir / "recorder", "-fastprune")
        version = recorder.getnetworkinfo()["subversion"]
        chain = Chain(miner, recorder, Kit(miner))
        Scenario(chain, chain.kit).run()
        if recorder.getbestblockhash() != miner.getbestblockhash():
            raise RuntimeError("the two nodes do not agree on the best block")
        main, stale = describe_chain(chain)
    finally:
        for node in (miner, recorder):
            if node is not None:
                node.stop()
    zeros_cut = copy_block_files(recorder.datadir / "regtest" / "blocks", out / "blocks")
    save(out, "chain.json", main)
    save(out, "stale.json", stale)
    save(out, "files.json", survey(out / "blocks", zeros_cut, chain.connected))
    print(f"Made by Bitcoin Core {version}")
    print("\nWhere each case is (height: case):")
    for heights, text in sorted(chain.cases):
        print(f"  {', '.join(map(str, heights))}: {text}")
    return chain.connected


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--bitcoind", default=shutil.which("bitcoind"), help="the bitcoind to run (default: from PATH)")
    parser.add_argument("--workdir", type=pathlib.Path, help="an empty folder for the two data directories")
    parser.add_argument("--out", type=pathlib.Path, default=HERE, help="where the test data goes (default: here)")
    parser.add_argument("--check", action="store_true", help="only check the files that are there")
    args = parser.parse_args()
    connected = None
    if not args.check:
        if args.bitcoind is None:
            sys.exit("bitcoind is not on the PATH: give --bitcoind")
        workdir = args.workdir or pathlib.Path(tempfile.mkdtemp(prefix="haskoin-indexer-regtest-"))
        try:
            connected = generate(args.bitcoind, workdir.resolve(), args.out.resolve())
        finally:
            if args.workdir is None:
                shutil.rmtree(workdir, ignore_errors=True)
    print("\nThe files agree with the node's description:")
    for name, value in verify(args.out.resolve(), connected).items():
        print(f"  {name}: {value}")


if __name__ == "__main__":
    main()
