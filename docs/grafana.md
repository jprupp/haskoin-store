# A Grafana dashboard for the store

`tools/grafana/haskoin-store.json` is a dashboard for Grafana. It shows
what a store says of itself through its metrics, read from InfluxDB.

## In short

A store can send figures about itself as it runs: how many requests it
answers, how long they take, how long it takes to import a block, what its
database, its xpub cache and its memory do. The README lists them under
"StatsD". This dashboard draws them: eight rows, 42 panels.

The store sends each figure as it happens, one small message for each:
a request took 12 ms, a block is at height 978,000. Of the commonest it
sends one in ten. Telegraf takes these messages in, sums them up every
ten seconds (how many, their total, their percentiles, the last value),
and writes the sums to InfluxDB. The dashboard reads those sums.

It works with a store as it is built, pointed at a Telegraf set up as
shown below. It was checked against a real Telegraf, InfluxDB and
Grafana with a known load, and with a real store on regtest; not yet
against a store in production.

## Words used here

The shared words (store, node, the pool, xpub, the cache) are in
[README.md](README.md). This page adds these.

| Word | What it means here |
| --- | --- |
| **StatsD** | A simple way for a program to send figures out, one small message over UDP for each. The store speaks it with `--statsd-host`. |
| **Telegraf** | A program that takes in figures, StatsD messages among them, sums them up, and writes the sums to a database every so often. |
| **InfluxDB** | A database of figures over time. Grafana reads it. |
| **InfluxQL** | The language in which InfluxDB is asked, like SQL. The dashboard's queries are written in it. |
| **measurement** | InfluxDB's word for one named series of figures, like a table. Each metric of the store is one. |
| **field** | One column of a measurement: `value` of a counter, `count` or `95_percentile` of a timing. |
| **metric** | One figure that the store measures, with a name, such as `store.blocks`. |
| **counter**, **gauge**, **timing** | The three kinds of metric: a count of things that happened, a value now, and how long something took. The store sends no other kind. |
| **sample** | One message of the store: one increment of a counter, one timing, one value of a gauge. |
| **sampling rate** | For some counters and timings, the store sends one sample in ten, marked as such (`@0.1`), and Telegraf counts each of those ten times. |
| **interval** | Telegraf's ten seconds: it writes the sums of each interval as one point of each measurement. |
| **bucket** | The time that one point of a graph stands for. Grafana chooses it from the time shown: ten seconds at least, a minute or more over hours. |
| **percentile** | Of many timings, the one below which a share of them fall: at 95, nineteen in twenty were faster. |
| **prefix** | What the name of every metric of a store starts with: `haskoin_store`, then the network, as `haskoin_store.btc` (`statsdPrefix` of `app/Main.hs`). |
| **kind of request** | One endpoint of the API, as the metrics name it: `address_balance`, `xpub_balances`, `transaction`. |

## What it needs

1. **A store with `--statsd-host` and `--statsd-port`** pointed at
   Telegraf. Nothing else: a store as built sends each sample, and no
   statistics of its own (`statsdSamples` and `statsdAggregates` of
   `app/Main.hs`).
2. **Telegraf with its `statsd` input, set up as this**
   (`tools/grafana/check/telegraf.conf`, which the check runs):

   ```toml
   [agent]
     interval = "10s"
     flush_interval = "10s"

   [[inputs.statsd]]
     protocol = "udp"
     service_address = ":8125"
     metric_separator = "_"
     templates = []
     datadog_extensions = false
     percentiles = [50.0, 90.0, 95.0, 99.0]
     percentile_limit = 1000
     delete_counters = true
     delete_timings = true
     delete_gauges = false

   [[outputs.influxdb]]
     urls = ["http://127.0.0.1:8086"]
     database = "telegraf"
   ```

   What each setting does to the dashboard:

   | Setting | Value | Telegraf's own default | Why |
   | --- | --- | --- | --- |
   | `interval` | `"10s"` | `"10s"` | The panels' buckets are ten seconds at least. Another interval needs `INTERVAL` of the generator changed to it |
   | `metric_separator`, `templates` | `"_"`, none | the same | `haskoin_store.btc.web.reruns` becomes the measurement `haskoin_store_btc_web_reruns`, the name the panels ask for |
   | `datadog_extensions` | `false` | the same | The store sends no tags |
   | `percentiles` | 50, 90, 95, 99 | none | The fields `50_percentile` to `99_percentile` that the panels of response times read. Without them those panels are empty |
   | `percentile_limit` | 1000 | 1000 | Timings kept in an interval for the percentiles of each metric; past it, kept at random |
   | `delete_counters`, `delete_timings` | `true` | `true` | Each point is of one interval, not a running total |
   | `delete_gauges` | `false` | `true` | **Must be changed.** The store sends a gauge when it changes, not every interval, and two gauges as `+1` and `-1` that Telegraf adds up: with the default, Telegraf forgets the value at each interval |

3. **InfluxDB that answers InfluxQL**, and Grafana's InfluxDB data
   source set to InfluxQL. InfluxDB 1.x does; 2.x and 3.x do when set up
   for it.
4. **One Telegraf for each machine that runs a store** (see
   [A fleet](#a-fleet)).

## Installing it

In Grafana: Dashboards, New, Import, and upload
`tools/grafana/haskoin-store.json`. Then choose, at the top of the
dashboard:

| Variable | What to choose |
| --- | --- |
| Data source | The InfluxDB that Telegraf writes to |
| Metric prefix | The store's prefix with dots as underscores: `haskoin_store_btc` for Bitcoin, `haskoin_store_bch` for Bitcoin Cash, `haskoin_store_btcreg` on regtest |
| Host | The machine or machines to show (default: all) |
| Kind of request | The one that the row "One kind of request" is about |
| Percentile | 50, 90, 95 or 99, for the panels of percentiles |

## What it shows

| Row | Panels |
| --- | --- |
| Overview | Block height, requests, server errors and refused requests a second |
| Requests | By kind of request: requests a second, time spent answering, a percentile of the response time, the mean response time; errors and reruns; clients of the event stream |
| One kind of request | For the kind chosen at the top: requests a second; the mean, median, 90th, 95th and 99th percentiles and the longest; time spent answering |
| Overload | The limit on long requests, those running and waiting; refusals by reason; scheduler delay; cores in use; waits; the same by route ([congestion-control.md](congestion-control.md)) |
| Blocks | The height of the best block, blocks imported a minute, the mean import time of a block by stage, and the stages of the latest block; the time until the shared mempool is in step after a block, its mean and that of the latest block |
| Database | Reads by kind, open iterators, pending compaction, whether writes are delayed or stopped |
| Fleet cache of xpubs | Hits and misses, the share of hits, the size of the cache, builds and evictions, the time to build an entry |
| Runtime | GHC's garbage collector: time stopped, pauses, collections, CPU, allocation, heap |

Every panel has a description, under the "i" beside its title. It names
the metrics that the panel reads, and says whether what it shows is an
estimate. The last three rows start closed.

## From the store to the panel

Each metric of the store, what it puts on the wire, what Telegraf
writes of it for each interval, and what a panel reads. `N` is the name
of the metric with its prefix; the store sends no StatsD sets.

| Metrics of the store | What the store sends | What Telegraf writes | What the panel reads |
| --- | --- | --- | --- |
| Timings sampled one in ten: `web.<kind>`, `fleet.cache.build` | `N:12\|ms\|@0.1` for one timing in ten | `count` and `sum`, each sent timing counted ten times; `mean`, `median`, `stddev`, `upper`, `lower` and `50_percentile` to `99_percentile` of the timings sent | Requests a second from `count`; time spent from `sum`; the mean as the sum of `sum` over the sum of `count`; a percentile, and the longest sent (`upper`) |
| Timings sent whole: `web.cap.sojourn`, `web.cap.<route>.waited`, `web.cap.<route>.held`, `store.block`, `store.block_prepare`, `_prefetch`, `_read_unspents`, `_apply`, `_write`, `store.block_pool`, `store.block_tip` | `N:12\|ms` for each | The same, of every timing | The same; blocks a minute from `count` of `store.block` |
| Counters sampled one in ten: `web.server_errors`, `web.client_errors`, `web.reruns`, `fleet.cache.*`, `db.best_block`, `db.blocks`, `db.txs`, `db.balances`, `db.unspents` | `N:3\|c\|@0.1` for one increment in ten | `value`: the sum of the increments sent, each over 0.1 | So many a second |
| Counters sent whole: `web.requests_refused`, `web.cap.refused_*`, `fleet.indexer.refused.*`, `fleet.indexer.errors`, `web.cap.<route>.refused`, `rts.gcs`, `rts.major_gcs`, `rts.gc_pause_us`, `rts.gc_cpu_us`, `rts.allocated_bytes` | `N:3\|c` for each | `value`: the sum | So many a second |
| Gauges set: `store.blocks`, `store.last_block_*`, `web.cap.limit`, `web.cap.delay_us`, `web.cap.lateness_us`, `web.cap.used`, `web.cap.round_trip_us`, `web.cap.overloaded`, `web.requests_running`, `web.requests_waiting`, `web.cap.<route>.running`, `db.pending_compaction_bytes`, `db.write_delayed`, `fleet.cache.xpubs`, `fleet.cache.addresses`, `fleet.indexer.queued`, `fleet.indexer.running`, `fleet.indexer.waiting`, `fleet.indexer.median`, `rts.gc_pause_mean_us`, `rts.gc_pause_percent`, `rts.live_bytes`, `rts.heap_bytes` | `N:42\|g` when it changes | `value`: the last one, written again at each interval until another comes | The last value of each bucket, for each host |
| Gauges moved: `web.events_connected`, `db.iterators` | `N:+1\|g` and `N:-1\|g` at each change | `value`: all the changes added up since Telegraf started | The same |

**Left out**: `rts.nonmoving_sync_us` and `rts.nonmoving_mark_us`, which
are zero with GHC's default collector, and a counter at zero is not sent.

## What the figures are

- **Counts and rates.** A rate is the total of a bucket over its width:
  so many a second. For a metric sampled one in ten it is an estimate:
  Telegraf counts each sample ten times. Over a minute of a busy store
  it is close; for something that happens a few times an hour it is
  rough. The store sends the tenth sample of a metric, the twentieth,
  and so on: a kind of request asked fewer than ten times since the
  store started shows nothing.
- **Means** are the sum of the times over their count, over the whole
  bucket, so that each request counts once. The mean of Telegraf's
  means would count a quiet interval as much as a busy one.
- **Percentiles** are Telegraf's, of each interval of ten seconds, from
  the timings sent: one request in ten of a kind of request, every one
  of a long route's wait. Over a bucket of several intervals the panel
  shows the highest of them: no percentile of a longer time can be made
  of percentiles, and the highest is the cautious choice. Telegraf takes
  the percentile p of n timings as the one at place n × p / 100 counted
  from zero, so of the timings 1 to 100 ms its 95th is 96 ms. A kind
  asked less than once a second has few timings in an interval, and a
  rough percentile.
- **The longest** of a kind of request is the longest of the timings
  sent, one in ten: a longer request may have been missed. Look at the
  99th percentile with it. The longest of the waits of long routes and
  of blocks is exact: every one is sent.
- **Gauges** are the last value of each bucket. The two gauges that the
  store moves up and down, `web.events_connected` and `db.iterators`,
  are what Telegraf added up: a datagram lost, or a store started again
  while clients or iterators were open, leaves them off until Telegraf
  starts again.
- **The last twenty seconds** are left out of the rates, since Telegraf
  may not have written them yet. On a long time range the last bucket
  is still only partly in, and its rate low.

## A fleet

Telegraf marks every point with the name of its machine (`host`).

- **Each store on its own machine, with a Telegraf of its own**, all
  writing to one InfluxDB, as the dashboard expects. Gauges are drawn
  one line for each host. Rates are added up over the hosts chosen: the
  fleet's requests a second. Means are of every request of those hosts
  together. A percentile is the highest of those of each host: that of
  the slowest store. Choose one host at the top to see one store.
- **Several stores behind one Telegraf**, or on one machine, cannot be
  told apart: they have the same prefix (`statsdPrefix` is a constant)
  and the same `host`. Their counts add up, and their timings are taken
  together, which still makes sense for the fleet; but each gauge is
  whichever store sent last, and the two gauges moved up and down add
  up. Telling them apart would need a tag or a prefix for each store,
  which the store does not have: run a Telegraf on each machine, and one
  store on each.
- A store that stops keeps its last gauges on the dashboard until
  Telegraf starts again (`delete_gauges = false`), while its rates fall
  to zero.

## Good to know

- **Times are in milliseconds**, as the store sends them. Those that
  the store measures in microseconds say so in their name (`_us`).
- **A metric that the store has not sent** shows "No data": no
  refusals, no errors and no long requests at rest, no builds of the
  cache without xpub requests.
- **If Telegraf has templates, or another separator**, the measurements
  have other names than the dashboard asks for, and every panel is
  empty.

## How it was checked

- **Against the store's code**: every metric that the store registers,
  its kind and its sampling rate, and where it is counted. The check
  below also fails on a measurement that Telegraf wrote and no panel
  reads.
- **On a real pipeline**: Telegraf 1.33 with the settings above,
  InfluxDB 1.8 and Grafana 11.4, in Podman. A sender
  (`tools/grafana/check/Sender.hs`) sends a known load as a store does:
  with the StatsD configuration read from `app/Main.hs`, and the
  store's own code for the metrics of the web server, of the database
  and of the garbage collector. Every query is run through Grafana. None
  failed, none came back empty, and the dashboard read every one of the
  72 measurements written. `tools/grafana/check/run.sh` does all of this
  again, in four minutes.
- **Held to the load**, 32 figures within 3% of what was sent, among
  them: 100 requests a second of one kind, sampled one in ten, and 5 of
  another; 5.05 seconds spent a second; a mean of 50.5 ms; a median of
  51, a 90th percentile of 91, a 95th of 96 and a 99th of 100 ms, for
  timings of 1 to 100 ms; 2 server errors a second; 30 blocks a minute;
  a gauge of 48, and one moved up and down to 7; four hits in five.
- **That the check can fail**: with Telegraf keeping running totals of
  counters (`delete_counters = false`), it says 8 server errors a
  second where 2 were sent, and fails.
- **With a real store**: one built from this tree on regtest, with a
  node and a Valkey in Podman, sent to the same pipeline while 110
  blocks were mined and about 16,000 requests of a dozen kinds made.
  Telegraf wrote 109 measurements, and a panel reads every one. The
  queries that came back empty were those of what had not happened:
  server errors, refusals, reruns, cache misses and builds (one xpub,
  fewer than the ten after which a sampled counter is sent).
- **Not tested**: against a store in production; on InfluxDB 2.x or
  3.x; and the panels were not looked at in a browser, though their
  queries ran. Figures that look wrong are worth an issue.

## Changing it

The file is generated. Change `tools/grafana/haskoin_grafana.py` and
run it; never edit the JSON by hand.

```sh
python3 tools/grafana/haskoin_grafana.py
python3 tools/grafana/haskoin_grafana.py --metrics
```

It needs Python 3 and nothing else. The first writes
`tools/grafana/haskoin-store.json`, or the file named on its command
line. The second lists the metrics that the dashboard reads, a kind and
the pattern of a measurement on each line. The JSON has lines longer
than the 120 columns of this repository, since each query is on one
line.

A new metric of the store gets a panel there, and its line in the
README's tables and in the table above. After a change, run the check:

```sh
tools/grafana/check/run.sh          # every query, and the figures
tools/grafana/check/run.sh keep     # the same, and leave it running to look at
tools/grafana/check/run.sh listen   # no sender: for a store of one's own
```

It needs Podman, and the store built (`haskell-dev build`): the sender
is compiled against it. A new panel whose figure can be known gets a
line in `EXPECTED` of `tools/grafana/check/check.py`, and the load for
it in `Sender.hs`. With `listen`, start a store with `--statsd-host
127.0.0.1 --statsd-port 18125`, make it work, and run
`check.py --store` as the script prints, with the store's prefix: it
lists the queries that came back empty, and fails on a measurement that
no panel reads.
