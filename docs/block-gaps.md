# How long a node may go without a block before it is stuck

How the limit of the check `blocks` of `/health` was chosen: the age past
which a store says that its node's best block is too old. The code is
`blockTimeoutBy` and `blockTimeoutAt` of `Haskoin.Store.Web.State`, and the
scripts that made the numbers are in `scripts/block-gaps/`.

## In short

A store reports itself unhealthy when the newest block of its node is older
than a limit. The limit must be long enough that a node that works never
reaches it, and short enough that a node that is stuck is noticed. The
chance of a block does not depend on how long ago the last one came, so no
limit is perfectly safe: the longest gap between two real blocks is only
the longest so far. We looked at every block header that Bitcoin and
Bitcoin Cash have ever made, measured how far apart blocks really are, and
chose a limit that a working node should reach less than once in a thousand
years:

| Chain | Block interval | Limit |
| --- | --- | --- |
| Bitcoin and its test networks | ten minutes | 4 hours |
| Bitcoin Cash and its test networks | ten minutes | 8 hours |
| Bitcoin Cash and its test networks, after its switch | one minute | 90 minutes |

The operator can still give a limit of their own (`--block-timeout`), which
is then used as it is. The check cannot tell a stuck node from a network
whose miners have mostly left; "What the check cannot tell apart" below
says what that costs.

![Share of gaps longer than a given time, for Bitcoin and Bitcoin Cash, against chance alone](figures/block-gaps.svg)

## Words used here

| Word | What it means here |
| --- | --- |
| **gap** | The time between a block and the block before it, by the times written in their headers: how old the newest block had grown by the moment the next one was made. A gap that comes out negative (miners' clocks may run backwards) counts as 0. |
| **age** | The same thing seen from the store: how long ago the newest block was made. It grows until the next block comes, so it reaches the length of the gap. |
| **target interval** | The time that the difficulty rule aims at between blocks: ten minutes today, and one minute on Bitcoin Cash after May 2027. |
| **Poisson process** | Events that come at random, at a steady average rate, each moment as likely as any other, with no memory of the last one. Blocks found by mining behave so: whoever mines tries again and again, and each try has the same small chance. The gaps of a Poisson process are not all alike: with an average of 10 minutes, about 1 in 2.7 is longer than 10 minutes, 1 in 7.4 is longer than 20, and each further 10 minutes divides the number by 2.7. On a chart with a logarithmic scale that is a straight line. |
| **tail** | The long end of the gaps: the rare, very long ones. A **heavy** tail has more of them than a Poisson process; a **thin** one, fewer. |
| **return level, "once in N years"** | The length of a gap that, on average, is passed once in N years. It is an estimate of a rare event from the less rare ones around it. "Once in 1,000 years" does not mean that it takes a thousand years: it means that in any year the chance is about 1 in 1,000. |
| **90% interval** | The range that the estimate falls in nine times of ten if the data were drawn again (see "The method"). A wide range says how little the data tell. |

## The question

The question is: what is the chance that this node is stuck, when
its newest block is this old? The chance cannot be had by asking the node,
which is what the check is for. What can be had is the opposite: how often
does a node that works show a newest block this old? If that is practically
never, then an age past the limit is the node's fault, or the network's.

The store used 4 hours for every network. That is fine for Bitcoin, as
shown below. It nearly failed on Bitcoin Cash, and it is far too long for
the blocks of one minute that Bitcoin Cash makes from May 2027 (CHIP-2025-03,
"Faster Blocks"): with a block a minute, a node that has seen nothing for
four hours has missed 240 blocks, and an hour of silence is already a
very long time.

## Where the data came from

Every header of the main chain of both networks, from the first block to
height 979,202 (Bitcoin) and 980,734 (Bitcoin Cash), on 2026-12-07: its
height, its time and its median time past (the median of the times of the
eleven blocks up to it, the time that the rules use). They were read from
two nodes on the same machine, through their REST interface, 2,000 headers
a call:

    GET /rest/headers/2000/<hash>.json      (newer Bitcoin Core: /rest/headers/<hash>.json?count=2000)

`scripts/block-gaps/fetch.py` does it, and writes one line for each block:

    python3 -I scripts/block-gaps/fetch.py --url http://127.0.0.1:8332 --out btc.txt

The two files are 17 MB each and are not kept in the repository: anyone with
a node that serves REST (`-rest=1` on Bitcoin Core, `-rest` on Bitcoin Cash
Node) can make them again. The script was written for this document and has
not been run against a real node: its parsing was tried on a sample of the
documented answer, and the whole script against a stand-in HTTP server that
answers in that shape. The files that the tables below come from were read
with the same calls before the script existed, which was then written from
the description of them.

A header's time is written by the miner. The rules only ask that it is after
the median time past and not more than two hours ahead of the clock of the
node that checks it. So the gaps below are gaps of the miners' clocks, which
are close to real gaps but not exactly them.

## What the gaps look like

`scripts/block-gaps/gaps.py` counts the gaps by era, and says how many a
Poisson process with the same average would have had. The chains are split
where their rules changed, because the rule that sets the difficulty decides
how steady the blocks are.

    python3 -I scripts/block-gaps/gaps.py btc.txt btc y2012=160000
    python3 -I scripts/block-gaps/gaps.py bch.txt bch eda=478559 daa=504032 asert=661648

(The numbers are from a run on 2026-12-07; the commands print them.) "Seen" is how many gaps
passed the length; "chance" is how many a Poisson process of the same average
would have had in as many blocks.

**Bitcoin since 2012** (heights 160,000 to 979,202: 819,202 gaps in 14.94
years, average 575 s; the first three years have few miners and are left
out). The longest gaps: 2.32 h (July 2021), 2.15 h (2013), 2.04 h (2014), 2.04 h
(2021), 2.03 h (January 2024).

| Longer than | Seen | Chance |
| --- | ---: | ---: |
| 1 hour | 1,823 | 1,570 |
| 2 hours | 6 | 3.0 |
| 3 hours | 0 | 0.006 |
| 4 hours | 0 | 0.000 |

Bitcoin follows chance very closely, with a little more than chance in the
range of one hour (miners' clocks, and blocks that come in clusters) and
nothing beyond 2.5 hours. That is what a thin tail looks like. In the
figure, the blue line sits on the dashed one.

**Bitcoin Cash**, under three rules. The first two are gone and are not the
basis of any figure; they are here to show what they did.

| Era | Gaps | Years | Average | Longest gaps |
| --- | ---: | ---: | ---: | --- |
| Emergency difficulty rule ("EDA", Aug to Nov 2017) | 25,473 | 0.29 | 354 s | 13.1 h, 7.4 h, 7.2 h, 6.9 h |
| Rolling average of 144 blocks ("DAA", 2017 to 2020) | 157,616 | 3.01 | 602 s | 5.3 h, 4.1 h, 3.3 h, 3.2 h |
| aserti3-2d ("ASERT", since 2020-11-15, **the present rule**) | 319,086 | 6.06 | 600 s | 3.9 h (Apr 2024), 3.7 h (Feb 2024), 3.1 h, 3.0 h, 2.8 h |

| Longer than | EDA seen / chance | DAA seen / chance | ASERT seen / chance |
| --- | ---: | ---: | ---: |
| 1 hour | 224 / 1.0 | 1,581 / 398 | 2,132 / 785 |
| 2 hours | 68 / 0.0 | 63 / 1.0 | 48 / 1.9 |
| 3 hours | 36 / 0.0 | 5 / 0.003 | 4 / 0.005 |
| 4 hours | 22 / 0.0 | 2 / 0.0 | 0 / 0.0 |

Under ASERT the tail is heavier than chance. The likely reason is that
Bitcoin Cash shares its mining method with Bitcoin, so its miners move to
the chain that pays more, and a sudden move away leaves the difficulty too
high for the hash rate that remains until the rule catches up. We have not
checked that reason; the figure does not depend on it. The 4 hours of the
old limit was not passed, but a gap of April 2024 came within 6 minutes of
it and one of February 2024 within 17, and that is not a margin.

## The method

Counting gaps that never happened says little about gaps that might. So the
rare end is estimated from the less rare, with a standard tool of extreme
value statistics, "peaks over a threshold" (`scripts/block-gaps/tail.py`):

1. Pick a threshold, 1, 1.5 or 2 hours, and keep the gaps longer than it.
   Each is an **excess**: how far it went past the threshold.
2. Fit the **generalised Pareto distribution** to the excesses. It is the
   distribution that the long end of nearly any kind of data approaches. It
   has two numbers: a scale, and a shape. A shape of 0 is the thin tail of a
   Poisson process (an exponential one); above 0 it is heavier. The fit is
   made by the method of probability-weighted moments (Hosking and Wallis,
   1987), which holds up with few points.
3. Ask the fitted tail for the length passed once in N years, given how
   many gaps pass the threshold in a year. That is the return level.
4. To say how far to trust it, draw the excesses again with replacement 400
   times, redo the fit each time, and report the range that holds 90% of the
   answers (the "bootstrap").

The threshold is a trade: low, and the fit is made of many gaps but not all
belong to the tail; high, and the tail is right but made of few gaps. So all
three are run, and the range over them is given. The table shows the
length that is passed once in 100 years and once in 1,000 years (the 90%
interval in brackets), in hours:

| Chain (average) | Threshold | Once in 100 years | Once in 1,000 years |
| --- | --- | ---: | ---: |
| Bitcoin since 2012 (579 s) | 1 h (1,823 gaps) | 3.16 (2.87 to 3.56) | 3.94 (3.34 to 4.73) |
| | 1.5 h (126 gaps) | 2.56 (2.23 to 2.96) | 2.87 (2.29 to 3.73) |
| | 2 h (6 gaps) | 2.52 (2.06 to 2.70) | 3.99 (2.08 to 4.48) |
| Bitcoin Cash under ASERT (600 s) | 1 h (2,132 gaps) | 4.89 (4.20 to 5.79) | 6.36 (4.93 to 7.93) |
| | 1.5 h (285 gaps) | 4.19 (3.29 to 5.65) | 5.02 (3.48 to 8.12) |
| | 2 h (48 gaps) | 5.33 (3.14 to 8.46) | 7.52 (3.19 to 16.84) |

(The scripts compute the average slightly differently, to within one
percent, so a figure here may differ from one above in its last digit.)

Read it as: Bitcoin's gap passed once in 1,000 years is between 2.9 and 4.0
hours, and Bitcoin Cash's between 5.0 and 7.5 (the 2-hour threshold on
Bitcoin keeps only 6 gaps, and its upper bounds say nothing). With the
thin tail of chance alone the answers would be lower (about 3 hours for
Bitcoin and 4.1 to 5.1 for Bitcoin Cash, once in 1,000 years): the heavy tail of Bitcoin Cash
is the whole reason for its longer limit.

## Blocks of one minute

There is no history of them. From May 2027 Bitcoin Cash's target interval
drops to a minute, and the numbers have to come from the ten-minute data by
an assumption:

> A gap counted in target intervals keeps its distribution, and a year holds
> ten times as many blocks.

The first half says that a gap of 3 intervals is as likely when the interval
is a minute as when it is ten (it is for chance, which depends on the gap in
intervals alone). The second half costs: with ten times the blocks a year,
there are ten times as many chances of a rare gap, so what was "once in
1,000 years" is passed ten times as often, and the return level moves
lower in the units of intervals. `tail.py` makes that correction. For
Bitcoin Cash, once in 1,000 years, in minutes:

| Threshold | Gap passed once in 1,000 years, one-minute blocks (90% interval) |
| --- | ---: |
| 1 h | 49 (36 to 65) |
| 1.5 h | 35 (22 to 68) |
| 2 h | 64 (19 to 207) |

So about 35 to 64 minutes, from data of Bitcoin Cash. (A Bitcoin with
one-minute blocks, which does not exist, would be 19 to 29.) The right half
of the figure is this assumption made visible: the same curves, with the
gap counted in intervals, and the 90 intervals of the limit well beyond
them.

What does not scale, and argues for margin:

- **Miners' clocks.** A clock that is a few minutes wrong is invisible in a
  gap of an hour and is a whole gap in a block that should come in one
  minute.
- **The time of a block** may trail real time, and the rules allow it to be
  ahead of the clock by two hours. A node that is a minute late in hearing
  of a block, or a network that takes a minute to carry it, is nothing at
  ten minutes, and a block at one.
- **The behaviour of the miners** with blocks ten times as frequent has no
  record at all.

## The three values and their margins

| Chain | Limit | Passed once in 1,000 years, by the estimate | Margin |
| --- | --- | --- | --- |
| Bitcoin | 4 hours | 2.9 to 4.0 hours | the longest gap in 15 years is 2.32 hours, 1.7 times shorter; the upper end of the estimate is the limit itself |
| Bitcoin Cash, ten minutes | 8 hours | 5.0 to 7.5 hours | 1.1 to 1.6 times over the estimate; the longest gap of the present rule is 3.9 hours, twice shorter |
| Bitcoin Cash, one minute | 90 minutes | 35 to 64 minutes | 1.4 to 2.6 times over the estimate |

**4 hours for Bitcoin** is unchanged. It is what the store always had. The
data support it: no gap over 2.5 hours in 15 years, and an estimate that
touches it only at the pessimistic end. Making it longer would only delay
the news of a real stop.

**8 hours for Bitcoin Cash** is just over the top of the range that the
estimate gives for once in 1,000 years. The gap of 3.9 hours of April 2024
shows what the chain does in practice; 8 hours is twice that.

**90 minutes after the switch** is larger than every estimate of 1,000 years
and larger in units of intervals (90) than either ten-minute limit (24 and
48). The reason is what does not scale, above, and that a limit that is too
tight costs a false alarm on a service that people use, where one that is too
long costs some minutes of delay in a case where the network itself is in
trouble. It is a value to look at again with real data.

The values are constants of the code (`blockTimeoutBy`), and a limit set
from the command line replaces them.

## What the check cannot tell apart

A limit on the age only says that no block came. It cannot say why:

- A **stuck node** (it lost its peers, or its disk, or its chain is stalled)
  and a **network whose hash rate collapsed** look the same. With a tenth of
  the hash rate, blocks come on average 100 minutes apart on ten-minute
  blocks, and 10 minutes apart on one-minute blocks, until the difficulty
  rule catches up (140 days on Bitcoin, whose rule waits for 2,016 blocks;
  days under ASERT, whose adjustment has a half-life of two days).
  The check fails more and more often, and a failing check is what is wanted
  there too, but it is no proof that this node is at fault. The store has
  other checks (`node`, the lag between the node's headers and blocks) that
  do tell a node that lost its peers from a quiet network.
- A network that is **really stopped** (all miners gone) is the same again,
  and no number can distinguish it.

## When to redo it

Once Bitcoin Cash has made blocks of one minute for a few months. Then the
assumption of "Blocks of one minute" can be tested instead of assumed: make
the file again (`fetch.py`), count the gaps of the new era (`gaps.py` with
the height of the switch), fit the tail (`tail.py` with that height), and set
the limit of the one-minute chain from its own once-in-1,000-years level
with a margin. Redo the Bitcoin Cash ten-minute figure too if its tail
changes, and the Bitcoin one when it has twice the data.

## The scripts

All are plain Python 3, with no library.

| Script | What it does |
| --- | --- |
| `scripts/block-gaps/fetch.py` | Reads the header times of a node's best chain through its REST interface, into the file that the others read |
| `scripts/block-gaps/gaps.py` | Counts the gaps by era against chance (the tables above) |
| `scripts/block-gaps/tail.py` | The return levels, with the bootstrap, and the correction for one-minute blocks |
| `scripts/block-gaps/figure.py` | Draws `docs/figures/block-gaps.svg` from the two files; the SVG is written by hand and follows the page's light or dark scheme |

Run any of them that reads the data files with `python3 -I`.
