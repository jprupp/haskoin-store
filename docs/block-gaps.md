# How long a node may go without a block before it is stuck

How the limit of the check `blocks` of `/health` is chosen: the age past
which a store says that its node's best block is too old. The code is
`blockTimeoutBy` and `blockTimeoutAt` of `Haskoin.Store.Web.State`, and the
scripts that give the numbers are in `scripts/block-gaps/`.

## In short

A store reports itself unhealthy when the newest block of its node is older
than a limit. The limit must be long enough that a node that works never
reaches it, and short enough that a node that is stuck is noticed. Blocks
come by chance, so no limit is perfectly safe. The limits are chosen so
that a working node should reach one less than once in a thousand years,
judged from every block header that Bitcoin and Bitcoin Cash have made:

| Chain | Block interval | Limit |
| --- | --- | --- |
| Bitcoin and its test networks | ten minutes | 4 hours |
| Bitcoin Cash and its test networks | ten minutes | 8 hours |
| Bitcoin Cash and its test networks, after its switch | one minute | 90 minutes |

The operator can give a limit of their own (`--block-timeout`), which is
then used as it is. The check cannot tell a stuck node from a network whose
miners have mostly left (see "What the check cannot tell apart").

![Share of gaps longer than a given time, for Bitcoin and Bitcoin Cash, against chance alone](figures/block-gaps.svg)

## Words used here

| Word | What it means here |
| --- | --- |
| **gap** | The time between a block and the one before it, by the times in their headers. A negative gap (miners' clocks may run backwards) counts as 0. |
| **age** | The same thing seen from the store: how long ago the newest block was made. It reaches the length of the gap when the next block comes. |
| **target interval** | The time that the difficulty rule aims at between blocks: ten minutes, and one minute on Bitcoin Cash from May 2027 (CHIP-2025-03, "Faster Blocks"). |
| **Poisson process** | Events at random, at a steady average rate, with no memory of the last one. Mining blocks behave so. With an average of 10 minutes, about 1 gap in 2.7 is longer than 10 minutes, and each further 10 minutes divides the number by 2.7: a straight line on a logarithmic chart. |
| **tail** | The rare, very long gaps. A **heavy** tail has more of them than a Poisson process, a **thin** one fewer. |
| **return level, "once in N years"** | The length of a gap that is passed, on average, once in N years: in any year the chance is about 1 in N. |

## What the data show

`scripts/block-gaps/fetch.py` reads the time of every header of a node's best
chain through its REST interface (`-rest=1` on Bitcoin Core, `-rest` on
Bitcoin Cash Node) and writes one line for each block. The files are large
and are not kept. A header's time is written by the miner, so the gaps are
those of the miners' clocks: close to real gaps, not exactly them.

    python3 -I scripts/block-gaps/fetch.py --url http://127.0.0.1:8332 --out btc.txt
    python3 -I scripts/block-gaps/gaps.py btc.txt btc y2012=160000
    python3 -I scripts/block-gaps/gaps.py bch.txt bch eda=478559 daa=504032 asert=661648

`gaps.py` counts the gaps by era against what a Poisson process with the
same average would give. The chains are split where their difficulty rule
changed, because that rule decides how steady the blocks are.

- **Bitcoin** (from height 160,000, the end of 2011) follows chance closely:
  a little more than chance near one hour, and nothing beyond 2.5 hours in
  15 years. That is a thin tail.
- **Bitcoin Cash** under its present rule (ASERT, since November 2020) has a
  heavier tail than chance. A likely reason, not checked, is that miners
  move to the chain that pays more, and a sudden move away leaves the
  difficulty too high until the rule catches up. Its two earlier rules are
  gone and are not the basis of any figure.

## The method

Counting gaps that never happened says little about gaps that might, so the
rare end is estimated from the less rare, by "peaks over a threshold"
(`scripts/block-gaps/tail.py`):

1. Pick a threshold (1, 1.5 or 2 hours) and keep the gaps longer than it.
2. Fit the generalised Pareto distribution to how far they pass it, by
   probability-weighted moments (Hosking and Wallis, 1987), which holds up
   with few points. Its shape is 0 for a thin tail and above 0 for a heavy one.
3. Read from the fit the length passed once in N years, given how many gaps
   pass the threshold in a year.
4. Redraw the excesses with replacement 400 times, fit again each time, and
   give the range that holds 90% of the answers.

All three thresholds are run and the range over them is used, because a low
one mixes in gaps that are not of the tail, and a high one leaves too few.

For one-minute blocks there is no history, so the ten-minute data are
scaled by an assumption: a gap counted in target intervals keeps its
distribution, and a year holds ten times as many blocks. `tail.py` makes the
correction. Beyond the numbers, what does not scale argues for margin: clock
errors of a few minutes, delays in carrying a block, and the behaviour of
miners at ten times the frequency.

## The three values and their reasons

| Chain | Limit | Why |
| --- | --- | --- |
| Bitcoin | 4 hours | The estimate of once in 1,000 years is 2.9 to 4.0 hours, and the longest real gap is 2.32 hours. A longer limit only delays the news of a real stop. |
| Bitcoin Cash, ten minutes | 8 hours | The estimate is 5.0 to 7.5 hours, and the longest gap under the present rule is 3.9 hours. |
| Bitcoin Cash, one minute | 90 minutes | The estimate is 35 to 64 minutes. The limit is larger than the estimate because of what does not scale, and because a limit that is too tight gives false alarms on a service that people use, where one that is too long costs minutes of delay when the network itself is in trouble. |

The values are constants of the code (`blockTimeoutBy`).

## What the check cannot tell apart

A limit on the age only says that no block came, not why:

- A **stuck node** (lost its peers or its disk) and a **network whose hash
  rate collapsed** look the same, until the difficulty rule catches up (140
  days on Bitcoin, days under ASERT). The check should fail then too, but
  it is no proof that this node is at fault. The check `node` (the lag
  between the node's headers and blocks) does tell a node that lost its
  peers from a quiet network.
- A network that is **really stopped** looks the same again.

## When to redo it

Once Bitcoin Cash has made blocks of one minute for a few months, the
assumption can be tested: make the file again (`fetch.py`), count the gaps
of the new era (`gaps.py` with the height of the switch), fit the tail
(`tail.py` with that height), and set the limit from its own
once-in-1,000-years level with a margin.

## The scripts

All are plain Python 3, with no library. Run those that read the data files
with `python3 -I`.

| Script | What it does |
| --- | --- |
| `scripts/block-gaps/fetch.py` | Reads the header times of a node's best chain through its REST interface into the file that the others read |
| `scripts/block-gaps/gaps.py` | Counts the gaps by era against chance |
| `scripts/block-gaps/tail.py` | The return levels, with the bootstrap, and the correction for one-minute blocks |
| `scripts/block-gaps/figure.py` | Draws `docs/figures/block-gaps.svg` from the two files |
