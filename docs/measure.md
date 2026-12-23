# Measuring a store

`scripts/measure.py` (Python 3, standard library only) measures a store against real files and real
servers. It has four commands. Every host, port, folder, URL and network is an argument; there are
no defaults. It only reads from nodes and from stores that are already running (GET requests).
`scripts/test-measure.py` tests it on a dummy HTTP server and a fake store.

| Command | What it does | Output |
|---|---|---|
| `build` | Starts the store on a **new, empty** folder (it refuses any other) and waits until `/health` says `ok`. | Time to first answer and to in sync, peak memory, size of each table. |
| `restart` | Starts the store on an existing folder, waits until `/health` says `ok`, stops it with SIGINT. `--times N` repeats. | Time to in sync, peak memory. |
| `compare` | Asks two running stores for the same routes and compares status and body byte by byte. | Only the differences: route, status, size, first different byte, 80 bytes of context. |
| `timing` | Asks two or more running stores for the same routes and times each answer. | Per route and base: p50, p99, answers other than 200, and the ratio of the second base to the first. |

A **table** is a file name up to its first dot, so `txids.397.idx` and `txids.397.dir` are the table
`txids`. Peak memory is the highest sum of resident sizes over the store's process tree, sampled twice
a second, and the kernel's own peak (`VmHWM`) for the main process.

Routes come from a file (`scripts/measure-routes.txt` holds the routes of `scripts/bench-web.sh`).
`{height}`, `{hash}`, `{txid}` and `{address}` are filled from blocks sampled through the first base
URL, half from the newest 200 blocks and half from the older half of the chain, so that recent and
old data are both read. `{xpub}` comes from `--xpub`. The seed makes the sample repeatable.

Each command prints a short summary and writes the details (JSON) to a new file given by `--details`.
The store's cookie is read from `--cookie-file`, goes only into the store's command line, and is not
printed or logged. Run a build under `job run` or `capped`, as every big program.
