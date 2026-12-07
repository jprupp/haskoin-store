# hsq: the store from the command line

## In short

`hsq` asks a haskoin-store server how it is, or for anything in its API.
It prints the answer for a person to read: a summary of `/health` with
colours, or JSON laid out and coloured.

It is one Python file, `tools/hsq/hsq` in this repository (Python 3.11 or
later, standard library only). It is not part of the Haskell package on
Hackage. Install it by copying it onto your `PATH`, for example
`install -m 755 tools/hsq/hsq /usr/local/bin/hsq`.

## Words used here

The shared words, such as store, are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **the summary** | What `hsq` prints when given no path: how the store is, in a few lines, from `/health`. |
| `NET` | The short name of a network, such as `btc`. Each network has a store of its own. |
| **unit** | The systemd unit that runs a store on this machine. A **socket unit** is the one that opens the store's Unix socket. |
| **global file** | The configuration in `/etc/hsq`, for every user of the machine. |

## Why

`curl` and `jq` can do all of this. But an operator who asks "is it
synced, and is anything wrong?" does not want to read the JSON of
`/health` each time. Since 1.16.3 a store can also listen only on a Unix
socket. That needs `curl --unix-socket`, and a URL that `curl` then
ignores. `hsq` remembers where each network's store is, over a socket,
HTTP or HTTPS, and says what it sees in a few lines.

It is a client for people. Scripts and load balancers should read
`/health` and the API as they are. `hsq --raw PATH` prints the bytes
unchanged, but the layout of the summary may change from one version to
the next.

## Use

```
hsq [-n NET]                  status summary
hsq [-n NET] -w [SECONDS]     the summary, refreshed (every 5 s by default)
hsq [-n NET] PATH             GET an API path and print the JSON, e.g. hsq /block/best
hsq [-n NET] --raw PATH       the same, without colours or layout
hsq --servers                 the configuration files, and the server of each network
hsq --init                    write a commented configuration file, if there is none
```

`-s SOCKET` and `-u URL` use another server for one run. `HSQ_NET`,
`HSQ_URL` and `HSQ_SOCKET` do the same from the environment. A path that
answers 400 or more makes `hsq` exit with 1. Colours are off when the
output is not a terminal, or with `NO_COLOR` set.

**The summary** shows the version and the network, a bar of the sync with
the height and the headers, the node that the store follows (whether its
RPC answers, its ZeroMQ messages arrive, it is out of its initial block
download, and the store follows its chain, with why not when it stopped),
the mempool (the transactions asked of the node and not yet taken in,
whether the pool is in sync with the node's, and whether the store is
reading the node's mempool again), the database (whether writes flow, the
compaction backlog, any throttling), the fleet (whether the store is its
keeper), the prices, and the checks of `/health` that fail or are
degraded. Each line has the mark of its check: green when it passes,
yellow when it is degraded, red when it fails. A store that is not ready
yet shows what it is doing instead of the sync. The summary reads the
checks of the types that it knows, by their `type`, and ignores the
others, as every client of `/health` must. The store has no peers, and
the summary shows none.

**An unknown is shown as unknown.** The node's best block is not known to
a store just started: `headers` of the check `blocks` is `null`, and the
summary says the sync is unknown, with no bar. Each number of the check `database` may be
`null` when RocksDB did not give it, and `hsq` writes "unknown" for it,
never 0. For a check that fails or is degraded, `hsq` prints its `text`
under it, and the store's own `text` under the title line when the store
is not healthy or a check is degraded. A sync is expected to fail some
checks: the blocks, and the node while it is still in its initial block
download. While a store syncs, those are left out of the list of failing
checks.

**Test.** `tools/hsq/test_summary.py` runs the summary against sample
answers of `/health`, with nulls, failing and degraded checks, a check of
a type that it does not know and a store that is preparing, and needs no
server:
`python3 tools/hsq/test_summary.py`. `hsq` does not read `/dbstats`.

**The speed of a sync.** For a store syncing on this machine, the summary
also shows blocks and megabytes a second over the last two minutes, and a
rough time left at that rate in blocks.

- The figures are read from the "Best block" lines in the journal of the
  store's systemd unit: a user unit first, then a system one. The unit is
  `haskoin-store-NET` unless the configuration names another. It does not
  matter whether `hsq` reaches the store by its socket or by a URL.
- A store on another machine has no lines here, and the line is left out.
  But a URL to a remote store, with a store of the same unit syncing
  here, would show the local one's speed.
- Take the time left as a rough guide. Block sizes vary more than a
  hundredfold over a chain's history, so it can be far off either way. On
  one Bitcoin Cash sync it said seven hours for what took an hour and a
  quarter.

## Configuration

Two TOML files, read in order: `/etc/hsq/config.toml` for everyone, then
`~/.config/hsq/config.toml` for you (`HSQ_CONFIG` names another). Your
file overrides the global one. A top-level key replaces the global one,
and a network's section is merged key by key.
`tools/hsq/config.example.toml` is a global file for a server that runs
four networks behind socket units.

```toml
network = "btc"          # the network when -n is not given

[btc]
socket = "/run/user/1000/haskoin-store/btc.sock"
url    = "https://api.haskoin.com/btc"
unit   = "haskoin-store-btc"   # optional; this is the default

[bch]
url = "https://api.haskoin.com/bch"
```

The default network is `btc`, the largest, as the store's own default is.
A configuration file that you already have is never rewritten.

A network can have a `url`, a `socket`, or both. The socket is used when
both are set, unless `-u` is given. A network with neither uses
`https://api.haskoin.com/NET`. A URL may have a path prefix, as behind a
proxy that serves several networks.

Run without a file of your own, `hsq` writes one. When there is a global
file, it is a commented template that changes nothing. Otherwise it is a
working example that uses the public API. A user without a writable home
goes on without one.

## Errors

`hsq` says in one line what went wrong: no socket at the path (is the
socket unit running?), no permission to open it (join the group that owns
it, or use `-u URL`), a refused connection, no answer within the time
limit, a TLS or DNS failure, an unknown network, or a URL that is not
`http://` or `https://`.
