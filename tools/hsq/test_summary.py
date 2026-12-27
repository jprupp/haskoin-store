#!/usr/bin/python3
"""Tests of the summary of hsq against sample answers of /health, with no server.

Run with `python3 tools/hsq/test_summary.py`; it exits 1 when a check fails.
"""
import contextlib, copy, importlib.machinery, importlib.util, io, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
LOADER = importlib.machinery.SourceFileLoader("hsq", os.path.join(HERE, "hsq"))
hsq = importlib.util.module_from_spec(importlib.util.spec_from_loader("hsq", LOADER))
LOADER.exec_module(hsq)


def check_of(kind, data, ok=True, degraded=False, text="a text"):
    return {"type": kind, "ok": ok, "degraded": degraded, "text": text, "data": data}


HEALTHY = {
    "ok": True,
    "text": "Healthy. It has every block of its node up to height 900.",
    "checks": [
        check_of("service", {"version": "3.0.0", "net": "btc", "time": "2026-12-07T01:02:03Z"}),
        check_of("node", {"rpc": True, "zmq": True, "synced": True, "following": True, "stop": None,
                          "checking": None, "reorganising": False}),
        check_of("blocks", {"headers": 900, "blocks": 900, "lag": 0, "max-lag": 3, "age": 60, "max-age": 14400}),
        check_of("mempool", {"synced": True, "primed": True, "dirty": False, "known": 0, "held": 0,
                             "pending": 3, "max-pending": 10000, "age": 5, "max-age": 1800}),
        check_of("fleet", {"rebuilding": False, "keeper": True, "conflict": False, "behind": False,
                           "generation": "5d1f0c8e27ab9346"}),
    ],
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
        hsq.summary("btc", Server(answer), "haskoin-btc-store")
    return out.getvalue()


def variant(**changes):
    """HEALTHY with the checks of some types changed: `data` updates the data, the rest the check."""
    answer = copy.deepcopy(HEALTHY)
    for kind, change in changes.items():
        for c in answer["checks"]:
            if c["type"] == kind:
                c["data"].update(change.pop("data", {}))
                c.update(change)
    answer["ok"] = all(c["ok"] for c in answer["checks"])
    return answer


failures = []


def check(name, condition):
    if not condition:
        failures.append(name)
        print("FAILED:", name)


check("healthy", "healthy" in summarise(HEALTHY) and "at the tip" in summarise(HEALTHY))
check("the keeper of the fleet", "the keeper" in summarise(HEALTHY))

unknown_tip = variant(blocks={"ok": False, "data": {"headers": None, "lag": None}})
text = summarise(unknown_tip)
check("headers null is unknown", "unknown (the node's best block is not known yet)" in text)
check("no made-up None", "None" not in text)

failing = variant(
    node={"ok": False, "data": {"following": False, "stop": "the follower stopped"}},
    fleet={"ok": False, "text": "The store is behind its fleet.", "data": {"behind": True}},
    mempool={"data": {"synced": False, "primed": False, "dirty": True, "known": 4, "held": 1}},
)
text = summarise(failing)
check("node stop shown", "the follower stopped" in text)
check("text of a failing check", "The store is behind its fleet." in text)
check("mempool facts", "reading the node's mempool again" in text and "4 on their way, 1 held" in text)
check("failing checks listed", "Not OK: node, fleet" in text)

degraded = variant(mempool={"degraded": True, "text": "No transaction for 40 min."})
degraded["checks"].append(check_of(
    "prices", {"ticker": {"asked": True, "up": False, "success-age": None}, "history": {"asked": False}},
    degraded=True, text="The price service failed."))
text = summarise(degraded)
check("degraded state", "degraded" in text and "Degraded: mempool, prices" in text)
check("degraded texts shown", "No transaction for 40 min." in text and "The price service failed." in text)
check("prices parts", "ticker" in text and "down" in text and "not asked" in text)

unknown_type = copy.deepcopy(HEALTHY)
unknown_type["checks"].append(check_of("frobnicator", {"x": 1}))
unknown_type["checks"][1]["data"]["new-field"] = [1, 2]
check("an unknown type and field are ignored", summarise(unknown_type).count("\n") == summarise(HEALTHY).count("\n"))

older = copy.deepcopy(HEALTHY)
older["checks"].append(check_of("database", {"writes": "flowing", "pending-compaction-bytes": 5}))
check("no line for the database check of an older store", "Database" not in summarise(older))

preparing = {
    "ok": False,
    "text": "Not healthy (failing: preparation). The store is not ready: it waits for its node.",
    "checks": [
        HEALTHY["checks"][0],
        check_of("preparation", {"phase": "waiting-for-download", "rpc": True, "synced": False,
                                 "headers": 900, "blocks": 500, "index": None, "step": None, "problem": None,
                                 "rebuild": None},
                 ok=False, text="The store is not ready: it waits for its node."),
    ],
}
text = summarise(preparing)
check("preparing", "preparing" in text and "waiting-for-download" in text and "block 500 of 900" in text)
check("preparing has no list of failures", "Not OK" not in text)

minimal = {"ok": True, "text": "Healthy.", "checks": [HEALTHY["checks"][0]]}
check("a minimal answer", "Traceback" not in summarise(minimal))

sys.exit(1 if failures else 0)
