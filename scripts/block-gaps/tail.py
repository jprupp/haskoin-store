#!/usr/bin/python3
"""Return levels of the gap between blocks: the gap that is passed once in N
years, from a generalised Pareto fit (probability-weighted moments, Hosking
and Wallis 1987) to the gaps over a threshold u, with a bootstrap interval;
and the same for blocks ten times closer, on the assumption that a gap
counted in target intervals keeps its distribution while the blocks of a
year are ten times as many.

    tail.py FILE NAME FIRST_HEIGHT
"""
import math, random, sys

path, name, first = sys.argv[1], sys.argv[2], int(sys.argv[3])
ts = {}
for line in open(path):
    p = line.split()
    ts[int(p[0])] = int(p[1])
n = max(ts) + 1
t = [ts[h] for h in range(n)]
g = [max(0, t[h] - t[h - 1]) for h in range(first + 1, n)]
years = (t[-1] - t[first]) / (365.25 * 86400)
print(f"== {name}, from height {first}: {len(g)} gaps, {years:.2f} years, mean {sum(g) / len(g):.0f} s, "
      f"longest {max(g) / 3600:.2f} h")
random.seed(1)


def fit(exc):
    """Shape and scale of the generalised Pareto, by probability-weighted moments."""
    x = sorted(exc)
    m = len(x)
    a0 = sum(x) / m
    a1 = sum(v * (m - 1 - i) / (m - 1) for i, v in enumerate(x)) / m
    return 2 - a0 / (a0 - 2 * a1), 2 * a0 * a1 / (a0 - 2 * a1)


def level(exc, u, lam, years_, scale=1.0, more=1.0):
    c, s = fit(exc)
    m = lam * more * years_
    x = u + (s / c) * (m ** c - 1) if abs(c) > 1e-6 else u + s * math.log(m)
    return x / scale, c


for uh in (1.0, 1.5, 2.0):
    u = uh * 3600
    exc = [v - u for v in g if v > u]
    lam = len(exc) / years
    mean = sum(exc) / len(exc)
    print(f" gaps over {uh} h: {len(exc)} ({lam:.1f} a year), mean excess {mean:.0f} s")
    for N in (10, 100, 1000):
        x, c = level(exc, u, lam, N)
        x1, _ = level(exc, u, lam, N, 10, 10)
        boot, boot1 = [], []
        for _ in range(400):
            b = random.choices(exc, k=len(exc))
            boot.append(level(b, u, lam, N)[0])
            boot1.append(level(b, u, lam, N, 10, 10)[0])
        boot.sort(); boot1.sort()
        lo, hi, lo1, hi1 = boot[20], boot[379], boot1[20], boot1[379]
        e = u + mean * math.log(lam * N)
        e1 = (u + mean * math.log(lam * 10 * N)) / 10
        print(f"   once in {N:4d} years: ten-minute blocks {x / 3600:5.2f} h "
              f"(90% {lo / 3600:.2f} to {hi / 3600:.2f}; exponential tail {e / 3600:.2f}) | "
              f"one-minute {x1 / 60:5.1f} min (90% {lo1 / 60:.1f} to {hi1 / 60:.1f}; "
              f"exponential {e1 / 60:.1f}) | shape {c:+.3f}")
