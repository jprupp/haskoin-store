# How long a node may go without a block before it is stuck

A store reports itself unhealthy when the newest block of its node is too old. This page says how that limit (the
check `blocks` of `/health`) is chosen, for whoever must judge or change it. The code is `blockTimeoutBy` and
`blockTimeoutAt` of `Haskoin.Store.Web.State`; the scripts that give the numbers are in `scripts/block-gaps/`.

## The limits

The limit must be long enough that a working node never reaches it, and short enough that a stuck node is
noticed. Blocks come by chance, so no limit is perfectly safe. Each limit is chosen so that a working node
reaches it less than once in a thousand years, judged from the block headers of Bitcoin and Bitcoin Cash:

| Chain | Block interval | Limit | Why |
| --- | --- | --- | --- |
| Bitcoin and its test networks | ten minutes | 4 hours | The estimate for once in 1,000 years is 2.9 to 4.0 hours. A longer limit only delays the news of a real stop |
| Bitcoin Cash and its test networks | ten minutes | 8 hours | The estimate is 5.0 to 7.5 hours; Bitcoin Cash has a heavier tail than chance |
| Bitcoin Cash and its test networks, after its switch | one minute | 90 minutes | The estimate is 35 to 64 minutes. The limit is larger because what does not scale needs margin, and a limit that is too tight gives false alarms on a service that people use |

The values are constants of the code. `--block-timeout`, given, replaces them and is used as it is
([monitoring.md](monitoring.md#the-age-of-the-best-block)).

![Share of gaps longer than a given time, for Bitcoin and Bitcoin Cash, against chance alone](figures/block-gaps.svg)

## Words used here

| Word | What it means here |
| --- | --- |
| **gap** | The time between a block and the one before it, by the times in their headers. A negative gap (miners' clocks may run backwards) counts as 0. |
| **age** | The same thing seen from the store: how long ago the newest block was made. It reaches the length of the gap when the next block comes. |
| **target interval** | The time that the difficulty rule aims at between blocks: ten minutes, and one minute on Bitcoin Cash from May 2027 (CHIP-2025-03, "Faster Blocks"). |
| **Poisson process** | Events at random, at a steady average rate, with no memory of the last one. Mining blocks behave so. With an average of 10 minutes, about 1 gap in 2.7 is longer than 10 minutes, and each further 10 minutes divides the number by 2.7: a straight line on a logarithmic chart. |
| **tail** | The rare, very long gaps. A **heavy** tail has more of them than a Poisson process, a **thin** one fewer. |
| **return level, "once in N years"** | The length of a gap that is passed, on average, once in N years. |

## The data

`scripts/block-gaps/fetch.py` reads the time of every header of a node's best chain through its REST interface
(`-rest=1` on Bitcoin Core, `-rest` on Bitcoin Cash Node) and writes one line for each block. A header's time is
written by the miner, so the gaps are those of the miners' clocks: close to real gaps, not exactly them.
`gaps.py` counts the gaps by era against what a Poisson process with the same average would give. The chains are
split where their difficulty rule changed, because that rule decides how steady the blocks are.

```sh
python3 -I scripts/block-gaps/fetch.py --url http://127.0.0.1:8332 --out btc.txt
python3 -I scripts/block-gaps/gaps.py btc.txt btc y2012=160000
python3 -I scripts/block-gaps/gaps.py bch.txt bch eda=478559 daa=504032 asert=661648
```

## The method

Counting gaps that never happened says little about gaps that might, so the rare end is estimated from the less
rare, by "peaks over a threshold" (`scripts/block-gaps/tail.py`):

1. Pick a threshold (1, 1.5 or 2 hours) and keep the gaps longer than it.
2. Fit the generalised Pareto distribution to how far they pass it, by probability-weighted moments (Hosking and
   Wallis, 1987), which holds up with few points. Its shape is 0 for a thin tail and above 0 for a heavy one.
3. Read from the fit the length passed once in N years, given how many gaps pass the threshold in a year.
4. Redraw the excesses with replacement 400 times, fit again each time, and give the range that holds 90% of the
   answers.

All three thresholds are run and the range over them is used, because a low one mixes in gaps that are not of the
tail, and a high one leaves too few.

For one-minute blocks there is no history, so the ten-minute data are scaled by an assumption: a gap counted in
target intervals keeps its distribution, and a year holds ten times as many blocks. `tail.py` makes the
correction. What does not scale argues for margin: clock errors of a few minutes, delays in carrying a block, and
the behaviour of miners at ten times the frequency. Once Bitcoin Cash has made one-minute blocks for a few
months, test the assumption: fetch the file again, count the gaps of the new era (`gaps.py` with the height of
the switch), fit the tail (`tail.py` with that height), and set the limit from its own once-in-1,000-years level
with a margin.

## What the check cannot tell apart

A limit on the age only says that no block came, not why. A **stuck node** (lost its peers or its disk), a
**network whose hash rate collapsed** and a network that is **really stopped** look the same until the difficulty
rule catches up. The check should fail then too, but it does not prove that this node is at fault. The check
`node` does tell a node that lost its peers from a quiet network.

## The scripts

All are plain Python 3, with no library. Run those that read the data files with `python3 -I`.

| Script | What it does |
| --- | --- |
| `scripts/block-gaps/fetch.py` | Reads the header times of a node's best chain through its REST interface into the file that the others read |
| `scripts/block-gaps/gaps.py` | Counts the gaps by era against chance |
| `scripts/block-gaps/tail.py` | The return levels, with the bootstrap, and the correction for one-minute blocks |
| `scripts/block-gaps/figure.py` | Draws `docs/figures/block-gaps.svg` from the two files |
