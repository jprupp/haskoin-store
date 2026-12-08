"""Run as root on the node's machine of fleet-vm: mine blocks one at a time
until a new block file has appeared, or a store misses one for a minute,
and time how long each store takes to answer at the new height. Store A
is this machine's, store B the other's, which reads the block files over
NFS. Prints one line of JSON at the end:

  {"blocks": N, "new_files": [...], "worst": {"A": s, "B": s}, "missed": [...]}

Run from this machine, the times leave out the network of the test's host,
and a poll every 20 ms bounds their error.

  python3 fleet-probe.py NET ADDRESS
"""

import json
import os
import subprocess
import sys
import time
import urllib.request

NET, ADDRESS = sys.argv[1], sys.argv[2]
DATA = "/var/lib/bitcoin"
BLOCKS = f"{DATA}/regtest/blocks"
CLI = ["sudo", "-u", "bitcoin", "bitcoin-cli", "-conf=/etc/bitcoin/bitcoin.conf"]
STORES = {"A": "http://127.0.0.1:3000", "B": "http://192.0.2.21:3000"}
# a file of fastprune holds about 250 of these blocks
MOST = 400
WAIT = 60


def height(url):
    try:
        with urllib.request.urlopen(url + "/block/best?notx=true", timeout=2) as r:
            return json.load(r)["height"]
    except (OSError, ValueError, KeyError):
        return -1


def files():
    return sorted(f for f in os.listdir(BLOCKS) if f.startswith("blk"))


def cli(*args):
    return subprocess.run(CLI + list(args), check=True, capture_output=True, text=True).stdout.strip()


before = files()
worst = {k: 0.0 for k in STORES}
missed = []
n = 0
while n < MOST and files() == before:
    cli("generatetoaddress", "1", ADDRESS)
    want = int(cli("getblockcount"))
    n += 1
    start = time.monotonic()
    seen = {}
    while len(seen) < len(STORES) and time.monotonic() - start < WAIT:
        for k, url in STORES.items():
            if k not in seen and height(url) >= want:
                seen[k] = time.monotonic() - start
        time.sleep(0.02)
    for k in STORES:
        if k in seen:
            worst[k] = max(worst[k], seen[k])
        else:
            missed.append((k, want))
    if missed:
        break
print(json.dumps({"blocks": n, "new_files": [f for f in files() if f not in before],
                  "worst": {k: round(v, 3) for k, v in worst.items()}, "missed": missed}))
