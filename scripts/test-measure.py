#!/usr/bin/env python3
"""Test of measure.py with a dummy HTTP server and a fake store; no real chain.
   python3 -I scripts/test-measure.py"""
import json, os, shutil, socket, stat, subprocess, sys, tempfile, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

M = str(Path(__file__).resolve().parent / "measure.py")
TX = "ab" * 32

def server(salt=""):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_GET(self):
            p = self.path
            if p.startswith("/block/best"):
                o = {"height": 1000}
            elif p.startswith("/block/height/"):
                h = int(p.rsplit("/", 1)[1])
                o = [{"hash": "%064x" % h, "height": h, "tx": [TX]}]
            elif p.startswith("/transaction/"):
                o = {"outputs": [{"address": "addr1"}]}
            elif p.startswith("/health"):
                o = {"ok": True}
            else:
                o = {"path": p, "x": salt if "limit=100" in p else ""}
            b = json.dumps(o).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    s = ThreadingHTTPServer(("127.0.0.1", 0), H)
    s.handle_error = lambda *a: None  # wrk drops its connections when its time is up
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s, "http://127.0.0.1:%d" % s.server_address[1]

def run(*args):
    return subprocess.run([sys.executable, "-I", M, *args], capture_output=True, text=True)

def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what)
    if not cond: check.bad += 1
check.bad = 0

t = Path(tempfile.mkdtemp())
(t / "routes").write_text("/block/{hash}\n/address/{address}/x?limit=100\n/xpub/{xpub}\n/health\n")
s1, u1 = server(); s2, u2 = server("DIFF")
common = ["--routes", str(t / "routes"), "--samples", "4", "--seed", "1", "--request-timeout", "5"]

r = run("compare", "--base", u1, "--base", u1, *common, "--threads", "2", "--details", str(t / "c1.json"))
check(r.returncode == 0 and "0 different" in r.stdout and "skipped (no input): /xpub/{xpub}" in r.stdout, "compare: same stores, xpub route skipped")
r = run("compare", "--base", u1, "--base", u2, *common, "--xpub", "X", "--threads", "2", "--details", str(t / "c2.json"))
d = json.loads((t / "c2.json").read_text())
check(r.returncode == 1 and len(d["differences"]) == 4 and r.stdout.count("DIFF /") == 4, "compare: finds the 4 differing answers, only those")
check(all(x["first_diff_offset"] > 0 for x in d["differences"]), "compare: offset of the first different byte")
r = run("compare", "--base", u1, "--base", u1, *common, "--threads", "2", "--details", str(t / "c2.json"))
check(r.returncode == 2, "compare: refuses an existing details file")
r = run("timing", "--base", u1, "--base", u2, *common, "--xpub", "X", "--requests", "10", "--warmup", "1", "--concurrency", "2", "--details", str(t / "t.json"))
td = json.loads((t / "t.json").read_text())
check(r.returncode == 0 and len(td["routes"]) == 4 and "x" in r.stdout, "timing: 4 routes, two bases")

r = run("timing", "--base", u1, "--base", u2, *common, "--address", "BIG", "--requests", "4", "--warmup", "0",
        "--concurrency", "1", "--details", str(t / "g.json"))
g = json.loads((t / "g.json").read_text())["routes"]
check(r.returncode == 0 and "/address/{address}/x?limit=100 (given)" in g, "timing: a given address on its own")

(t / "lroutes").write_text("/block/{hash}\n/list?a={addresses}&b={actives}\n")
lc = ["--routes", str(t / "lroutes"), *common[2:]]
if shutil.which("wrk"):
    r = run("load", "--base", u1, "--base", u2, *lc, "--connections", "2", "--duration", "1", "--warmup", "0",
            "--threads", "1", "--rounds", "2", "--per-route", "--details", str(t / "l.json"))
    l = json.loads((t / "l.json").read_text())["runs"] if (t / "l.json").exists() else []
    check(r.returncode == 0 and len(l) == 8 and all(x["requests"] > 0 and not x["non2xx"] for x in l),
          "load: every route, base and round")
else:
    check(False, "load: wrk is not on the PATH")

# fake store: makes files in --dir, serves /health after 1 s
fake = t / "fakestore"
fake.write_text('''#!/usr/bin/env python3
import sys, time, os, json, signal
from http.server import BaseHTTPRequestHandler, HTTPServer
a = dict(zip(sys.argv[1::2], sys.argv[2::2]))
d = a["--dir"]; os.makedirs(d, exist_ok=True)
assert "cookie-secret" in a["--node-rpc"]
open(d + "/txs.arr", "wb").write(b"x" * 1000)
open(d + "/txids.1.idx", "wb").write(b"x" * 300); open(d + "/txids.1.dir", "wb").write(b"x" * 20)
t0 = time.time(); buf = bytearray(30_000_000)
class H(BaseHTTPRequestHandler):
    def log_message(self, *x): pass
    def do_GET(self):
        ok = time.time() - t0 > 1
        b = json.dumps({"ok": ok}).encode()
        self.send_response(200 if ok else 503); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
signal.signal(signal.SIGINT, lambda *x: sys.exit(0))
HTTPServer((a["--host"], int(a["--port"])), H).serve_forever()
''')
fake.chmod(0o755)
(t / "cookie").write_text("__cookie__:cookie-secret\n")
with socket.socket() as _s:
    _s.bind(("127.0.0.1", 0))
    _port = str(_s.getsockname()[1])
sa = ["--store-bin", str(fake), "--net", "fake", "--node-rpc", "http://127.0.0.1:1", "--cookie-file", str(t / "cookie"),
      "--node-blocks", str(t / "blocks"), "--redis-url", "unix:/nonexistent", "--host", "127.0.0.1", "--port", _port,
      "--timeout", "30", "--poll", "0.3"]
(t / "full").mkdir(); (t / "full" / "f").write_text("x")
r = run("build", *sa, "--dir", str(t / "full"), "--log", str(t / "b.log"), "--details", str(t / "b.json"))
check(r.returncode == 2 and "not empty" in r.stderr, "build: refuses a folder that is not empty")
r = run("build", *sa, "--dir", str(t / "new"), "--log", str(t / "b.log"), "--details", str(t / "b.json"))
b = json.loads((t / "b.json").read_text())["result"]
check(r.returncode == 0 and b["in_sync"] and b["tables_bytes"] == {"txs": 1000, "txids": 320}, "build: in sync, table sizes")
check(b["peak_rss_tree_kib"] > 20000 and b["peak_hwm_main_kib"] > 20000, "build: peak memory seen")
check("cookie-secret" not in r.stdout + (t / "b.json").read_text(), "build: cookie not in output or details")
r = run("restart", *sa, "--dir", str(t / "new"), "--times", "2", "--log", str(t / "r.log"), "--details", str(t / "r.json"))
check(r.returncode == 0 and r.stdout.count("in sync after") == 2, "restart: two starts timed")
r = run("restart", *sa, "--dir", str(t / "nothere"), "--times", "1", "--log", str(t / "r2.log"), "--details", str(t / "r2.json"))
check(r.returncode == 2, "restart: refuses a missing folder")
print("%d failed" % check.bad); sys.exit(1 if check.bad else 0)
