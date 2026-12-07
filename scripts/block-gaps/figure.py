#!/usr/bin/python3
"""Draw docs/figures/block-gaps.svg: how many gaps between blocks pass each
length, for Bitcoin and Bitcoin Cash, against chance alone, with the limits
of the check "the node's best block is too old" marked.

    figure.py BTC_FILE BCH_FILE OUT.svg

BTC_FILE and BCH_FILE are the files that fetch.py writes ("height time
mediantime"). The gaps are those that the document counts: Bitcoin from height
160,000 (the end of 2011), Bitcoin Cash from height 661,648 (November 2020,
where its present difficulty rule, aserti3-2d, begins).

Two panels share the curves. Left, the gap in hours, for the chains of ten
minutes, with the limits of 4 hours (Bitcoin) and 8 hours (Bitcoin Cash).
Right, the same gaps counted in target intervals (a gap divided by ten
minutes), which is the unit that a chain of one-minute blocks keeps: there the
limit of 90 minutes is 90 intervals. The vertical scale is logarithmic: each
step up the page is ten times more gaps. A gap that comes by chance alone
(a Poisson process: blocks that arrive at random at a steady average rate)
falls on a straight line there, drawn dashed.

The SVG is written by hand, with no library, and styles itself for a light and
a dark page (prefers-color-scheme).
"""
import bisect
import math
import sys

FIRST = {"btc": 160000, "bch": 661648}
TARGET = 600
LEFT = dict(x0=120, x1=520)
RIGHT = dict(x0=650, x1=1060)
TOP, BOTTOM = 110, 400
DECADES = 6  # from 1 gap in 1 down to 1 in 1,000,000


def load(path, first):
    times = {}
    with open(path) as f:
        for line in f:
            p = line.split()
            if len(p) >= 2:
                times[int(p[0])] = int(p[1])
    n = max(times) + 1
    t = [times[h] for h in range(n)]
    gaps = sorted(max(0, t[h] - t[h - 1]) for h in range(first + 1, n))
    mean = (t[-1] - t[first]) / len(gaps)
    return gaps, mean


def share_over(gaps, x):
    """The share of the gaps longer than x seconds."""
    return (len(gaps) - bisect.bisect_right(gaps, x)) / len(gaps)


class Panel:
    def __init__(self, x0, x1, xmax):
        self.x0, self.x1, self.xmax = x0, x1, xmax

    def px(self, x):
        return self.x0 + (self.x1 - self.x0) * x / self.xmax

    def py(self, share):
        return TOP + (BOTTOM - TOP) * -math.log10(share) / DECADES


def curve(panel, gaps, unit, step):
    """The points of the share of gaps over x, for x in units of `unit`
    seconds from 0 as far as the longest gap."""
    pts, x = [], 0.0
    while x <= panel.xmax:
        share = share_over(gaps, x * unit)
        if share <= 0:
            break
        pts.append((panel.px(x), panel.py(share)))
        x += step
    longest = gaps[-1] / unit
    pts.append((panel.px(longest), panel.py(1 / len(gaps))))
    return " ".join("%.1f,%.1f" % p for p in pts)


def chance(panel, mean, unit):
    """The straight line of chance alone: share = exp(-x / mean)."""
    ends = []
    for share in (1.0, 10.0 ** -DECADES):
        x = -math.log(share) * mean / unit
        if x > panel.xmax:
            x, share = panel.xmax, math.exp(-panel.xmax * unit / mean)
        ends.append((panel.px(x), panel.py(share)))
    return "%.1f,%.1f %.1f,%.1f" % (ends[0] + ends[1])


STYLE = """
.bg { fill: #ffffff }
.ink { fill: #191919 }
.dim { fill: #666666 }
.axis { stroke: #8a8a8a; stroke-width: 1; fill: none }
.grid { stroke: #e3e3e3; stroke-width: 1 }
.btc { stroke: #257de0; fill: none; stroke-width: 2.25; stroke-linejoin: round }
.bch { stroke: #f47230; fill: none; stroke-width: 2.25; stroke-linejoin: round }
.btcf { fill: #257de0 }
.bchf { fill: #f47230 }
.chance { stroke: #666666; fill: none; stroke-width: 1.5; stroke-dasharray: 6 4 }
.limit { stroke-width: 1.5; stroke-dasharray: 2 3 }
.limit.b { stroke: #257de0 }
.limit.c { stroke: #f47230 }
.limit.m { stroke: #a63fb0 }
.halo { stroke: #ffffff; stroke-width: 4; paint-order: stroke }
text { font-family: DejaVu Sans, Verdana, sans-serif }
@media (prefers-color-scheme: dark) {
  .bg { fill: #191919 }
  .ink { fill: #efefef }
  .dim { fill: #9c9c9c }
  .axis { stroke: #7a7a7a }
  .grid { stroke: #333333 }
  .btc { stroke: #338ced }
  .bch { stroke: #e76624 }
  .btcf { fill: #338ced }
  .bchf { fill: #e76624 }
  .chance { stroke: #9c9c9c }
  .limit.b { stroke: #338ced }
  .limit.c { stroke: #e76624 }
  .limit.m { stroke: #c58bd0 }
  .halo { stroke: #191919 }
}
"""


def text(x, y, s, cls="ink", size=12, anchor="start", weight="normal", extra=""):
    return (
        '<text x="%.1f" y="%.1f" class="%s" font-size="%d" text-anchor="%s" font-weight="%s"%s>%s</text>'
        % (x, y, cls, size, anchor, weight, extra, s)
    )


def frame(panel, xticks, xlabel, ylabels):
    out = []
    for k in range(DECADES + 1):
        y = panel.py(10.0 ** -k)
        out.append('<line x1="%d" y1="%.1f" x2="%d" y2="%.1f" class="grid"/>' % (panel.x0, y, panel.x1, y))
        if ylabels:
            label = "every gap" if k == 0 else "1 in {:,}".format(10 ** k)
            out.append(text(panel.x0 - 8, y + 4, label, "dim", 11, "end"))
    out.append('<line x1="%d" y1="%d" x2="%d" y2="%d" class="axis"/>' % (panel.x0, BOTTOM, panel.x1, BOTTOM))
    out.append('<line x1="%d" y1="%d" x2="%d" y2="%d" class="axis"/>' % (panel.x0, TOP, panel.x0, BOTTOM))
    for x, label in xticks:
        tick = '<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" class="axis"/>'
        out.append(tick % (panel.px(x), BOTTOM, panel.px(x), BOTTOM + 5))
        out.append(text(panel.px(x), BOTTOM + 20, label, "dim", 11, "middle"))
    out.append(text((panel.x0 + panel.x1) / 2, BOTTOM + 44, xlabel, "ink", 12, "middle"))
    return out


def limit(panel, x, cls, label, level, anchor="start"):
    px = panel.px(x)
    return [
        '<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" class="limit %s"/>' % (px, TOP, px, BOTTOM, cls),
        text(px + (4 if anchor == "start" else -4), TOP + level, label, "ink halo", 11, anchor),
    ]


def main():
    btc_path, bch_path, out_path = sys.argv[1:4]
    btc, btc_mean = load(btc_path, FIRST["btc"])
    bch, bch_mean = load(bch_path, FIRST["bch"])
    left = Panel(LEFT["x0"], LEFT["x1"], 9.0)
    right = Panel(RIGHT["x0"], RIGHT["x1"], 100.0)
    title = "How many gaps between blocks pass each length, against chance alone"
    o = [
        '<svg xmlns="http://www.w3.org/2000/svg" width="1100" height="540" viewBox="0 0 1100 540" '
        'role="img" aria-label="%s">' % title,
        "<title>%s</title>" % title,
        "<style>%s</style>" % STYLE,
        '<rect width="1100" height="540" class="bg"/>',
        text(20, 30, "How long the wait for a block gets: the share of gaps longer than a given time",
             "ink", 16, weight="bold"),
        text(20, 50, "Each step up the page is ten times more gaps; the dashed grey line is chance alone. "
             "Gaps counted since 2012 (Bitcoin) and November 2020 (Bitcoin Cash).", "dim", 11),
    ]
    # the legend
    o += [
        '<rect x="20" y="64" width="14" height="4" class="btcf"/>',
        text(40, 70, "Bitcoin, {:,} gaps".format(len(btc)), "ink", 12),
        '<rect x="230" y="64" width="14" height="4" class="bchf"/>',
        text(250, 70, "Bitcoin Cash, {:,} gaps".format(len(bch)), "ink", 12),
        '<line x1="470" y1="66" x2="500" y2="66" class="chance"/>',
        text(506, 70, "chance alone (a Poisson process of the same average)", "ink", 12),
        text((left.x0 + left.x1) / 2, 96, "Ten-minute blocks: the gap in hours", "ink", 13, "middle", "bold"),
        text((right.x0 + right.x1) / 2, 96, "The same gaps in target intervals (10 minutes = 1)",
             "ink", 13, "middle", "bold"),
    ]
    o += frame(left, [(h, str(h)) for h in range(0, 10)], "hours since the block before", True)
    o += frame(right, [(h, str(h)) for h in range(0, 101, 10)],
               "target intervals (one minute each on a chain of one-minute blocks)", False)
    # chance alone
    for panel, unit in ((left, 3600), (right, TARGET)):
        for mean in (btc_mean, bch_mean):
            o.append('<polyline points="%s" class="chance"/>' % chance(panel, mean, unit))
    # the curves
    for panel, unit, step in ((left, 3600, 1 / 30), (right, TARGET, 0.2)):
        o.append('<polyline points="%s" class="btc"/>' % curve(panel, btc, unit, step))
        o.append('<polyline points="%s" class="bch"/>' % curve(panel, bch, unit, step))
    # the limits
    o += limit(left, 4, "b", "4 h: Bitcoin", 14)
    o += limit(left, 8, "c", "8 h: Bitcoin Cash", 14, "end")
    o += limit(right, 24, "b", "24: Bitcoin (4 h)", 14)
    o += limit(right, 48, "c", "48: Bitcoin Cash (8 h)", 30)
    o += limit(right, 90, "m", "90: Bitcoin Cash, one-minute blocks (90 min)", 46, "end")
    # direct labels at the ends of the curves
    for gaps in (btc, bch):
        o.append(text(left.px(gaps[-1] / 3600) + 8, left.py(1 / len(gaps)) - 8,
                      "longest %.2f h" % (gaps[-1] / 3600), "ink halo", 11))
    o += [
        text(20, 500, "Source: the header times of both main chains up to 2026-12-07, read from two nodes "
             "(scripts/block-gaps/fetch.py);", "dim", 11),
        text(20, 518, "docs/block-gaps.md says how and what the figure shows. The right panel is the left one in "
             "another unit: a chain of one-minute blocks has no history.", "dim", 11),
        "</svg>",
    ]
    with open(out_path, "w") as f:
        f.write("\n".join(o) + "\n")


main()
