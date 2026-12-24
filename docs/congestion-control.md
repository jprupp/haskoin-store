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

Lists of more than 5,000 entries take turns apart from the rest, one a core, so that many at once neither fill the
memory nor hold the slots of the others.

## Words used here

The shared words, such as store and xpub, are in [README.md](README.md).

| Word | What it means here |
| --- | --- |
| **long request** | A request for a list, a whole block or an xpub. Only these are limited. |
| **slot** | The right to run one long request. A request holds its slot until its last byte is sent. |
| **huge list** | A list of an address, or of several, with more than 5,000 entries. |
| **turn** | The right to answer one huge list, in place of a slot. A turn that is kept too long **lapses**: it goes to another request, and the answer goes on without it. |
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
| **Long** | Answer lists, whole blocks and xpubs. | Each takes a slot while it runs, until its last byte is sent; a huge list, a turn instead. |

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

It rises when the cores have more to do than they can, and when a thread that is held on a core computes for long
there ([Which thread answers](#which-thread-answers)). A thread that waits for the disk in a safe foreign call is
not in the queue, so it does not raise it. The pauses of GHC's collector are taken out: they stop idle
cores as much as busy ones, and fewer slots would not shorten them.

Every half second the controller takes the 90th percentile of the lateness, weighted by time so that every
capability counts alike. That is the delay.

The latency of the requests is not the signal: a slow request may just be a big one.

## Which thread answers

Each connection has a thread, held on one core: the first connection on the first core, the second on the next, and
so on in turn. A thread that is not held is moved to an idle core nearly each time that the network wakes it, and
each request then wakes a second core for nothing.

The price is that a held thread cannot go to an idle core. While one computes, the other connections of its core
wait for up to two of GHC's time slices, 40 ms. So nothing may compute for long on the thread of a connection:

| Request | Who answers it |
| --- | --- |
| **Light**, **Short** | The thread of the connection. They read one thing. |
| **Long**, and asks for little | The thread of the connection, in its slot. |
| **Long**, any other | A thread **apart**, which no core holds. The thread of the connection asks for the slot, and then sleeps until the last byte is sent. |
| **Long**, in a turn | A thread apart. With the control off, every long request counts as one in a turn. |
| A stream of events, a WebSocket | The thread of the connection: it sleeps between events. The addresses of an xpub that a client watches are derived apart. |

A request asks for little when it names at most 100 addresses or 7 transactions in its query (not in a form), has no
`offset`, and asks for one of these: the transactions or the unspent outputs of an address or of several, the balances
of several addresses, or transactions by their ids. That is what wallets ask for most, and a thread apart would wake
another core for each. If the list proves huge, only its first three pages are read on the thread of the connection:
the request then waits for a turn, and is answered from the start apart.

The transactions are few because each can be large, and a list of them is read, encoded and compressed whole: 100 of
100 kB each are 20 MB in hexadecimal. The wake that staying saves is little beside the work of 8 or more, and the
store shares a list of that length with other cores anyway (raw ones from 24). The limit is a count, not a size: 7
transactions of 100 kB each, 1.4 MB in hexadecimal, are still answered on the thread of the connection, and so is a
single one of any size, which is **Short**.

The probes are held as the connections are, so the signal is what a request really waits. If long requests computed
on held threads, one of them could put the delay over the target while the other cores are idle: the limit would
stay where it is, and CoDel would refuse requests that those cores could answer.

A connection that is stopped, by its timeout or because the server ends, stops the thread apart and waits for it. A
slot, a turn or a view of the database is thus free only once the work that used it has ended.

Over HTTP/2 the library answers each request on threads of its own, which no core holds.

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

## Huge lists take turns

A huge list is read and encoded by several threads, and seldom waits for the disk: a few of them use every core.
More at once finish no sooner. They only hold more memory, some ten megabytes each, and the slots that quick lists
could have. So the huge lists have a lane of their own, with its own line, and share neither slots nor line with the
other long requests.

**The store finds out as it reads.** The request does not tell: a wallet asks for all the outputs of its addresses
with no limit, and most have a few. So a list begins in a slot like any other, and its entries are read, a page of
2,048 at a time, before the answer starts:

1. If the list ends within 5,000 entries, it is answered in its slot, from the pages read.
2. If it does not, the request gives back its slot and its view of the database, waits for a turn, and is answered
   from the start. The first three pages of a huge list are read twice.

This holds for the lists of transactions and of unspent outputs of an address or of several, which are read and sent
in pages. The other lists are sent as they are read too, in a slot, however long they are.

**There is a turn for each core**, and never more than the ceiling of the slots. The line is served first come first.
It has no CoDel, and the controller does not change the number of turns.

**A request waits up to 20 seconds for its turn**, not one: the wait is for a few answers of a fraction of a second
each, and a client refused after a second would only ask again. The line has room for as many requests as the slots
and their line together, less the turns. A request that finds it full, or that waits in vain, gets the same 429 as
any other.

The 20 seconds are two thirds of the time after which Warp, the web server library, closes a silent connection. Over
HTTP/2 that time runs on while a request waits, and at its end the request is cut off, with no 429 to tell its client
to come back.

**A slow reader cannot keep a turn from the others.** A turn is held until the last byte is sent. It **lapses** when
another request waits and one of these is true:

- The turn is five seconds old, many times what a client that reads fast needs.
- The first in line has waited its 20 seconds. The oldest turn then lapses, whatever its age.

A turn that lapses goes to the first in line, and the old answer goes on without one. Slow readers who all come
at once are then all answered, and none is refused while the cores are idle.

**No more huge lists are in progress than the ceiling of the slots**, with a turn or without: as many as before there
were turns. At that number no turn lapses, and only then is a request refused for its wait. The sweep that enforces the
waits does all this.

**An answer holds a few pages, not the list.** The pages of a huge list are read up to four ahead of the network, and
dropped once sent. What a store holds for huge lists is then a few pages for each answer in progress: with clients that
read fast, one a core; with as many slow readers as the ceiling, one for each of them.

## Reorganisations, and a store behind the fleet tip

Nothing here changes for a reorganisation: the slots, the turns, the lines and their 429 are the same as at any
other moment. A reorganisation is a move of the fleet tip like any other
([fleet-mempool.md](fleet-mempool.md#when-the-tip-moves)), and `/health` says `"reorganising": true` meanwhile, a
fact that fails no check. A request that finds the fleet tip at a block that its store has not imported yet waits
for the import, in its slot if it is a long one ([one-fleet.md, "At each block"](one-fleet.md#at-each-block)). A
store that is unwell (in conflict with the keeper's next block, or not close to it, see [one-fleet.md, "Close to the
keeper's block"](one-fleet.md#close-to-the-keepers-block)) does not wait: it answers 503 `behind-fleet`, and the
load balancer sends the request elsewhere.

## Configuration

| Option | Variable | Default | Meaning |
| --- | --- | --- | --- |
| `--max-requests` | `MAX_REQUESTS` | 16 a core | Ceiling of the limit; 0 turns the control off, the turns too |

The other inputs are constants of `Haskoin.Store.Web`, and `hugeItems` of `Haskoin.Store.Web.State`, which a builder
changes there:

| Constant | Value | Meaning |
| --- | --- | --- |
| `minRequestsPerCore` | 2 a core | Minimum of the limit, where it starts; never above the ceiling |
| `targetDelay` | 25 ms | Delay of the scheduler that counts as congestion |
| `heldAddresses` | 100 | Most addresses that a long request may name and be answered on the thread of its connection |
| `heldTxs` | 4 | Most transactions that a long request may name and be answered there |
| `requestQueue` | 64 | Most requests that may wait |
| `requestWait` | 1 s | Longest wait while the line moves |
| `hugeItems` | 5,000 | Entries of the longest list that is answered in a slot |
| `hugeTurnsPerCore` | 1 a core | Turns for huge lists; never more than the ceiling |
| `hugeWait` | 20 s | Longest wait for a turn: two thirds of the timeout of a silent connection |
| `hugeKeep` | 5 s | How long a turn is kept while others wait for one |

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
| `sojourn` | How long admitted requests waited, for a slot or for a turn |
| `turns`, `turns_lapsed`, `turns_waiting` | Huge lists that hold a turn, that go on after theirs lapsed, and that wait for one |
| `refused_full`, `refused_waited`, `refused_codel` | Refusals by reason |
| `<route>.running`, `<route>.waited`, `<route>.held`, `<route>.refused` | For each long route: slots and turns held now, the wait for one, the time one was held, and refusals |

A limit stuck at the ceiling with long waits points at the disk; one stuck at the minimum with a high delay points
at work that is not limited, such as short requests or another process. Turns that lapse all the time point at clients
that read huge lists slowly.

## What it does not do

It does not limit short requests: a flood of balances is answered as it comes. The signal does not see a full
disk; the ceiling bounds it. It does not keep clients apart: limits per client belong in the proxy in front, such
as nginx. `haskoin-store-bench admission` compares no limit, a fixed limit and the adaptive one.
