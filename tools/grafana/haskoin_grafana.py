#!/usr/bin/env python3
"""Build the Grafana dashboard for haskoin-store: haskoin-store.json, beside this file.

  haskoin_grafana.py [OUT.json]     write the dashboard
  haskoin_grafana.py --metrics      list the metrics that it reads: a kind and a pattern on each line

The dashboard is generated: change this script and run it, never the JSON. docs/grafana.md says
what the dashboard needs, how to install it, and why its queries are written as they are.

What it reads
-------------

A store sends each sample of a metric as it is taken (statsdSamples of app/Main.hs), and no
statistics of its own (statsdAggregates). Telegraf's statsd input, with the settings of
check/telegraf.conf, sums the samples up over its interval of ten seconds and writes one point a
metric to InfluxDB: the measurement is the metric's name, dots as underscores
(PREFIX_NET_web_address_balance), with the tags host and metric_type. The fields:

  counter   value       the increments of the interval, scaled back up by the sampling rate
  gauge     value       the last value; kept from interval to interval (delete_gauges = false)
  timing    count, sum  the timings of the interval and their sum, scaled back up by the rate
            mean        their mean
            upper       the longest of those sent: of a sample, for a metric sampled at one in ten
            50_percentile, 90_percentile, 95_percentile, 99_percentile
                        the percentiles of the interval, of the timings sent

How the queries are written
---------------------------

A rate is the total of a bucket over its width: `sum(F) * 1000 / $__interval_ms`. Every panel has a
minimum interval of ten seconds, Telegraf's, so that no bucket is narrower than an interval of
Telegraf, and a bucket with no point is a rate of zero (fill(0)): one server error in a day shows.
A Telegraf with another interval needs INTERVAL changed to it.

A mean over a bucket is `sum("sum") / sum("count")`, which counts every request once whatever the
interval it fell in; the mean of the intervals' means would count a quiet interval as much as a
busy one. A percentile over a bucket of several intervals is the highest of theirs: no percentile
of a longer time can be made of percentiles, and the highest is the cautious choice.

The measurements of every kind of request are found by a regular expression, and the tag
metric_type keeps the counters and gauges of web.* out of them. The kind is taken out of the name
of the measurement by a transformation.
"""
import json
import sys
from pathlib import Path

OUT = Path(__file__).resolve().parent / "haskoin-store.json"
DS = {"type": "influxdb", "uid": "${datasource}"}
EXPR = {"type": "__expr__", "uid": "__expr__"}
P = "${prefix}"
WHERE = 'WHERE "host" =~ /^$host$/ AND $timeFilter'
BY = "GROUP BY time($__interval)"
# Telegraf's interval: no bucket of a graph is narrower
INTERVAL = "10s"

# A kind of request that is not one of the admission control: no lookahead in InfluxDB's regexes.
KIND = "([^c]|c[^a]|ca[^p]|cap[^_])[a-z0-9_]*"

# Every metric that the dashboard reads, a kind and the pattern of its measurement after the
# prefix: for --metrics, and for the check, which holds them to what a store sends.
METRICS = set()


def metric(kind, key):
    """The measurement of one metric of the store: its name with underscores, as web_reruns."""
    METRICS.add((kind, key))
    return f'"{P}_{key}"'


def counter(key):
    return metric("counter", key)


def gauge(key):
    return metric("gauge", key)


def timer(key):
    return metric("timing", key)


def many(kind, pattern):
    """The measurements of the metrics of one kind whose names match a pattern with one group, and
    the regex that takes the group out of the name of a series."""
    METRICS.add((kind, pattern))
    return f"/^{P}_{pattern}$/", f"^.*_{pattern}$"


def where(kind=None):
    """Of the hosts chosen, in the time shown; of one kind of metric when a regex names several."""
    return WHERE + (f" AND \"metric_type\" = '{kind}'" if kind else "")


def rate(measurement, field="value", scale=None, kind=None, per=1000):
    """So many a second, or a `per` milliseconds: the total of each bucket over its width. A bucket
    with nothing is a rate of zero, but for the last twenty seconds, whose points Telegraf may not
    have written yet."""
    over = f" / {scale}" if scale else ""
    return (f'SELECT sum("{field}") * {per} / $__interval_ms{over} FROM {measurement} '
            f"{where(kind)} AND time < now() - 20s {BY} fill(0)")


def total(measurement, field="value"):
    """The total in each bucket: for a ratio of two totals."""
    return f'SELECT sum("{field}") FROM {measurement} {WHERE} {BY} fill(none)'


def last(measurement, scale=None):
    """A gauge, for each host."""
    over = f" / {scale}" if scale else ""
    return f'SELECT last("value"){over} FROM {measurement} {WHERE} {BY}, "host" fill(none)'


def mean(measurement, kind=None):
    """The mean of the timings in each bucket, each counted once."""
    return f'SELECT sum("sum") / sum("count") FROM {measurement} {where(kind)} {BY} fill(none)'


def highest(measurement, field, kind=None):
    """A percentile, or the longest: the highest of the intervals of each bucket."""
    return f'SELECT max("{field}") FROM {measurement} {where(kind)} {BY} fill(none)'


def pct(n):
    """The field of a percentile, as Telegraf names it."""
    return f"{n}_percentile"


class Board:
    def __init__(self):
        self.panels, self.id, self.x, self.y, self.h, self.row = [], 0, 0, 0, 0, None

    def _place(self, w, h):
        if self.x + w > 24:
            self.x, self.y = 0, self.y + self.h
            self.h = 0
        pos = {"h": h, "w": w, "x": self.x, "y": self.y}
        self.x += w
        self.h = max(self.h, h)
        return pos

    def start_row(self, title, collapsed=False):
        self.x, self.y, self.h = 0, self.y + self.h, 0
        self.id += 1
        row = {"type": "row", "id": self.id, "title": title, "collapsed": collapsed,
               "gridPos": {"h": 1, "w": 24, "x": 0, "y": self.y}, "panels": []}
        self.y += 1
        self.panels.append(row)
        self.row = row if collapsed else None

    def add(self, panel, w, h):
        self.id += 1
        panel = {"id": self.id, "datasource": DS, "gridPos": self._place(w, h), "interval": INTERVAL, **panel}
        (self.row["panels"] if self.row else self.panels).append(panel)


def query(text, alias, hide=False):
    return {"datasource": DS, "rawQuery": True, "query": text, "alias": alias, "resultFormat": "time_series",
            "hide": hide}


def part(text, alias="part"):
    """A query that only an expression reads. The parts of an expression have the same name: Grafana
    pairs the series of two queries by their names and tags, and warns of those that it cannot pair."""
    return query(text, alias, hide=True)


def math(expression, hide=False):
    """A Grafana expression over the queries before it, named by their letters: $A / $B."""
    return {"datasource": EXPR, "type": "math", "expression": expression, "hide": hide}


def lettered(series):
    return [{"refId": chr(65 + i), **s} for i, s in enumerate(series)]


def renamed(regex):
    """Name each series by the group of a regex over the name of its measurement."""
    return {"id": "renameByRegex", "options": {"regex": regex, "renamePattern": "$1"}}


def summed(name):
    """One series: the sum of all of them."""
    return {"id": "calculateField", "options": {"mode": "reduceRow", "reduce": {"reducer": "sum"},
                                                "replaceFields": True, "alias": name}}


def graph(title, description, unit, *series, stack=False, legend="list", minimum=0, step=False, decimals=None,
          transformations=None, names=None):
    defaults = {"unit": unit, "color": {"mode": "palette-classic"},
                "custom": {"drawStyle": "line", "lineInterpolation": "stepAfter" if step else "linear",
                           "lineWidth": 1, "fillOpacity": 25 if stack else 8, "showPoints": "never",
                           "spanNulls": True, "stacking": {"mode": "normal" if stack else "none", "group": "A"}}}
    if minimum is not None:
        defaults["min"] = minimum
    if decimals is not None:
        defaults["decimals"] = decimals
    table = legend == "table"
    # An expression is named by its letter: give it the name that the legend should show.
    overrides = [{"matcher": {"id": "byFrameRefID", "options": ref},
                  "properties": [{"id": "displayName", "value": name}]} for ref, name in (names or {}).items()]
    return {"type": "timeseries", "title": title, "description": description,
            "fieldConfig": {"defaults": defaults, "overrides": overrides},
            "options": {"legend": {"displayMode": "table" if table else "list",
                                   "placement": "right" if table else "bottom",
                                   "calcs": ["mean", "max"] if table else [], "showLegend": True,
                                   **({"sortBy": "Mean", "sortDesc": True} if table else {})},
                        "tooltip": {"mode": "multi", "sort": "desc"}},
            "transformations": transformations or [],
            "targets": lettered(series)}


def stat(title, description, unit, *series, steps=None, decimals=None, transformations=None):
    steps = steps or [("green", None)]
    defaults = {"unit": unit, "color": {"mode": "thresholds"},
                "thresholds": {"mode": "absolute", "steps": [{"color": c, "value": v} for c, v in steps]}}
    if decimals is not None:
        defaults["decimals"] = decimals
    return {"type": "stat", "title": title, "description": description,
            "fieldConfig": {"defaults": defaults, "overrides": []},
            "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                        "colorMode": "value", "graphMode": "area", "justifyMode": "auto",
                        "textMode": "auto", "orientation": "auto"},
            "transformations": transformations or [],
            "targets": lettered(series)}


def states(title, description, measurement, names):
    """A band of states over time; `names` maps each value to (text, colour)."""
    return {"type": "state-timeline", "title": title, "description": description,
            # Not the thresholds colour mode: with it Grafana turns numbers into threshold ranges and
            # ignores the names.
            "fieldConfig": {"defaults": {"color": {"mode": "fixed", "fixedColor": "text"},
                                         "custom": {"fillOpacity": 80, "lineWidth": 0},
                                         "mappings": [{"type": "value", "options": {
                                             str(v): {"text": t, "color": c, "index": i}
                                             for i, (v, (t, c)) in enumerate(names.items())}}]},
                            "overrides": []},
            "options": {"mergeValues": True, "showValue": "auto", "alignValue": "left", "rowHeight": 0.9,
                        "legend": {"displayMode": "list", "placement": "bottom", "showLegend": True},
                        "tooltip": {"mode": "single", "sort": "none"}},
            "transformations": [],
            "targets": lettered([query(last(measurement), "$tag_host")])}


SCALED = (" The store sends one in ten of these samples, and Telegraf counts each of them ten times: a "
          "close estimate, not an exact count.")
PERCENTILE = (" Telegraf works the percentile out over each of its intervals of ten seconds, from the "
              "timings that the store sent: one in ten of the requests of a kind. Over a bucket of several "
              "intervals, the highest of them. A kind asked less than once a second has few timings in "
              "an interval: read its percentile as a rough one.")
EVERY = (" Every timing of a long route is sent: the percentile is of every request of an interval of "
         "Telegraf, and over a bucket of several intervals the highest of them.")


def build():
    b = Board()
    kinds, kind_name = many("timing", f"web_({KIND})")

    # ---- Overview
    b.start_row("Overview")
    b.add(stat("Block height", "Height of the best block that the store has imported (store.blocks).", "none",
               query(last(gauge("store_blocks")), "$tag_host")), 6, 4)
    b.add(stat("Requests", "Requests answered a second, every kind together: the counts of the web.* timings, "
               "added up." + SCALED, "reqps", query(rate(kinds, "count", kind="timing"), "$measurement"),
               decimals=1, transformations=[summed("Requests")]), 6, 4)
    b.add(stat("Server errors", "Requests that failed with a server error, a second (web.server_errors)." + SCALED,
               "reqps", query(rate(counter("web_server_errors")), "Server errors"),
               steps=[("green", None), ("red", 0.001)], decimals=2), 6, 4)
    b.add(stat("Requests refused", "Requests refused with server-busy, a second, for any reason "
               "(web.requests_refused). Every one is sent. See the Overload row for why.", "reqps",
               query(rate(counter("web_requests_refused")), "Refused"),
               steps=[("green", None), ("yellow", 0.001)], decimals=2), 6, 4)

    # ---- Requests
    b.start_row("Requests")
    b.add(graph("Requests by kind", "Requests answered a second, by kind of request (the count of each web.* "
                "timing)." + SCALED, "reqps", query(rate(kinds, "count", kind="timing"), "$measurement"),
                stack=True, legend="table", transformations=[renamed(kind_name)]), 12, 9)
    b.add(graph("Time spent answering, by kind", "Seconds spent answering each kind of request, for each second "
                "that passes: 1 is one core busy with it all the time. It says where the time of the store goes, "
                "which neither the rate nor the response time does alone, and it adds up across kinds." + SCALED,
                "none", query(rate(kinds, "sum", 1000, kind="timing"), "$measurement"), stack=True, legend="table",
                decimals=2, transformations=[renamed(kind_name)]), 12, 9)
    b.add(graph("Response time by kind, percentile $pct",
                "The time within which $pct in a hundred requests of each kind were answered (web.* timings)."
                + PERCENTILE, "ms", query(highest(kinds, pct("${pct}"), kind="timing"), "$measurement"),
                legend="table", transformations=[renamed(kind_name)]), 12, 9)
    b.add(graph("Mean response time by kind", "The mean time to answer a request of each kind: the sum of the "
                "times over their count, so that every request counts once.", "ms",
                query(mean(kinds, kind="timing"), "$measurement"), legend="table",
                transformations=[renamed(kind_name)]), 12, 9)
    b.add(graph("Errors and reruns", "Requests that failed, a second: server errors (web.server_errors) and client "
                "errors (web.client_errors). Reruns (web.reruns) are requests answered again because a cached xpub "
                "that they read changed meanwhile." + SCALED, "reqps",
                query(rate(counter("web_server_errors")), "Server errors"),
                query(rate(counter("web_client_errors")), "Client errors"),
                query(rate(counter("web_reruns")), "Reruns")), 12, 8)
    b.add(graph("Event stream clients", "Clients connected to the stream of events (web.events_connected). The "
                "store sends each connection as +1 and each end as -1, and Telegraf adds them up: a datagram "
                "lost, or a store started again while clients were connected, leaves this off until Telegraf "
                "starts again.", "none", query(last(gauge("web_events_connected")), "$tag_host"), step=True,
                decimals=0), 12, 8)

    # ---- One kind of request
    b.start_row("One kind of request: $route")
    one = timer("web_${route}")
    b.add(graph("Requests", "Requests of the kind chosen at the top, a second." + SCALED, "reqps",
                query(rate(one, "count"), "Requests")), 8, 8)
    b.add(graph("Response time", "Of the kind chosen at the top: the mean, over every request; the median and "
                "the percentiles of each interval of Telegraf; and the longest of the requests whose timing the "
                "store sent, which is one in ten: a longer one may have been missed." + PERCENTILE, "ms",
                query(mean(one), "Mean"),
                query(highest(one, pct(50)), "Median"),
                query(highest(one, pct(90)), "90%"),
                query(highest(one, pct(95)), "95%"),
                query(highest(one, pct(99)), "99%"),
                query(highest(one, "upper"), "Longest sent")), 8, 8)
    b.add(graph("Time spent answering", "Seconds spent answering this kind of request, for each second that "
                "passes: 1 is one core busy with it all the time." + SCALED, "none",
                query(rate(one, "sum", 1000), "Busy"), decimals=2), 8, 8)

    # ---- Overload
    b.start_row("Overload: admission control of long requests")
    b.add(graph("Long requests: limit, running and waiting",
                "The limit on long requests that the controller set (web.cap.limit), those being answered "
                "(web.requests_running) and those waiting for a slot (web.requests_waiting). A limit stuck at its "
                "ceiling with long waits points at the disk; one stuck at its floor with a high delay points at "
                "work that is not limited.", "none",
                query(last(gauge("web_cap_limit")), "Limit $tag_host"),
                query(last(gauge("web_requests_running")), "Running $tag_host"),
                query(last(gauge("web_requests_waiting")), "Waiting $tag_host"), decimals=0), 12, 8)
    b.add(graph("Requests refused, by reason", "Requests refused a second: because the line was full "
                "(web.cap.refused_full), after waiting too long (web.cap.refused_waited), or by CoDel "
                "(web.cap.refused_codel). Every one is sent.", "reqps",
                query(rate(counter("web_cap_refused_full")), "Line full"),
                query(rate(counter("web_cap_refused_waited")), "Waited too long"),
                query(rate(counter("web_cap_refused_codel")), "CoDel"), stack=True), 12, 8)
    b.add(graph("Scheduler delay", "90th percentile of the scheduler's delay in the last half second, without the "
                "garbage collector's pauses (web.cap.delay_us) and with them (web.cap.lateness_us). These are "
                "gauges: the last value of each ten seconds.", "µs",
                query(last(gauge("web_cap_delay_us")), "Delay $tag_host"),
                query(last(gauge("web_cap_lateness_us")), "With GC pauses $tag_host")), 6, 7)
    b.add(graph("Cores in use", "Use of the cores that the controller sees, smoothed over two seconds "
                "(web.cap.used, here in cores).", "none", query(last(gauge("web_cap_used"), 100), "$tag_host"),
                decimals=1), 6, 7)
    sojourn = timer("web_cap_sojourn")
    b.add(graph("Wait for a slot, and time holding it", "How long an admitted long request waited for its slot "
                "(web.cap.sojourn: the 90th percentile of each interval of Telegraf, and the longest; every "
                "timing is sent), and the smoothed time that a long request holds its slot "
                "(web.cap.round_trip_us).", "ms",
                query(highest(sojourn, pct(90)), "Wait, 90%"),
                query(highest(sojourn, "upper"), "Wait, longest"),
                query(last(gauge("web_cap_round_trip_us"), 1000), "Slot held $tag_host")), 6, 7)
    b.add(states("Overloaded", "Whether CoDel finds the line of long requests overloaded (web.cap.overloaded).",
                 gauge("web_cap_overloaded"), {0: ("No", "green"), 1: ("Overloaded", "red")}), 6, 7)
    running, running_name = many("gauge", "web_cap_(.+)_running")
    waited, waited_name = many("timing", "web_cap_(.+)_waited")
    held, held_name = many("timing", "web_cap_(.+)_held")
    refused, refused_name = many("counter", "web_cap_(.+)_refused")
    b.add(graph("Slots held, by long route", "Slots that each long route holds (web.cap.<route>.running).", "none",
                query(f'SELECT last("value") FROM {running} {WHERE} {BY} fill(none)', "$measurement"), stack=True,
                decimals=0, transformations=[renamed(running_name)]), 6, 8)
    b.add(graph("Wait for a slot by long route, percentile $pct", "The time that a request of each long route "
                "waited for its slot (web.cap.<route>.waited)." + EVERY, "ms",
                query(highest(waited, pct("${pct}")), "$measurement"), transformations=[renamed(waited_name)]), 6, 8)
    b.add(graph("Slot held by long route, percentile $pct", "The time that a request of each long route held its "
                "slot, to the last byte (web.cap.<route>.held)." + EVERY, "ms",
                query(highest(held, pct("${pct}")), "$measurement"), transformations=[renamed(held_name)]), 6, 8)
    b.add(graph("Requests refused, by long route", "Requests of each long route refused a second "
                "(web.cap.<route>.refused). Every one is sent.", "reqps", query(rate(refused), "$measurement"),
                stack=True, transformations=[renamed(refused_name)]), 6, 8)

    # ---- Blocks
    b.start_row("Blocks")
    b.add(graph("Block height", "Height of the best block that the store has imported (store.blocks).", "none",
                query(last(gauge("store_blocks")), "$tag_host"), minimum=None, decimals=0), 6, 8)
    b.add(graph("Blocks imported", "Blocks imported a minute (the count of store.block): high while the store "
                "catches up, one in ten minutes or so on Bitcoin once it has.", "none",
                query(rate(timer("store_block"), "count", per=60000), "Blocks a minute"), decimals=1), 6, 8)
    stages = [("block_prepare", "Prepare"), ("block_prefetch", "Prefetch"),
              ("block_read_unspents", "of which unspent outputs"), ("block_apply", "Apply"), ("block_write", "Write")]
    b.add(graph("Import time of a block, by stage", "The mean time that a block took to import (store.block), "
                "over the blocks of each bucket, and its stages: working out what the import needs (prepare), "
                "reading ahead what the rules will read (prefetch, and of that the unspent outputs that the block "
                "spends), the rules in memory (apply) and writing the batch to RocksDB (write). A slow prefetch "
                "is the disk or RocksDB's cache; the other stages are mostly CPU. Every block is sent "
                "(store.block_*).", "ms", query(mean(timer("store_block")), "Whole block"),
                *[query(mean(timer("store_" + k)), label) for k, label in stages]), 6, 8)
    b.add(graph("Import of the latest block, by stage", "The same times of the latest block, kept until the next "
                "one (store.last_block_ms and store.last_block_*_ms): what the last block took, at any zoom.", "ms",
                query(last(gauge("store_last_block_ms")), "Whole $tag_host"),
                query(last(gauge("store_last_block_prepare_ms")), "Prepare $tag_host"),
                query(last(gauge("store_last_block_prefetch_ms")), "Prefetch $tag_host"),
                query(last(gauge("store_last_block_apply_ms")), "Apply $tag_host"),
                query(last(gauge("store_last_block_write_ms")), "Write $tag_host"), step=True), 6, 8)
    b.add(graph("Shared mempool after a block", "The mean time, over the blocks of each bucket, from the end of "
                "the import of a block at the keeper until the shared mempool is in step with the keeper's node "
                "again (store.block_pool), and the first part of it, until the keeper moved the fleet tip to "
                "the block (store.block_tip). Only the keeper sends them, one for each move of the tip; a block "
                "that comes before the pool is in step is counted in the same sample.", "ms",
                query(mean(timer("store_block_pool")), "In step"),
                query(mean(timer("store_block_tip")), "Tip moved")), 6, 8)
    b.add(graph("Shared mempool after the latest block", "The same times of the latest block, kept until the "
                "next one (store.last_block_pool_ms and store.last_block_tip_ms), on the store that was keeper "
                "then: what the shared mempool took after the last block, at any zoom.", "ms",
                query(last(gauge("store_last_block_pool_ms")), "In step $tag_host"),
                query(last(gauge("store_last_block_tip_ms")), "Tip moved $tag_host"), step=True), 6, 8)

    # ---- Database
    b.start_row("Database", collapsed=True)
    reads = [("best_block", "Best block"), ("blocks", "Blocks"), ("txs", "Transactions"), ("balances", "Balances"),
             ("unspents", "Unspent outputs")]
    b.add(graph("Database reads by kind", "Items read from the database a second, by what was read (db.*)."
                + SCALED, "ops", *[query(rate(counter("db_" + k)), label) for k, label in reads], stack=True,
                legend="table"), 12, 8)
    b.add(graph("Open iterators", "Iterators open on RocksDB (db.iterators). The store sends each change as "
                "+n or -n and Telegraf adds them up: a datagram lost, or a store started again with iterators "
                "open, leaves this off until Telegraf starts again.", "none",
                query(last(gauge("db_iterators")), "$tag_host"), decimals=0), 4, 8)
    b.add(graph("Pending compaction", "Bytes that RocksDB has to compact, over every column family "
                "(db.pending_compaction_bytes).", "bytes",
                query(last(gauge("db_pending_compaction_bytes")), "$tag_host")), 4, 8)
    b.add(states("Writes", "Writes to RocksDB: flowing, delayed or stopped (db.write_delayed). Delayed or stopped "
                 "writes mean that compaction is not keeping up.", gauge("db_write_delayed"),
                 {0: ("Flowing", "green"), 1: ("Delayed", "yellow"), 2: ("Stopped", "red")}), 4, 8)

    # ---- Fleet cache
    b.start_row("Fleet cache of xpubs", collapsed=True)
    hits, misses = counter("fleet_cache_hits"), counter("fleet_cache_misses")
    b.add(graph("Hits and misses", "Requests about an xpub whose balances the cache gave (fleet.cache.hits) and that "
                "the cache did not have (fleet.cache.misses), a second. Misses include xpubs being built."
                + SCALED, "reqps", query(rate(hits), "Hits"), query(rate(misses), "Misses"), stack=True), 8, 8)
    b.add(graph("Share of hits", "Hits over hits and misses: how much of the load the cache takes.",
                "percentunit", part(total(hits)), part(total(misses)),
                math("$A / ($A + $B)"), names={"C": "Hits"}), 8, 8)
    b.add(graph("Cache size", "Xpubs in the cache, whichever store cached them (fleet.cache.xpubs), and the "
                "addresses that they have between them (fleet.cache.addresses).", "none",
                query(last(gauge("fleet_cache_xpubs")), "Xpubs $tag_host"),
                query(last(gauge("fleet_cache_addresses")), "Addresses $tag_host"), decimals=0), 8, 8)
    b.add(graph("Cache builds and evictions", "A second: entries that this store built or added addresses to "
                "(fleet.cache.builds), builds given up (fleet.cache.abandoned), entries evicted "
                "(fleet.cache.evictions) and times that this store emptied the cache (fleet.cache.emptied)."
                + SCALED, "ops",
                query(rate(counter("fleet_cache_builds")), "Builds"),
                query(rate(counter("fleet_cache_abandoned")), "Abandoned"),
                query(rate(counter("fleet_cache_evictions")), "Evictions"),
                query(rate(counter("fleet_cache_emptied")), "Emptied")), 12, 8)
    build_time = timer("fleet_cache_build")
    b.add(graph("Time to build an entry", "The time to build an entry (fleet.cache.build): the mean over every "
                "build, the 90th percentile of each interval of Telegraf, and the longest of the builds whose "
                "timing the store sent, which is one in ten. Builds are few: the percentile is a rough one.", "ms",
                query(mean(build_time), "Mean"), query(highest(build_time, pct(90)), "90%"),
                query(highest(build_time, "upper"), "Longest sent")), 12, 8)

    # ---- Runtime
    b.start_row("Runtime: GHC's garbage collector", collapsed=True)
    b.add(graph("Time stopped for the collector", "Share of the time that every thread was stopped: over every "
                "second, from the microseconds stopped (rts.gc_pause_us), and the last second of each ten "
                "(rts.gc_pause_percent). While stopped the store answers nothing, so a high share shows up as "
                "slow answers everywhere.", "percent",
                query(rate(counter("rts_gc_pause_us"), scale=10000), "Every second"),
                query(last(gauge("rts_gc_pause_percent")), "Last second $tag_host")), 6, 8)
    b.add(graph("Mean pause", "Mean pause of a collection in the last second (rts.gc_pause_mean_us).", "µs",
                query(last(gauge("rts_gc_pause_mean_us")), "$tag_host")), 6, 8)
    b.add(graph("Collections", "Collections a second (rts.gcs), and those of the whole heap (rts.major_gcs).", "ops",
                query(rate(counter("rts_gcs")), "All"), query(rate(counter("rts_major_gcs")), "Whole heap")), 6, 8)
    b.add(graph("CPU of the collector", "Cores that the collector uses (the rate of rts.gc_cpu_us).", "none",
                query(rate(counter("rts_gc_cpu_us"), scale=1000000), "Cores"), decimals=2), 6, 8)
    b.add(graph("Allocation", "Bytes allocated a second (rts.allocated_bytes).", "binBps",
                query(rate(counter("rts_allocated_bytes")), "Allocated")), 12, 8)
    b.add(graph("Heap", "Bytes live after the last collection (rts.live_bytes) and bytes that the heap holds from "
                "the system (rts.heap_bytes).", "bytes",
                query(last(gauge("rts_live_bytes")), "Live $tag_host"),
                query(last(gauge("rts_heap_bytes")), "Heap $tag_host")), 12, 8)

    def custom(name, label, choices, default):
        """A choice at the top of the dashboard: each a text and a value."""
        options = [{"selected": text == default, "text": text, "value": value} for text, value in choices]
        return {"name": name, "label": label, "type": "custom", "hide": 0, "includeAll": False, "multi": False,
                "query": ",".join(f"{text} : {value}" for text, value in choices),
                "current": next(o for o in options if o["selected"]), "options": options}

    route_query = f"SHOW MEASUREMENTS WITH MEASUREMENT =~ /^{P}_web_{KIND}$/ WHERE \"metric_type\" = 'timing'"
    host_query = f'SHOW TAG VALUES FROM "{P}_store_blocks" WITH KEY = "host"'
    return {
        "title": "Haskoin Store", "uid": "haskoin-store", "tags": ["haskoin", "haskoin-store"],
        "description": "haskoin-store's metrics, read from InfluxDB as Telegraf's statsd input writes them from "
                       "the samples that a store sends. docs/grafana.md of haskoin-store has the settings of "
                       "Telegraf that it needs.",
        "schemaVersion": 39, "version": 1, "editable": True, "graphTooltip": 1,
        "time": {"from": "now-6h", "to": "now"}, "refresh": "30s", "timezone": "",
        "links": [{"title": "Metrics reference (haskoin-store README)", "type": "link", "icon": "doc",
                   "url": "https://github.com/jprupp/haskoin-store#statsd", "targetBlank": True}],
        "annotations": {"list": [{"builtIn": 1, "datasource": {"type": "grafana", "uid": "-- Grafana --"},
                                  "enable": True, "hide": True, "iconColor": "rgba(0, 211, 255, 1)",
                                  "name": "Annotations & Alerts", "type": "dashboard"}]},
        "templating": {"list": [
            {"name": "datasource", "label": "Data source", "type": "datasource", "query": "influxdb",
             "current": {}, "hide": 0, "includeAll": False, "multi": False, "options": [], "refresh": 1, "regex": ""},
            {"name": "prefix", "label": "Metric prefix", "type": "textbox", "query": "haskoin_store_btc", "hide": 0,
             "current": {"selected": True, "text": "haskoin_store_btc", "value": "haskoin_store_btc"},
             "options": [{"selected": True, "text": "haskoin_store_btc", "value": "haskoin_store_btc"}]},
            {"name": "host", "label": "Host", "type": "query", "datasource": DS, "query": host_query,
             "definition": host_query, "includeAll": True, "allValue": ".*", "multi": True, "refresh": 2, "sort": 1,
             "current": {"selected": True, "text": ["All"], "value": ["$__all"]}, "options": [], "hide": 0},
            {"name": "route", "label": "Kind of request", "type": "query", "datasource": DS, "query": route_query,
             "definition": route_query, "regex": "/^.*_web_(.*)$/", "includeAll": False,
             "multi": False, "refresh": 2, "sort": 1, "current": {}, "options": [], "hide": 0},
            custom("pct", "Percentile", [("50", "50"), ("90", "90"), ("95", "95"), ("99", "99")], "95"),
        ]},
        "panels": b.panels,
    }


if __name__ == "__main__":
    board = build()
    if sys.argv[1:] == ["--metrics"]:
        for kind, key in sorted(METRICS):
            print(kind, key)
    else:
        out = Path(sys.argv[1]) if len(sys.argv) > 1 else OUT
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(board, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print(f"Wrote {out}")
