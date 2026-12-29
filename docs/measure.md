# Measuring a store

`scripts/measure.py` (Python 3, standard library only) measures a store against real files and real
servers. It has five commands. Every host, port, folder, URL and network is an argument; there are
no defaults. It only reads from nodes and from stores that are already running (GET requests).
`scripts/test-measure.py` tests it on a dummy HTTP server and a fake store; it needs wrk.

| Command | What it does | Output |
|---|---|---|
| `build` | Starts the store on a **new, empty** folder (it refuses any other) and waits until `/health` says `ok`. | Time to first answer and to in sync, peak memory, size of each table. |
| `restart` | Starts the store on an existing folder, waits until `/health` says `ok`, stops it with SIGINT. `--times N` repeats. | Time to in sync, peak memory. |
| `compare` | Asks two running stores for the same routes and compares status and body byte by byte. | Only the differences: route, status, size, first different byte, 80 bytes of context. |
| `timing` | Asks two or more running stores for the same routes and times each answer. | Per route and base: p50, p99, answers other than 200, and the ratio of the second base to the first. |
| `load` | Loads each base with many connections, using [wrk](https://github.com/wg/wrk). | Requests/s, p99. |

A **table** is a file name up to its first dot, so `txids.397.idx` and `txids.397.dir` are the table
`txids`. Peak memory is the highest sum of resident sizes over the store's process tree, sampled twice
a second, and the kernel's own peak (`VmHWM`) for the main process.

Routes come from a file; `scripts/measure-routes.txt` has every endpoint that the script can fill.
`{height}`, `{hash}`, `{txid}` and `{address}` are filled from blocks sampled through the first base
URL, half from the newest 200 blocks and half from the older half of the chain, so that recent and
old data are both read. `{addresses}` and `{actives}` are all the sampled addresses at once. The seed
makes the sample repeatable. `{xpub}` comes from `--xpub`, and `--address` adds a large address, which
is reported on its own.

## Comparing two versions

Run the two stores side by side on equal copies of one database, on a quiet machine, then:

```sh
M="scripts/measure.py"
OLD=http://127.0.0.1:3000 NEW=http://127.0.0.1:3001
IN="--routes scripts/measure-routes.txt --samples 20 --seed 1 --request-timeout 60"
$M compare --base $OLD --base $NEW $IN --threads 4 --details compare.json
$M timing --base $OLD --base $NEW $IN --requests 50 --warmup 2 --concurrency 1 --details timing.json
$M load --base $OLD --base $NEW $IN --connections 32 --connections 128 --duration 20 --warmup 30 \
  --rounds 2 --threads 2 --details load.json
```

`load --per-route` loads each route alone, to find which one is slow. To time a catch-up with the
chain, run `restart` on a copy of a folder that was stopped some hours before.

## Keys and addresses

These measurements may run on mainnet, where sizes are real. Use only keys that are not sensitive:
those of published test vectors, such as BIP32's or those of the BIP39 phrase `abandon ... about`,
and addresses that are publicly known. Never use the key or the requests of a real wallet or user,
and do not commit the details files: they hold the URLs and inputs of your run.

Each command prints a short summary and writes the details (JSON) to a new file given by `--details`.
The store's cookie is read from `--cookie-file`, goes only into the store's command line, and is not
printed or logged.
