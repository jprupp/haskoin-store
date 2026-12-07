#!/usr/bin/python3
"""Read the header times of a chain from a node's REST interface.

    fetch.py [--url URL] [--out FILE] [--count N]

Writes one line for each block of the node's best chain, from the genesis
block to the tip: "height time mediantime", the header's own time and its
median time past, in seconds since 1970. That is the file that gaps.py,
tail.py and figure.py read.

The node must serve its REST interface (Bitcoin Core: -rest=1; Bitcoin Cash
Node: -rest). The default URL is http://127.0.0.1:8332. The calls are
/rest/blockhashbyheight/0.json for the genesis block, then
/rest/headers/COUNT/HASH.json, which answers up to 2,000 headers of the best
chain from HASH on, the first being HASH itself; the next call starts at the
last hash received. Newer versions of Bitcoin Core name the count in a query
(/rest/headers/HASH.json?count=N) and warn that the path form is going away:
this script tries the query form first and falls back on the path form.

Not run against a real node: none was at hand when it was written. It was
run against a stand-in HTTP server that answers the documented shape (the path
form only, so the fall-back ran, with 4,500 headers in three calls), and its
parsing was run on a sample of the documented answer. The first run on a real
node should be watched: a header without a height, a time or a median time
stops it with a message.
"""
import argparse
import json
import sys
import urllib.error
import urllib.request


def parse(answer):
    """The (height, time, mediantime) of each header of a JSON answer of
    /rest/headers, in the order given. Raises ValueError for a header that
    lacks one of the three."""
    rows = []
    for header in answer:
        try:
            rows.append((int(header["height"]), int(header["time"]), int(header["mediantime"])))
        except (KeyError, TypeError) as e:
            raise ValueError("a header of the answer lacks a field: %s" % (header,)) from e
    return rows


def get(url):
    with urllib.request.urlopen(url, timeout=60) as response:
        return json.loads(response.read())


def headers_from(base, block_hash, count):
    """The headers of the best chain from a block on, as the node gives them:
    the query form of the call, else the path form."""
    try:
        answer = get("%s/rest/headers/%s.json?count=%d" % (base, block_hash, count))
    except urllib.error.HTTPError as e:
        if e.code not in (400, 404):
            raise
        answer = get("%s/rest/headers/%d/%s.json" % (base, count, block_hash))
    return answer


def hashes(answer):
    return [header["hash"] for header in answer]


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--url", default="http://127.0.0.1:8332", help="the node's REST address")
    ap.add_argument("--out", default="-", help="the file to write; - for the standard output")
    ap.add_argument("--count", type=int, default=2000, help="headers for each call (the node's most is 2,000)")
    args = ap.parse_args()
    base = args.url.rstrip("/")
    start = get("%s/rest/blockhashbyheight/0.json" % base)["blockhash"]
    out = sys.stdout if args.out == "-" else open(args.out, "w")
    last = -1
    while True:
        answer = headers_from(base, start, args.count)
        rows = [r for r in parse(answer) if r[0] > last]
        for height, time, median in rows:
            out.write("%d %d %d\n" % (height, time, median))
        if not rows:
            break
        last = rows[-1][0]
        start = hashes(answer)[-1]
        print("height %d" % last, file=sys.stderr)
        if len(answer) < args.count:
            break
    if out is not sys.stdout:
        out.close()


if __name__ == "__main__":
    main()
