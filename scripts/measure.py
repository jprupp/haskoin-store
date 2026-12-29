#!/usr/bin/env python3
"""Measures of the store: build, restart, answers and timing.

Five commands. None has a default for a host, port, folder or network, and
none writes to a node or to a store that it did not start. Python 3 standard
library only.

  measure.py build    start a store on a NEW folder and measure its build from
                      the node's files: time, peak memory, size of each table
  measure.py restart  start a store on an existing folder and time it until
                      /health says ok, then stop it
  measure.py compare  GET a list of routes from two running stores and print
                      only the answers that differ, byte by byte
  measure.py timing   time the routes against two (or more) base URLs
  measure.py load     load one or more base URLs with many connections (needs wrk)

Each command prints a short summary and writes the details (JSON) to the
file given by --details.

Routes file (for compare, timing and load): one path per line, '#' starts a
comment. A path may hold {height} {hash} {txid} {address} {addresses}
{actives} {xpub}; they are filled from inputs that the command samples from
the first base URL, half from recent blocks and half from old ones.
{addresses} is every sampled address, separated by commas, and {actives} the
same separated by '|'. {xpub} comes from --xpub, which cannot be sampled. A
route with a placeholder that has no value is skipped, and the summary says
so. An address given with --address also fills {address}, as a route of its
own, to measure addresses larger than a sample finds.

Only GET requests are sent. The cookie of a node is read from a file and goes
into the store's command line only; it is never printed or logged.
"""
import argparse
import hashlib
import json
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


# ---------------------------------------------------------------- common

def die(msg, code=2):
    print("error: " + msg, file=sys.stderr)
    sys.exit(code)


def get(url, timeout):
    """(status, body bytes); status 0 and the error text for a failure."""
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except Exception as e:  # connection refused, timeout, reset
        return 0, ("<%s: %s>" % (type(e).__name__, e)).encode()


def healthy(base, timeout=5):
    st, body = get(base + "/health", timeout)
    if st == 0:
        return None  # not answering
    try:
        return bool(json.loads(body).get("ok"))
    except Exception:
        return False


def table_sizes(folder):
    """Bytes per table. A table is the file name up to its first dot, so
    txids.397.idx and txids.397.dir are both 'txids'. Also the total."""
    tables, total = {}, 0
    for root, _, files in os.walk(folder):
        for f in files:
            p = os.path.join(root, f)
            try:
                n = os.path.getsize(p)
            except OSError:
                continue  # removed by a fold while we walk
            rel = os.path.relpath(root, folder)
            key = f.split(".", 1)[0]
            if rel != ".":
                key = rel + "/" + key
            tables[key] = tables.get(key, 0) + n
            total += n
    return tables, total


def human(n):
    for u in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or u == "TiB":
            return "%.1f %s" % (n, u) if u != "B" else "%d B" % n
        n /= 1024.0


def write_details(path, obj):
    p = Path(path)
    if p.exists():
        die("--details %s exists; give a new file" % path)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(obj, indent=2, sort_keys=True) + "\n")


# ------------------------------------------------- store process, memory

def children_of(pid):
    """pids of pid and all its descendants, from /proc."""
    ppid = {}
    for d in os.listdir("/proc"):
        if d.isdigit():
            try:
                with open("/proc/%s/stat" % d) as f:
                    s = f.read()
                ppid[int(d)] = int(s[s.rindex(")") + 2:].split()[1])
            except (OSError, ValueError, IndexError):
                pass
    out, todo = {pid}, [pid]
    while todo:
        cur = todo.pop()
        for p, pp in ppid.items():
            if pp == cur and p not in out:
                out.add(p)
                todo.append(p)
    return out


def status_kb(pid, field):
    try:
        with open("/proc/%d/status" % pid) as f:
            for line in f:
                if line.startswith(field + ":"):
                    return int(line.split()[1])
    except (OSError, ValueError):
        pass
    return 0


class Watch(threading.Thread):
    """Samples the memory of a process tree until stopped. Peak of the sum of
    resident sizes of the tree, and the highest VmHWM that the main process
    reported (the kernel's own peak, which a sample cannot miss)."""

    def __init__(self, pid, every=0.5):
        super().__init__(daemon=True)
        self.pid, self.every = pid, every
        self.peak_rss_kb = self.peak_hwm_kb = 0
        self._halt = threading.Event()

    def run(self):
        while not self._halt.is_set():
            self.peak_rss_kb = max(
                self.peak_rss_kb,
                sum(status_kb(p, "VmRSS") for p in children_of(self.pid)))
            self.peak_hwm_kb = max(self.peak_hwm_kb, status_kb(self.pid, "VmHWM"))
            self._halt.wait(self.every)

    def stop(self):
        self._halt.set()
        self.join()


def store_command(a):
    """The store's command line. Its cookie is never printed: show() hides it."""
    cmd = [a.store_bin, "--net", a.net, "--dir", a.dir,
           "--node-rpc", a.node_rpc, "--node-blocks", a.node_blocks,
           "--redis-url", a.redis_url, "--host", a.host, "--port", str(a.port)]
    return cmd + list(a.extra)


def with_cookie(a):
    """Put the cookie into the RPC URL, unless the URL already has a login."""
    if "@" in a.node_rpc:
        return a.node_rpc
    cookie = Path(a.cookie_file).read_text().strip()
    scheme, rest = a.node_rpc.split("://", 1)
    return "%s://%s@%s" % (scheme, cookie, rest)


def run_store(a, log_path, label):
    """Start the store, wait until it is in sync, measure, stop it. Returns
    the figures. The store's output goes to log_path."""
    base = "http://%s:%d" % (a.host, a.port)
    real_rpc = a.node_rpc
    a.node_rpc = with_cookie(a)
    cmd = store_command(a)
    a.node_rpc = real_rpc
    with open(log_path, "wb") as log:
        t0 = time.monotonic()
        proc = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT,
                                stdin=subprocess.DEVNULL, start_new_session=True)
        watch = Watch(proc.pid)
        watch.start()
        first_answer = None
        synced = None
        exit_code = None
        deadline = t0 + a.timeout
        try:
            while time.monotonic() < deadline:
                rc = proc.poll()
                if rc is not None:
                    exit_code = rc
                    break
                h = healthy(base)
                now = time.monotonic() - t0
                if h is not None and first_answer is None:
                    first_answer = now
                if h:
                    synced = now
                    break
                time.sleep(a.poll)
            sizes_at_sync = table_sizes(a.dir) if synced is not None else None
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGINT)  # the store's own clean stop
                try:
                    proc.wait(timeout=a.stop_wait)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGTERM)
                    proc.wait()
            watch.stop()
    return {
        "label": label,
        "in_sync": synced is not None,
        "seconds_to_first_answer": first_answer,
        "seconds_to_in_sync": synced,
        "exit_code_before_sync": exit_code,
        "timed_out": synced is None and exit_code is None,
        "peak_rss_tree_kib": watch.peak_rss_kb,
        "peak_hwm_main_kib": watch.peak_hwm_kb,
        "tables_bytes": sizes_at_sync[0] if sizes_at_sync else None,
        "total_bytes": sizes_at_sync[1] if sizes_at_sync else None,
        "log": str(log_path),
    }


def store_args(p):
    p.add_argument("--store-bin", required=True, help="the haskoin-store program")
    p.add_argument("--net", required=True, help="network name, as the store's --net")
    p.add_argument("--node-rpc", required=True,
                   help="node RPC URL without login (http://HOST:PORT); the login "
                        "comes from --cookie-file unless the URL has one")
    p.add_argument("--cookie-file", help="the node's .cookie file")
    p.add_argument("--node-blocks", required=True, help="the node's blocks folder")
    p.add_argument("--redis-url", required=True)
    p.add_argument("--host", required=True, help="address the store listens on")
    p.add_argument("--port", required=True, type=int)
    p.add_argument("--timeout", type=float, required=True,
                   help="seconds to wait for the store to be in sync")
    p.add_argument("--poll", type=float, default=2.0, help="seconds between /health asks")
    p.add_argument("--stop-wait", type=float, default=120.0,
                   help="seconds the store gets to stop after SIGINT")
    p.add_argument("--details", required=True, help="new JSON file for the details")
    p.add_argument("--log", required=True, help="new file for the store's output")
    p.add_argument("extra", nargs="*", help="after --: more flags for the store")


def check_store_args(a):
    if "@" not in a.node_rpc and not a.cookie_file:
        die("give --cookie-file, or a --node-rpc with a login")
    if not os.access(a.store_bin, os.X_OK):
        die("--store-bin %s is not executable" % a.store_bin)
    if os.path.exists(a.log):
        die("--log %s exists; give a new file" % a.log)
    if os.path.exists(a.details):
        die("--details %s exists; give a new file" % a.details)


def print_run(r):
    if r["in_sync"]:
        print("in sync after %.1f s (first answer %s s)" % (
            r["seconds_to_in_sync"],
            "%.1f" % r["seconds_to_first_answer"] if r["seconds_to_first_answer"] is not None else "-"))
    elif r["timed_out"]:
        print("NOT in sync: gave up at the timeout")
    else:
        print("NOT in sync: the store exited with status %s" % r["exit_code_before_sync"])
    print("peak memory: %s (tree), %s (main process, kernel's figure)" % (
        human(r["peak_rss_tree_kib"] * 1024), human(r["peak_hwm_main_kib"] * 1024)))
    if r["tables_bytes"] is not None:
        for k, v in sorted(r["tables_bytes"].items(), key=lambda kv: -kv[1]):
            print("  %-28s %12s" % (k, human(v)))
        print("  %-28s %12s" % ("TOTAL", human(r["total_bytes"])))
    print("details: see --details; store output: %s" % r["log"])


# ------------------------------------------------------------- build

def cmd_build(a):
    check_store_args(a)
    d = Path(a.dir)
    if d.exists():
        if not d.is_dir():
            die("--dir %s is not a folder" % d)
        if any(d.iterdir()):
            die("--dir %s is not empty; the build writes only into a new, empty folder" % d)
    else:
        d.mkdir(parents=True)
    r = run_store(a, a.log, "build")
    write_details(a.details, {"command": "build", "net": a.net, "result": r})
    print_run(r)
    return 0 if r["in_sync"] else 1


# ----------------------------------------------------------- restart

def cmd_restart(a):
    check_store_args(a)
    d = Path(a.dir)
    if not d.is_dir() or not any(d.iterdir()):
        die("--dir %s must be an existing store folder (use build for a new one)" % d)
    before = table_sizes(a.dir)[1]
    rs = []
    for i in range(a.times):
        lg = a.log if a.times == 1 else "%s.%d" % (a.log, i + 1)
        if os.path.exists(lg):
            die("%s exists" % lg)
        rs.append(run_store(a, lg, "restart %d" % (i + 1)))
    write_details(a.details, {"command": "restart", "net": a.net,
                              "bytes_before": before, "results": rs})
    for r in rs:
        print("%s:" % r["label"])
        print_run(r)
    return 0 if all(r["in_sync"] for r in rs) else 1


# --------------------------------------------------- sampling, routes

PLACEHOLDER = re.compile(r"\{(height|hash|txid|addresses|actives|address|xpub)\}")


def load_routes(path):
    routes = []
    for line in Path(path).read_text().splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            routes.append(line)
    if not routes:
        die("no routes in %s" % path)
    return routes


def json_get(base, path, timeout):
    st, body = get(base + path, timeout)
    if st != 200:
        die("sampling: GET %s%s answered %s" % (base, path, st))
    return json.loads(body)


def sample_inputs(base, n, seed, timeout):
    """n/2 inputs from the newest blocks, n - n/2 from old ones (the older half of
    the chain). Each input is a dict with label, height, hash, txid, address."""
    best = json_get(base, "/block/best?notx=true", timeout)["height"]
    rng = random.Random(seed)
    recent_n = n // 2
    old_n = n - recent_n
    recent = rng.sample(range(max(1, best - 200), best + 1), min(recent_n, min(best, 201)))
    old = rng.sample(range(1, max(2, best // 2)), min(old_n, max(1, best // 2 - 1)))
    out = []
    for label, heights in (("recent", recent), ("old", old)):
        for h in heights:
            blocks = json_get(base, "/block/height/%d" % h, timeout)
            blk = blocks[0] if isinstance(blocks, list) else blocks
            txid = rng.choice(blk["tx"])
            tx = json_get(base, "/transaction/" + txid, timeout)
            addrs = [o["address"] for o in tx.get("outputs", []) if o.get("address")]
            out.append({"label": label, "height": h, "hash": blk["hash"],
                        "txid": txid, "address": rng.choice(addrs) if addrs else None})
    return best, out


def expand(routes, samples, xpubs, addresses=()):
    """(route text, path, label) for every route and input. Returns also the
    routes skipped for a placeholder without a value. A route filled with a
    given address has " (given)" after its text, to be reported on its own."""
    found = [s["address"] for s in samples if s.get("address")]
    every = {"addresses": ",".join(found), "actives": "%7C".join(found)} if found else {}
    jobs, skipped = [], []

    def fill(route, values):
        return PLACEHOLDER.sub(lambda m: str(values[m.group(1)]), route)

    for r in routes:
        names = set(PLACEHOLDER.findall(r))
        before = len(jobs)
        inputs = [dict(every, xpub=x, label="xpub") for x in xpubs] or [every]
        if not names:
            jobs.append((r, r, "fixed"))
        elif names <= {"xpub", "addresses", "actives"}:
            for v in inputs if "xpub" in names else [every]:
                if names <= v.keys():
                    jobs.append((r, fill(r, v), v.get("label", "sampled")))
        else:
            for s in samples:
                v = dict(inputs[0], **{k: x for k, x in s.items() if x is not None})
                if names <= v.keys():
                    jobs.append((r, fill(r, v), s["label"]))
            if "address" in names and samples:
                for a in addresses:
                    v = dict(inputs[0], **{k: x for k, x in samples[0].items() if x is not None})
                    v["address"] = a
                    if names <= v.keys():
                        jobs.append((r + " (given)", fill(r, v), "given"))
        if len(jobs) == before:
            skipped.append(r)
    return jobs, skipped


def common_sampling(p):
    p.add_argument("--routes", required=True, help="file with one route per line")
    p.add_argument("--samples", type=int, required=True,
                   help="number of blocks to take inputs from (half recent, half old)")
    p.add_argument("--seed", type=int, required=True, help="seed of the sampling")
    p.add_argument("--xpub", action="append", default=[], help="an xpub for {xpub}; repeatable")
    p.add_argument("--address", action="append", default=[],
                   help="one more address for {address}, reported on its own; repeatable")
    p.add_argument("--request-timeout", type=float, required=True)
    p.add_argument("--details", required=True, help="new JSON file for the details")


# ---------------------------------------------------------- compare

def first_diff(x, y):
    n = min(len(x), len(y))
    i = next((k for k in range(n) if x[k] != y[k]), n)
    return i


def clip(b, i):
    s = b[max(0, i - 30): i + 50]
    return s.decode("utf-8", "replace").replace("\n", "\\n")


def cmd_compare(a):
    if len(a.base) != 2:
        die("compare takes exactly two --base URLs")
    A, B = [u.rstrip("/") for u in a.base]
    routes = load_routes(a.routes)
    best_a, samples = sample_inputs(A, a.samples, a.seed, a.request_timeout)
    best_b = json_get(B, "/block/best?notx=true", a.request_timeout)["height"]
    if best_a != best_b and not a.allow_height_gap:
        die("the stores are at heights %d and %d; wait, or pass --allow-height-gap "
            "(routes near the tip will then differ)" % (best_a, best_b))
    jobs, skipped = expand(routes, samples, a.xpub, a.address)
    ign = re.compile(a.ignore.encode()) if a.ignore else None

    def one(job):
        route, path, label = job
        sa, ba = get(A + path, a.request_timeout)
        sb, bb = get(B + path, a.request_timeout)
        if ign:
            ba, bb = ign.sub(b"", ba), ign.sub(b"", bb)
        return job, sa, sb, ba, bb

    diffs, same = [], 0
    with ThreadPoolExecutor(a.threads) as ex:
        for job, sa, sb, ba, bb in ex.map(one, jobs):
            if sa == sb and ba == bb:
                same += 1
                continue
            i = first_diff(ba, bb)
            diffs.append({"route": job[0], "path": job[1], "input": job[2],
                          "status": [sa, sb], "size": [len(ba), len(bb)],
                          "sha256": [hashlib.sha256(ba).hexdigest(), hashlib.sha256(bb).hexdigest()],
                          "first_diff_offset": i,
                          "context": [clip(ba, i), clip(bb, i)]})
    write_details(a.details, {"command": "compare", "bases": [A, B], "best": [best_a, best_b],
                              "samples": samples, "requests": len(jobs), "same": same,
                              "differences": diffs, "skipped_routes": skipped})
    for d in diffs:
        print("DIFF %s  status %s  size %s  at byte %d" % (
            d["path"], d["status"], d["size"], d["first_diff_offset"]))
        print("   A: ...%s" % d["context"][0])
        print("   B: ...%s" % d["context"][1])
    print("%d requests, %d identical, %d different; skipped routes: %d; best %d / %d" % (
        len(jobs), same, len(diffs), len(skipped), best_a, best_b))
    for r in skipped:
        print("  skipped (no input): " + r)
    return 1 if diffs else 0


# ----------------------------------------------------------- timing

def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(q * len(xs)))] if xs else float("nan")


def cmd_timing(a):
    bases = [u.rstrip("/") for u in a.base]
    if len(bases) < 2:
        die("timing takes two or more --base URLs")
    routes = load_routes(a.routes)
    best, samples = sample_inputs(bases[0], a.samples, a.seed, a.request_timeout)
    jobs, skipped = expand(routes, samples, a.xpub, a.address)
    by_route = {}
    for route, path, _ in jobs:
        by_route.setdefault(route, []).append(path)
    result = {}
    for route, paths in by_route.items():
        for base in bases:
            ms, bad = [], 0
            for _ in range(a.warmup):
                get(base + paths[0], a.request_timeout)
            lock = threading.Lock()
            todo = [paths[i % len(paths)] for i in range(a.requests)]

            def one(p, base=base):
                t = time.perf_counter()
                st, _ = get(base + p, a.request_timeout)
                dt = (time.perf_counter() - t) * 1000
                with lock:
                    ms.append(dt)
                    nonlocal bad
                    if st != 200:
                        bad += 1

            with ThreadPoolExecutor(a.concurrency) as ex:
                list(ex.map(one, todo))
            result.setdefault(route, {})[base] = {
                "n": len(ms), "non200": bad, "mean_ms": sum(ms) / len(ms),
                "p50_ms": pct(ms, .5), "p99_ms": pct(ms, .99), "max_ms": max(ms)}
    write_details(a.details, {"command": "timing", "bases": bases, "best": best,
                              "concurrency": a.concurrency, "requests_per_route": a.requests,
                              "samples": samples, "skipped_routes": skipped, "routes": result})
    print("%-44s %s" % ("route (p50 ms / p99 ms, non-200)",
                        "  ".join("%-22s" % ("base %d" % (i + 1)) for i in range(len(bases)))))
    for route, per in result.items():
        cells = []
        for b in bases:
            r = per[b]
            cells.append("%-22s" % ("%.1f / %.1f%s" % (r["p50_ms"], r["p99_ms"],
                                                         " !%d" % r["non200"] if r["non200"] else "")))
        ratio = per[bases[1]]["p50_ms"] / per[bases[0]]["p50_ms"] if per[bases[0]]["p50_ms"] else float("nan")
        print("%-44s %s  x%.2f" % (route[:44], "  ".join(cells), ratio))
    print("ratio = p50 of base 2 over base 1. %d routes, %d skipped for lack of input. best %d" % (
        len(result), len(skipped), best))
    for i, b in enumerate(bases):
        print("  base %d = %s" % (i + 1, b))
    return 0


# ------------------------------------------------------------- load

# Each thread of wrk walks the list of paths from its own place in it. The
# percentiles are wrk's, over all the requests of the run.
LOAD_SCRIPT = """
local count = 0
function setup(thread)
  thread:set("first", count)
  count = count + 1
end
function init(args)
  paths = {}
  for line in io.lines(args[1]) do paths[#paths + 1] = line end
  next_path = first * 7
end
function request()
  next_path = next_path + 1
  return wrk.format("GET", paths[next_path % #paths + 1])
end
function done(summary, latency)
  local e = summary.errors
  io.write(string.format(
    'RESULT {"requests":%d,"seconds":%.6f,"non2xx":%d,"socket_errors":%d,' ..
    '"p50_ms":%.3f,"p90_ms":%.3f,"p99_ms":%.3f,"max_ms":%.3f}\\n',
    summary.requests, summary.duration / 1e6, e.status,
    e.connect + e.read + e.write + e.timeout,
    latency:percentile(50) / 1000, latency:percentile(90) / 1000,
    latency:percentile(99) / 1000, latency.max / 1000))
end
"""


def run_wrk(a, base, paths, conns, seconds, folder):
    """The figures of one run of wrk over the paths."""
    u = urllib.parse.urlsplit(base)
    (folder / "paths").write_text("".join(u.path + p + "\n" for p in paths))
    (folder / "load.lua").write_text(LOAD_SCRIPT)
    cmd = [a.wrk, "-t", str(min(a.threads, conns)), "-c", str(conns), "-d", "%ds" % seconds,
           "--timeout", "%ds" % a.request_timeout, "-s", str(folder / "load.lua"),
           "%s://%s/" % (u.scheme, u.netloc), "--", str(folder / "paths")]
    p = subprocess.run(cmd, capture_output=True, text=True)
    lines = [l for l in p.stdout.splitlines() if l.startswith("RESULT ")]
    if p.returncode != 0 or not lines:
        die("wrk failed (status %d): %s" % (p.returncode, p.stderr.strip() or p.stdout.strip()))
    r = json.loads(lines[-1][len("RESULT "):])
    r["requests_per_second"] = r["requests"] / r["seconds"] if r["seconds"] else 0.0
    return r


def cmd_load(a):
    if not shutil.which(a.wrk):
        die("no program %s; give --wrk" % a.wrk)
    bases = [u.rstrip("/") for u in a.base]
    routes = load_routes(a.routes)
    best, samples = sample_inputs(bases[0], a.samples, a.seed, a.request_timeout)
    jobs, skipped = expand(routes, samples, a.xpub, a.address)
    sets = {}
    for route, path, _ in jobs:
        sets.setdefault(route if a.per_route else "all routes", []).append(path)
    rng = random.Random(a.seed)
    for paths in sets.values():
        rng.shuffle(paths)
    runs = []
    with tempfile.TemporaryDirectory() as d:
        for round_ in range(a.rounds):
            # the other way round every second time, so that no base always goes first
            for base in bases if round_ % 2 == 0 else bases[::-1]:
                for name, paths in sets.items():
                    if a.warmup:
                        run_wrk(a, base, paths, a.connections[0], a.warmup, Path(d))
                    for c in a.connections:
                        r = run_wrk(a, base, paths, c, a.duration, Path(d))
                        r.update(base=base, routes=name, connections=c, round=round_ + 1)
                        runs.append(r)
                        print("round %d base %d  c=%-4d %9.1f req/s  p50 %8.1f  p99 %8.1f ms  "
                              "non-2xx/3xx %d  socket errors %d  %s" % (
                                  round_ + 1, bases.index(base) + 1, c, r["requests_per_second"],
                                  r["p50_ms"], r["p99_ms"], r["non2xx"], r["socket_errors"], name),
                              flush=True)
    write_details(a.details, {"command": "load", "bases": bases, "best": best, "samples": samples,
                              "skipped_routes": skipped, "seconds": a.duration, "runs": runs})
    for i, b in enumerate(bases):
        print("base %d = %s" % (i + 1, b))
    for r in skipped:
        print("skipped (no input): " + r)
    return 0


# -------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)

    b = sub.add_parser("build", help="build a store on a new folder")
    store_args(b)
    b.add_argument("--dir", required=True, help="the NEW, empty folder for the store")
    b.set_defaults(fn=cmd_build)

    r = sub.add_parser("restart", help="time a start on an existing folder")
    store_args(r)
    r.add_argument("--dir", required=True, help="the existing store folder")
    r.add_argument("--times", type=int, required=True, help="how many starts")
    r.set_defaults(fn=cmd_restart)

    c = sub.add_parser("compare", help="byte comparison of two stores' answers")
    c.add_argument("--base", action="append", required=True, help="base URL, twice")
    common_sampling(c)
    c.add_argument("--threads", type=int, required=True)
    c.add_argument("--ignore", help="regex removed from both bodies before the comparison")
    c.add_argument("--allow-height-gap", action="store_true")
    c.set_defaults(fn=cmd_compare)

    t = sub.add_parser("timing", help="time the routes against base URLs")
    t.add_argument("--base", action="append", required=True, help="base URL, twice or more")
    common_sampling(t)
    t.add_argument("--requests", type=int, required=True, help="requests per route and base")
    t.add_argument("--warmup", type=int, required=True)
    t.add_argument("--concurrency", type=int, required=True)
    t.set_defaults(fn=cmd_timing)

    w = sub.add_parser("load", help="load base URLs with many connections")
    w.add_argument("--base", action="append", required=True, help="base URL, once or more")
    common_sampling(w)
    w.add_argument("--connections", type=int, action="append", required=True, help="repeatable")
    w.add_argument("--duration", type=int, required=True, help="seconds of each run")
    w.add_argument("--warmup", type=int, required=True, help="seconds of load before the runs, not counted")
    w.add_argument("--rounds", type=int, default=1, help="times over the bases, the order turned each time")
    w.add_argument("--threads", type=int, required=True, help="threads of wrk")
    w.add_argument("--per-route", action="store_true", help="load each route alone, not all together")
    w.add_argument("--wrk", default="wrk", help="the wrk program")
    w.set_defaults(fn=cmd_load)

    a = ap.parse_args()
    if a.cmd in ("build", "restart") and a.extra and a.extra[0] == "--":
        a.extra = a.extra[1:]
    sys.exit(a.fn(a))


if __name__ == "__main__":
    main()
