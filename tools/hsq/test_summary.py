#!/usr/bin/python3
"""Tests of the summary of hsq against sample answers of /health, with no server.

Run with `python3 tools/hsq/test_summary.py`; it exits 1 when a check fails.
"""
import contextlib, copy, importlib.machinery, importlib.util, io, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
LOADER = importlib.machinery.SourceFileLoader("hsq", os.path.join(HERE, "hsq"))
hsq = importlib.util.module_from_spec(importlib.util.spec_from_loader("hsq", LOADER))
LOADER.exec_module(hsq)

TEXT = {"text": "a text"}
HEALTHY = {
    "blocks": {"headers": 900, "blocks": 900, "diff": 0, "max": 3, "ok": True, **TEXT},
    "last-block": {"age": 60, "max": 14400, "ok": True, **TEXT},
    "last-tx": {"age": 5, "max": 1800, "ok": True, **TEXT},
    "pending-txs": {"count": 3, "ok": True, **TEXT},
    "net": "btc", "version": "3.0.0", "ok": True, "text": "The store is healthy.",
    "node": {"rpc": True, "zmq": True, "synced": True, "following": True, "embedded": False, "ok": True, **TEXT},
    "redis": {"ok": True, **TEXT},
    "database": {
        "writes": "flowing", "pending-compaction-bytes": 5, "delayed-write-rate": 0,
        "running-compactions": 1, "running-flushes": 0, "immutable-memtables": 0,
        "size-bytes": 9, "live-data-bytes": 8, "background-errors": 0, "ok": True, **TEXT,
    },
    "mempool": {"dirty": False, "known": 0, "held": 0, "synced": True, "primed": True, **TEXT},
}


class Server:
    def __init__(self, answer):
        self.answer = answer

    def get(self, path, timeout=20):
        return 200, json.dumps(self.answer)

    def describe(self):
        return "sample"


def summarise(answer):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        hsq.summary("btc", Server(answer), "haskoin-store-btc")
    return out.getvalue()


def variant(**sections):
    answer = copy.deepcopy(HEALTHY)
    for key, update in sections.items():
        answer[key.replace("_", "-")].update(update)
    return answer


failures = []


def check(name, condition):
    if not condition:
        failures.append(name)
        print("FAILED:", name)


check("healthy", "healthy" in summarise(HEALTHY) and "at the tip" in summarise(HEALTHY))

unknown_tip = variant(blocks={"headers": None, "diff": None, "ok": False})
unknown_tip["ok"] = False
text = summarise(unknown_tip)
check("headers null is unknown, no crash", "unknown" in text and "Traceback" not in text)

nulls = variant(database={k: None for k in HEALTHY["database"] if k not in ("ok", "text")})
nulls["database"].update(ok=False, text="RocksDB did not say.")
nulls["ok"] = False
text = summarise(nulls)
check("database nulls are unknown", "writes unknown, compaction backlog unknown" in text)
check("database text shown", "RocksDB did not say." in text)
check("no made-up 0 or None", "None" not in text and "0 MB" not in text)

failing = variant(
    node={"ok": False, "following": False, "stop": "the follower stopped"},
    database={"writes": "stopped", "ok": False, "text": "Writes are stopped."},
    mempool={"synced": False, "primed": False, "dirty": True, "known": 4, "held": None},
)
failing["ok"] = False
text = summarise(failing)
check("node stop shown", "the follower stopped" in text)
check("database text of a failing part", "Writes are stopped." in text)
check("mempool facts", "reading the node's mempool again" in text and "4 on their way" in text)
check("null held is unknown", "unknown held" in text)

without = {k: v for k, v in HEALTHY.items() if k not in ("node", "mempool", "database", "redis")}
check("a minimal answer", "Traceback" not in summarise(without))

sys.exit(1 if failures else 0)
