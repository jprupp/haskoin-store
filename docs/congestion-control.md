# Congestion control for the requests of a store

A store asked for more than its cores can do slows down for everyone at once, the quick requests included. This
page says how the store decides how many long requests to answer at once, for whoever runs a busy store or changes
the code: `Haskoin.Store.Web.Admission` (the slots and the line) and `Haskoin.Store.Web.Congestion` (the signal and
the controller). What an operator watches is in [monitoring.md](monitoring.md#overload).

## In short

The store answers only so many long requests at a time, and the rest wait in a line. No fixed number is right, so
it measures two things: how long a thread that is ready to run waits for a core, and how much of its cores it
uses. It lets in more while the cores have room, and a quarter fewer when they fall behind, the way TCP shares a
link (CUBIC). The line absorbs a burst, and refuses requests at once when it stops emptying, the way Linux
manages the queues of its network links (CoDel). The cost: under overload some long requests are refused, and
fewer of those that compute are answered.

## Words used here

The shared words, such as store and xpub, are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **long request** | A request for a list, a whole block or an xpub. Only these are limited. |
| **slot** | The right to run one long request. A request holds its slot until its last byte is sent. |
| **the limit** | How many slots there are now. It moves between the **minimum** and the **ceiling**. |
| **the line** | The long requests that wait for a slot, first come first. |
| **capability** | GHC's word for a core that runs Haskell threads. |
| **probe** | A small thread on each capability that notes how late it is woken: its **lateness**. |
| **the signal**, **the delay** | How long a thread that is ready to run waits for a core, as the probes measure it. The **target** is the delay that counts as congestion: 25 ms. |
| **the controller** | The loop that looks at the signal every half second and moves the limit. |
| **round trip** | How long a request holds its slot, smoothed. |
| **CUBIC** | The rule by which TCP sets how much it sends. After a loss it sends less, climbs fast back toward the old rate, slows down near it, then tries more. |
| **CoDel** | A rule for queues. A queue that does not empty in a while is a bad one, and what waits in it is turned away: the line is then **overloaded**. |

## What is limited

Each route has a cost (`Cost` in `Haskoin.Store.Web`), and warpy-server's `around` admits a request by it, once its
route is found and before its parameters are read:

| Cost | Routes | Held? |
| --- | --- | --- |
| **Light** | Answer from memory, like `/health`. | Never. |
| **Short** | Look up one thing by its key: a transaction, a balance. | No: they are what most clients ask for, and they are quick. |
| **Long** | Answer lists, whole blocks and xpubs. | Each takes a slot while it runs, until its last byte is sent. |

## Why a fixed number is wrong

A request that waits for the disk gives its core back and wants many slots. A request that computes
wants about one slot a core: more only make every thread wait longer for its turn, the health check's included.
No fixed number suits both, and the mix changes with the clients.

## The signal: how late a woken thread runs

Each capability has a probe that waits for a bell. The bell rings every 10 ms while long requests run, and not at
all while none does. It is rung from outside GHC, through an eventfd, so the probe waits as a connection waits for
its socket. The probe notes how late it ran. That lateness is the length of the capability's queue of ready
threads, in time, as a request woken by the network finds it.

No bell rings on an idle store: each ring wakes a thread on every capability, and nothing is decided from the
probes while nothing is admitted. After a step of the controller in which no long request ran, waited or ended,
the probes and the controller stop, and wait for the next long request to take a slot or wait for one: an event,
not a timer.

It rises when the cores have more to do than they can. A thread that waits for the disk in a safe foreign call is
not in the queue, so it does not raise it. The pauses of GHC's collector are taken out: they stop idle cores as
much as busy ones, and fewer slots would not shorten them.

It also rises when one core has more to do than it can while others are idle. Each connection is held on one core,
the cores in turn, because a thread that moves to another core for each request finds cold caches there. So the
requests of one core's connections can compute at the same time and wait for each other. That does not cut the
limit, since a cut needs the cores at 90% too; the limit only does not grow in that step.

Every half second the controller takes the 90th percentile of the lateness, weighted by time so that every
capability counts alike. That is the delay.

The latency of the requests is not the signal: a slow request may just be a big one.

## The controller

Every half second the controller looks at the delay and at the use of the cores: the CPU time of the store, all
its threads included, over that of its capabilities, smoothed over about two seconds.

| What it sees | What the limit does | Why |
| --- | --- | --- |
| The delay over the target (25 ms), with the cores at 90% or more | It is cut by a quarter, at most once a round trip. | A cut takes effect as requests end. A second one before that would answer one congestion twice. |
| The delay under the target, every slot used, and the cores under 90% | It grows along the curve of TCP CUBIC: fast back toward the level it was last cut from, slower near it, then faster past it. | The store finds again the level that worked. The clock of the curve runs only while growth is allowed. |
| Anything else | It stays. | An idle store does not drift up to the ceiling, and a store whose cores are busy gains nothing from more slots. |

**The delay alone does not cut.** Requests that wait for the disk come back to the cores in bursts, and the probes
then read over the target for a moment while the cores are idle the rest of the time. A store that is really
behind uses its cores to the full.

**The bounds.** The limit stays between a minimum (two a core) and a ceiling (sixteen a core). A minimum equal to
the ceiling is a fixed cap.

The target cannot be much lower than GHC's time slice of 20 ms: a thread behind one other that computes waits
that long, which is normal scheduling.

## The line, and CoDel

A good queue absorbs a burst and empties again. A bad one stands, and every request waits for nothing. CoDel tells
the two apart:

1. It looks at intervals of 100 ms.
2. In each, it takes the shortest wait of the requests let in.
3. If even that was over 5 ms, the line stood all along. It is *overloaded* until the end of the next interval.

While the line is overloaded, a request that finds no free slot is refused at once, and one that has waited over
10 ms is refused.

**CoDel holds its fire while the limit is free to rise**: the cores under 90% and the limit under its ceiling. A
line that stands then waits for the limit to catch up with the load, as after a quiet spell; it does not mean that
the store is behind, and refused clients would wait a second for nothing.

**Otherwise a request waits until it gets a slot**, for at most a second, and a line of 64 requests takes no more.

**A refused request gets 429** with `{"error":"server-busy"}` and `Retry-After: 1`. It costs the store almost
nothing, and a load balancer learns at once that this store is full. Clients and proxies take a 429 with
`Retry-After` to mean "come back later"; it is the answer of nginx with `limit_conn_status 429` too.

**A request in line sets no timer.** GHC's timer manager can block under load, so a sweep enforces the waits, ten
times a second. A slot that comes free goes straight to the first in line.

## Reorganisations, and a store behind the fleet tip

Nothing here changes for a reorganisation: the slots, the line and its 429 are the same as at any other moment. A
reorganisation is a move of the fleet tip like any other ([fleet-mempool.md](fleet-mempool.md#when-the-tip-moves)),
and `/health` says `"reorganising": true` meanwhile, a fact that fails no check. A request that finds the fleet tip
at a block that its store has not imported yet waits for the import, in its slot if it is a long one
([one-fleet.md, "At each block"](one-fleet.md#at-each-block)). A store that is unwell (in conflict with the
keeper's next block, or not close to it, see
[one-fleet.md, "Close to the keeper's block"](one-fleet.md#close-to-the-keepers-block)) does not wait: it answers
503 `behind-fleet`, and the load balancer sends the request elsewhere.

## Configuration

| Option | Variable | Default | Meaning |
| --- | --- | --- | --- |
| `--max-requests` | `MAX_REQUESTS` | 16 a core | Ceiling of the limit; 0 turns the control off |

The other inputs are constants of `Haskoin.Store.Web`, which a builder changes there:

| Constant | Value | Meaning |
| --- | --- | --- |
| `minRequestsPerCore` | 2 a core | Minimum of the limit, where it starts; never above the ceiling |
| `targetDelay` | 25 ms | Delay of the scheduler that counts as congestion |
| `requestQueue` | 64 | Most requests that may wait |
| `requestWait` | 1 s | Longest wait while the line moves |

The step of the controller (half a second, a quarter down, CUBIC's curve up, 90% of the cores) and CoDel's figures
(5 ms over 100 ms) are fixed in the code: the usual values of these algorithms, none depending on the machine.

## What to watch

The StatsD metrics under `web.cap.` ([monitoring.md](monitoring.md#statsd) has the full list):

| Name | What it shows |
| --- | --- |
| `limit` | The limit: a sawtooth under load, the minimum when idle |
| `delay_us`, `lateness_us` | The signal, without and with the collector's pauses |
| `used`, `round_trip_us` | The use of the cores and the round trip that the controller sees |
| `overloaded` | 1 while CoDel refuses |
| `sojourn` | How long admitted requests waited |
| `refused_full`, `refused_waited`, `refused_codel` | Refusals by reason |
| `<route>.running`, `<route>.waited`, `<route>.held`, `<route>.refused` | For each long route: slots held now, the wait for a slot, the time a slot was held, and refusals |

A limit stuck at the ceiling with long waits points at the disk; one stuck at the minimum with a high delay points
at work that is not limited, such as short requests or another process.

## What it does not do

It does not limit short requests: a flood of balances is answered as it comes. The signal does not see a full
disk; the ceiling bounds it. It does not keep clients apart: limits per client belong in the proxy in front, such
as nginx. `haskoin-store-bench admission` compares no limit, a fixed limit and the adaptive one.
