#!/usr/bin/python3
"""How far apart blocks get, from the times of the headers of a chain.

    gaps.py FILE NAME [ERA=FIRST_HEIGHT ...]

FILE has one line per block of the main chain: "height time [mediantime]".
A gap is the time of a block less the time of the block before it: how old
the tip had grown, by its own time, when the next block was made. Header
times are the miners' and may run backwards; a negative gap counts as 0.
For each era (from its first height to the next era's), prints the count,
the mean, the largest gaps, how many gaps passed some thresholds, what a
pure Poisson process of the same mean would have given, and the slope of
the tail: the mean T of the exponential that fits the long gaps.
"""
import math
import sys
import time


def load(path):
    times = {}
    with open(path) as f:
        for line in f:
            p = line.split()
            if len(p) >= 2:
                times[int(p[0])] = int(p[1])
    n = max(times) + 1
    return [times[h] for h in range(n)]


def day(t):
    return time.strftime("%Y-%m-%d", time.gmtime(t))


def tail_mean(gaps, lo, hi):
    """The mean of the exponential that the survival curve follows between lo
    and hi seconds: T = (hi - lo) / ln(S(lo) / S(hi))."""
    a = sum(1 for g in gaps if g > lo)
    b = sum(1 for g in gaps if g > hi)
    if a == 0 or b == 0:
        return None
    return (hi - lo) / math.log(a / b)


def report(name, ts, first, last):
    gaps = [(max(0, ts[h] - ts[h - 1]), h) for h in range(max(1, first), last)]
    n = len(gaps)
    if n == 0:
        return
    span = ts[last - 1] - ts[max(1, first) - 1]
    years = span / (365.25 * 86400)
    mean = span / n
    only = [g for g, _ in gaps]
    print(f"\n== {name}: heights {first}..{last - 1}, {day(ts[first])} to {day(ts[last - 1])}, "
          f"{n} blocks, {years:.2f} years, mean {mean:.0f} s")
    top = sorted(gaps, reverse=True)[:8]
    print("   longest: " + ", ".join(f"{g / 3600:.2f} h at {h} ({day(ts[h])})" for g, h in top))
    print("   threshold   seen  per year   Poisson(mean) would give")
    for hrs in (0.5, 1, 1.5, 2, 2.5, 3, 4, 6, 8, 12):
        t = hrs * 3600
        seen = sum(1 for g in only if g > t)
        want = n * math.exp(-t / mean)
        print(f"   > {hrs:4.1f} h  {seen:6d}  {seen / years:8.2f}   {want:10.3f}")
    for lo, hi in ((1800, 3600), (3600, 5400), (3600, 7200), (5400, 9000)):
        tm = tail_mean(only, lo, hi)
        if tm:
            print(f"   tail between {lo / 60:.0f} and {hi / 60:.0f} min: exponential of mean {tm:.0f} s "
                  f"({tm / mean:.2f} of the mean)")


def main():
    path, name = sys.argv[1], sys.argv[2]
    ts = load(path)
    eras = [("all", 0)]
    for a in sys.argv[3:]:
        k, v = a.split("=")
        eras.append((k, int(v)))
    eras.sort(key=lambda e: e[1])
    report(name + " whole chain", ts, 0, len(ts))
    for i, (k, first) in enumerate(eras):
        if k == "all":
            continue
        last = eras[i + 1][1] if i + 1 < len(eras) else len(ts)
        report(f"{name} {k}", ts, first, last)


main()
