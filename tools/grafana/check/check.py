#!/usr/bin/env python3
"""Run every query of the dashboard through Grafana, hold some to the load of Sender.hs, and check
that the dashboard reads every measurement that Telegraf wrote.

  check.py DASHBOARD.json GRAFANA_URL            after Sender.hs (run.sh)
  check.py --store DASHBOARD.json GRAFANA_URL [PREFIX]
                                                 after a real store (run.sh listen), whose prefix
                                                 is PREFIX: haskoin_store_btcreg on regtest

Each query is run as Grafana runs it, through its own API, with the variables of the dashboard
filled in. It fails if a query gives an error, if a measurement that Telegraf wrote is read by no
panel, and, after Sender.hs, if a query that is shown gives nothing or a figure is not what was
sent. After a real store it lists the queries that gave nothing instead: a store at rest sends no
errors, refusals or long requests. What a panel does in the browser after its queries, naming and
adding up the series, is not run here: look at the dashboard for that.
"""
import json
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

GENERATOR = Path(__file__).resolve().parent.parent / "haskoin_grafana.py"
PREFIX = "haskoin_store_btc"
VARIABLES = {"${datasource}": "influx-check", "${prefix}": PREFIX, "$host": ".*",
             "${route}": "address_balance", "${pct}": "95", "$pct": "95"}

# What Sender.hs sends, as the dashboard should show it: the row and the title of a panel, the
# letter of a query, a word of the name of its series or nothing for the only one, and the figure.
# web.address_balance: a hundred a second, and those that the store sends (one in ten) go 1 to
# 100 ms, so that an interval of Telegraf holds each once, ten times over. Telegraf's percentile
# of n values is the one at index n * p / 100 of them sorted: the 95th of 1,000 is the 951st,
# 96 ms. web.cap.sojourn: ten a second of 1 to 100 ms, every one sent.
EXPECTED = [
    ("Overview", "Server errors", "A", None, 2),
    ("Overview", "Requests refused", "A", None, 4),
    ("Requests", "Requests by kind", "A", "address_balance", 100),
    # sent at one in ten, counted ten times
    ("Requests", "Requests by kind", "A", "xpub_balances", 5),
    ("Requests", "Time spent answering, by kind", "A", "address_balance", 5.05),
    ("Requests", "Response time by kind, percentile $pct", "A", "address_balance", 96),
    ("Requests", "Mean response time by kind", "A", "address_balance", 50.5),
    ("Requests", "Mean response time by kind", "A", "xpub_balances", 50),
    ("Requests", "Errors and reruns", "B", None, 4),
    ("Requests", "Event stream clients", "A", None, 3),
    ("One kind of request: $route", "Requests", "A", None, 100),
    ("One kind of request: $route", "Response time", "A", None, 50.5),
    ("One kind of request: $route", "Response time", "B", None, 51),
    ("One kind of request: $route", "Response time", "C", None, 91),
    ("One kind of request: $route", "Response time", "D", None, 96),
    ("One kind of request: $route", "Response time", "E", None, 100),
    ("One kind of request: $route", "Response time", "F", None, 100),
    ("One kind of request: $route", "Time spent answering", "A", None, 5.05),
    ("Overload: admission control of long requests", "Long requests: limit, running and waiting", "A", None, 48),
    ("Overload: admission control of long requests", "Wait for a slot, and time holding it", "A", None, 91),
    ("Overload: admission control of long requests", "Wait for a slot, and time holding it", "B", None, 100),
    ("Overload: admission control of long requests", "Requests refused, by reason", "A", None, 1),
    ("Blocks", "Blocks imported", "A", None, 30),
    ("Blocks", "Import time of a block, by stage", "A", None, 900),
    ("Blocks", "Import time of a block, by stage", "C", None, 300),
    ("Blocks", "Shared mempool after a block", "A", None, 4000),
    ("Blocks", "Shared mempool after the latest block", "B", None, 1500),
    ("Database", "Database reads by kind", "C", None, 300),
    # seven, moved up and down by one every second
    ("Database", "Open iterators", "A", None, 7),
    ("Fleet cache of xpubs", "Hits and misses", "A", None, 20),
    ("Fleet cache of xpubs", "Share of hits", "C", None, 0.8),
    ("Fleet cache of xpubs", "Time to build an entry", "A", None, 20),
]


def fill(x):
    """The variables of the dashboard, as Grafana fills them in before it sends a query."""
    if isinstance(x, str):
        for name, value in VARIABLES.items():
            x = x.replace(name, value)
        return x
    if isinstance(x, dict):
        return {k: fill(v) for k, v in x.items()}
    if isinstance(x, list):
        return [fill(v) for v in x]
    return x


def panels(items, row=""):
    for p in items:
        if p["type"] == "row":
            row = p["title"]
            yield from panels(p.get("panels", []), row)
        else:
            yield row, p


def run(grafana, targets, minutes=3):
    now = int(time.time() * 1000)
    body = {"from": str(now - minutes * 60000), "to": str(now),
            "queries": [{**t, "intervalMs": 10000, "maxDataPoints": 500} for t in targets]}
    request = urllib.request.Request(grafana + "/api/ds/query", json.dumps(body).encode(),
                                     {"Content-Type": "application/json"})
    try:
        return json.load(urllib.request.urlopen(request, timeout=30))
    except urllib.error.HTTPError as e:
        return json.load(e)


def series(result, ref):
    """Each series of the answer to one query: its name, and its values that are not null."""
    out = []
    for frame in result.get("results", {}).get(ref, {}).get("frames", []):
        # an answer with no series at all
        if not frame["schema"].get("fields"):
            continue
        last = frame["schema"]["fields"][-1]
        name = frame["schema"].get("name") or last.get("config", {}).get("displayNameFromDS") or last["name"]
        values = frame["data"]["values"]
        out.append((name, [v for v in values[-1] if v is not None] if values else []))
    return out


def unread(grafana):
    """The measurements that Telegraf wrote and no panel reads, with their kind."""
    q = urllib.parse.urlencode({"db": "telegraf", "q": 'SHOW TAG VALUES WITH KEY = "metric_type"'})
    url = f"{grafana}/api/datasources/proxy/uid/{VARIABLES['${datasource}']}/query?{q}"
    answer = json.load(urllib.request.urlopen(url, timeout=30))
    written = [(s["name"], v[1]) for s in answer["results"][0].get("series", []) for v in s["values"]]
    listed = subprocess.run([sys.executable, str(GENERATOR), "--metrics"], capture_output=True, text=True,
                            check=True).stdout
    read = [line.split(" ", 1) for line in listed.strip().split("\n") if "$" not in line]
    out = []
    for name, kind in written:
        if not name.startswith(PREFIX + "_"):
            continue
        key = name[len(PREFIX) + 1:]
        if not any(k == kind and re.fullmatch(p, key) for k, p in read):
            out.append(f"{kind} {key}")
    return len(written), out


def main():
    store = sys.argv[1] == "--store"
    args = sys.argv[2:] if store else sys.argv[1:]
    if len(args) > 2:
        global PREFIX
        PREFIX = VARIABLES["${prefix}"] = args[2]
    board, grafana = json.load(open(args[0])), args[1].rstrip("/")
    seen, failures, empty, count = {}, [], [], 0
    for row, panel in panels(board["panels"]):
        targets = fill(panel["targets"])
        result = run(grafana, targets)
        for target in targets:
            count += 1
            where = f"{row} / {panel['title']} [{target['refId']}]"
            answer = result.get("results", {}).get(target["refId"], {})
            if "error" in answer or "message" in result:
                failures.append(f"{where}: {(answer.get('error') or result.get('message'))[:200]}")
                continue
            found = series(result, target["refId"])
            # a query that only an expression reads is not sent back
            if not target.get("hide") and not any(values for _, values in found):
                empty.append(where)
            seen[(row, panel["title"], target["refId"])] = found
    print(f"{count} queries run through Grafana")
    written, missing = unread(grafana)
    print(f"{written} measurements written by Telegraf, {len(missing)} of them read by no panel")
    failures += [f"read by no panel: {m}" for m in missing]
    if store:
        for where in empty:
            print("  nothing came back:", where)
    else:
        failures += [f"{where}: nothing came back" for where in empty]
        for row, title, ref, word, want in EXPECTED:
            chosen = [values for name, values in seen.get((row, title, ref), []) if word is None or word in name]
            # the middle of the load: a rate is zero before it began, and its ends are of intervals
            # that are not whole
            values = chosen[0] if chosen else []
            while values and values[0] == 0:
                values = values[1:]
            middle = values[2:-2] if len(values) > 6 else []
            if not middle:
                failures.append(f"{row} / {title} [{ref}] {word or ''}: too little to compare")
                continue
            got = sum(middle) / len(middle)
            ok = abs(got - want) <= 0.03 * want
            print(f"  {'ok  ' if ok else 'WRONG'} {title} [{ref}] {word or ''}: {got:.2f}, sent {want}")
            if not ok:
                failures.append(f"{row} / {title} [{ref}] {word or ''}: {got:.2f}, and {want} was sent")
    for failure in failures:
        print("FAILED", failure)
    print("All checks passed" if not failures else f"{len(failures)} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
