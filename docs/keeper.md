# The keeper

How the stores of a fleet choose the one store that writes the pool and
moves the tip, the keeper; how that store hands the job over; and what was
checked of it. This page is the home of the keeper: its lease, its tenure,
the rules by which it is chosen and steps down, and the checker. It
describes the code; it is not part of the package.

## In short

Take two stores, A and B, that share one Redis. Each follows its own node,
and each node has its own mempool. The fleet has one pool, in Redis. If A
wrote its node's mempool into the pool and B wrote its own, the pool could
end up with a transaction T from A's node and a transaction T' from B's
node that both spend the same output of a transaction U. No node would
ever hold both. So one store at a time writes the pool and moves the tip:
the **keeper**. The others only read.

Choosing that one store is harder than it looks:

- The stores share nothing but Redis. No store can ask another anything.
- A store can stop or hang at any moment, and must not hold the others up.
- Between two steps of one store, any number of steps of other stores can
  happen.

Here is the kind of mistake this allows. Store A reads Redis and sees that
the fleet is at block 100. A moment later, the keeper B moves the tip to
block 101 and then hangs. A now takes the keeping on what it read, which
is already out of date. An early design of the keeping did exactly this.

So the whole of a store's decision about the keeping is one step that
Redis carries out alone, on what Redis holds at that moment. Redis can do
this because it runs a small program, a Lua script, from start to end
without running anything else in between. In outline:

1. Every store takes a **turn** every two seconds and at each new block.
2. In its turn, a store tells Redis which blocks it has, and casts a
   **ballot** on the block that the keeper says it will move the tip to
   next.
3. When nobody keeps, a store takes the keeping, if the rules would not
   make it give the keeping up at once.
4. The keeper's hold on the keeping, its **tenure**, lasts ten seconds,
   and the keeper renews it at each turn. Every write of the keeper checks,
   in the same step, that the tenure is still its own.
5. The keeper steps down when the other stores' ballots show that its node
   is on a losing branch, or has fallen behind them all.

The production code is a small machine of steps. A test program, the
**checker**, runs that very code through every possible order of the
steps of the stores, in small examples, and checks that the rules hold in
every state it reaches.

## Words used here

The words that every page shares (store, fleet, the pool, the tip, turn,
decision) are in [README.md](README.md). This page adds the words below.
Each is explained again where the page first uses it.

| Word | What it means here |
| --- | --- |
| **the keeping** | The job of the keeper: writing the pool and moving the tip. |
| **step** | One thing a store does that Redis carries out alone and whole, with nothing of another store in between: a decision of `Haskoin.Store.Fleet.Pool.Decide`. |
| **lease** | A store's claim, in Redis, that it is running (`fleet:lease`). It lasts ten seconds, and each turn renews it. |
| **live** | A store whose lease has not run out. |
| **report** | What a store tells Redis at each turn: its recent blocks (`fleet:recent`) and its ballot. |
| **recent blocks** | The newest blocks of a store's own chain, newest first, that it can still answer from. |
| **next block** | The block that the keeper says it will move the tip to: its node's best block, with its height and work (`fleet:next`). |
| **vote** | What a store says of the next block: it **agrees**, it is **behind**, or it is **in conflict**. |
| **ballot** | A store's vote, with the block it voted on and the height and work of its own newest block (`fleet:votes`). It counts for ten seconds. |
| **close** | A store is close to a block when its newest block is fewer than two blocks below it. |
| **tenure** | One store's hold on the keeping, from when it takes it to when it gives it up or loses it (`fleet:tenure`, `fleet:tenure-ends`). |
| **fence** | The check, inside the step of each write of the keeper, that the tenure in Redis is still the keeper's own. |
| **turn step** | The one step of a turn that reports, takes or renews the keeping, and votes. |
| **look** | The reads that a store makes before its turn step. It writes nothing. |
| **move** | The keeper's step that moves the tip to its own newest block. |
| **follower** | The thread of a store that imports its node's blocks into its database. |
| **hold its requests** | A store that lacks the tip's block makes each request wait until its follower has imported it. |
| **unwell** | A store that fails the check `fleet` of `/health`: it is not close to the next block, or it is in conflict with it. |
| **fit for turns** | A store whose own blocks are healthy enough for it to take turns at all. |
| **change of keeper** | A new tenure. A store that takes the keeping again after losing it makes a change too. |
| **checker** | The test that goes through every order of the steps of small examples (`KeepingSpec`). |
| **world** | One small example for the checker: its blocks, its stores, and the events still to come. |
| **state** | Everything that Redis and the stores hold at one moment of a world. |
| **fair** | A run in which every store that is running goes on taking its steps. |

### The words, one by one

A **step** is the unit of everything on this page. Redis runs one script
at a time, from start to end, so a step that is one script sees and
changes Redis with no other store's step in the middle. Between two steps
of one store, any number of steps of the other stores can come. How a
step is made from Haskell code is in
[concurrency.md](concurrency.md#decisions-in-one-step).

A store's **lease** says "I am running". If the store's machine dies, the
store stops renewing its lease, and ten seconds later the other stores
stop counting it. A store whose lease runs is **live**. The lease is not
the keeping: every store has a lease, and only one has the keeping. The
two are kept apart because they answer two questions. The lease says
which stores count when the ballots are added up, so that a dead store's
old ballot does not keep a keeper in place or push it out. The tenure
says which one store may write. A store can be live without keeping, and
for a moment a keeper can still hold its tenure after its lease ran
out. It may not move the tip then (rule 1).

The **tenure** is the keeping itself. It is the name of the store that
keeps and a random word, kept in `fleet:tenure`, with the time it runs
out in `fleet:tenure-ends`. The random word makes each tenure different,
even when the same store takes the keeping a second time. The code calls
the tenure the lease of the pool (`Haskoin.Store.Fleet.Lease`,
`leaseTurn`); these pages say tenure, and keep the word lease for a
store's claim that it is running.

The keeper's **next block** is its node's best block, with the block's
height and the work of its chain, as the node gives them. The keeper says
it again at each of its turns. Its layout in Redis is `nextValue` of
`Haskoin.Store.Fleet`.

A store's **vote** on the next block is one of three:

- it **agrees**: the block is on the store's own chain;
- it is **behind**: its chain lacks the block and has less work, so its
  node will go over to the block as soon as it hears of it;
- it is **in conflict**: its chain lacks the block and has at least as
  much work, so its node follows another branch and will not go over by
  itself.

A **ballot** is that vote with what goes with it: the block voted on, and
the height and work of the store's own newest block. It counts for ten
seconds, as a lease does.

A store is **unwell** when the check `fleet` of `/health` fails for it:
it is not close to the next block, or it is in conflict with it
(`ailment` of `Haskoin.Store.Fleet`). A load balancer then sends its
requests elsewhere. An unwell store still takes turns, reports and votes,
so that the fleet counts it.

**Fit for turns** is a different test, of the store's own blocks: it has
heard its node's best block since it started, and its blocks are within
the lag allowed of that block (`memberWell`;
[concurrency.md](concurrency.md#the-members-own-state)). A store that is
not fit takes no turn at all, so its lease runs out. Without this test, a
store that started far behind its node could take the keeping of an
empty Redis and set the tip at its old best block. The next move, to
the real head of the chain, would then go through more blocks than a move
goes through (fifty, `farthest`), so the pool would be emptied and filled
again from the node.

A store that lacks the tip's block **holds its requests**: each request
waits until its follower has imported the block, and is then answered
from it. That is right for a store one block short, which has the block a
moment later. A store that is unwell instead answers 503 (unavailable)
at once to `/health` and to requests, so that a load balancer, the proxy
in front of the fleet that picks a store for each request, sends them to
another store.

## One store's turn

A store's turn has two or three steps, always in this order:

1. **The look.** The store asks its node for its best block, and reads
   its own recent blocks, its own newest block and the keeper's next
   block. It writes nothing.
2. **The turn step.** In one step of Redis, the store reports, takes,
   renews or gives up the keeping, and votes on the next block.
3. **The move**, for the keeper only. In one step, the keeper moves the
   tip to its own newest block, if its tenure is still its own.

Apart from its turns, the store's follower imports each block as soon as
the store's node has it.

```mermaid
stateDiagram-v2
    direction LR
    [*] --> Between
    Between --> Looked: look (reads only)
    Looked --> Between: turn step, not keeping
    Looked --> Keeping: turn step, keeping
    Keeping --> Between: move of the tip
```

In the code, a turn is `memberTick` of `Haskoin.Store.Fleet.Member`, and
the order of its steps is `nextStep` of `Haskoin.Store.Fleet` (`Step`).

### The life of a tenure

The keeping of the whole fleet is in one of two states: a tenure runs, or
none does.

```mermaid
stateDiagram-v2
    direction LR
    [*] --> NoKeeper
    NoKeeper --> Kept: a turn step takes the keeping
    Kept --> Kept: the keeper's turn step renews it
    Kept --> NoKeeper: the keeper steps down, its store stops, or ten seconds pass without a renewal
```

Only a turn step takes or renews a tenure. A tenure ends in one of three
ways:

- **The keeper steps down**, in its turn step, by the rules below.
- **Its store stops.** A store that stops gives its tenure up at once
  (`release`), so the next store to take a turn can take the keeping.
- **It runs out.** A tenure lasts ten seconds, as a lease does, and the
  keeper renews it at each turn step. If the keeper dies, nobody renews
  it. The fleet then goes without a keeper for ten seconds at most, plus
  one turn of another store.

A keeper whose store is not fit for turns takes no turns, so it does not
renew its tenure. Its mirror, the part of the keeper that writes the pool, must stop
writing by the time the tenure runs out, since another store may keep by
then, and two keepers would write two mempools into one pool. So
the mirror lets the keeping go by a timer of the tenure's length, started
at the keeper's last renewal (`Haskoin.Store.Mirror.Run`).

### A change of keeper, step by step

This figure shows why every write of the keeper carries the fence. Store A
keeps, and hangs, for example in a long pause of its garbage collector.

```mermaid
sequenceDiagram
    participant A as store A (keeper)
    participant R as Redis
    participant B as store B
    A->>R: turn step: renew tenure A:x1
    Note over A: A hangs for more than ten seconds
    Note over R: tenure A:x1 runs out
    B->>R: turn step: no tenure runs, take tenure B:y7
    Note over A: A wakes up, still believing that it keeps
    A->>R: move of the tip, under tenure A:x1
    R-->>A: refused: the tenure is B:y7
    A->>R: next turn step
    R-->>A: another store keeps
```

Without the fence, A would move the tip after B had taken over, and the
fleet would have two writers. The tip could jump back and forth between
A's block and B's block, and the pool would receive writes from two
mempools, as in the example of T and T'. With the fence, A's late write
does nothing.

## The steps, and what each reads and writes

| Step | Code | Reads | Writes |
| --- | --- | --- | --- |
| **look** | `memberTurn`, before its step | the node's best block; the store's recent blocks and newest block; `fleet:next` | nothing |
| **turn step** | `turn` of `Decide` | `fleet:lease`, `fleet:votes`, `fleet:recent`, `fleet:tenure`, `fleet:tenure-ends`, `fleet:next` | the store's recent blocks, ballot and lease; the tenure; `fleet:next` if it keeps |
| **move** | `advance` of `Decide`, fenced | `fleet:tenure`, `fleet:tip`, the keeper's lease and recent blocks, the pool's version | `fleet:tip`, with the pool and the cache |
| **import** | the follower | its node's blocks | the store's own database only |
| **release** | `release` of `Decide`, when a store stops | `fleet:tenure` | the tenure, given up |
| **running out** | the clock of Redis | | nothing: a ballot, lease or tenure not renewed stops counting |

The turn step does all of its work in one step, for three reasons:

- The keeping is taken on the ballots as they are at that moment, not as
  the look found them.
- A new keeper says its next block in the same step that gives it the
  keeping. No store sees the new keeper with the last keeper's block.
- Each ballot is cast on the next block of that moment.

A store that takes the keeping also clears what the last keeper said in
Redis: its next block and the status of its mirror.

## The rules

Each rule is stated, then why it exists, with what would go wrong without
it. The section "What fails without each rule" says what the checker
found when each rule was taken out. The rules are `stepsDown` of
`Haskoin.Store.Fleet`, the same for the keeper and for a store that would
take the keeping, and `ailment` for health. What an unwell store says in
`/health` is in [one-fleet.md](one-fleet.md#health).

1. **One writer.** Every write of the keeper names its tenure. Redis
   carries the write out only if that tenure is still the one in
   `fleet:tenure`: this is the fence. The keeper moves the tip only to its
   own newest block, as its last report gave it, and only while its lease
   runs.

   *Why:* two writers would put two mempools into one pool, as in the
   example of T and T' above. A keeper that hung while another store took
   over must write nothing when it wakes (the figure above).

2. **Close is one figure.** A store is close to a block when its newest
   block is fewer than two blocks below it. A store that is not close to
   the next block is unwell. So is a store in conflict with it.

   *Why:* say the next block is at height 102. A store at height 101 lacks
   at most one block, which its own follower brings in a moment; it holds
   its requests until then. A store at height 100 lacks the tip's block
   and more: a catch-up, not one import. It is better unwell at once, so
   that its requests go elsewhere. Why the figure is two is below, in
   "Why two blocks".

3. **Outnumbered.** The keeper steps down when more live stores are in
   conflict with its next block than agree with it. The keeper counts as
   one that agrees, so a tie keeps it. A store that is only behind counts
   for neither side.

   *Why:* take three stores. A keeps, and its node stays on a branch that
   the nodes of B and C left for a heavier one. B and C are in conflict
   with A's next block: two against one. Without this rule, A would keep
   the keeping for ever, and B and C would stay unwell. A store that is
   only behind (its chain has less work than the keeper's block) does not
   count, because its node goes over to the keeper's branch as soon as it
   hears of it. Counted as in conflict, such stores
   would outvote a keeper whose node took a reorganisation first.

4. **Outpaced.** The keeper steps down when every other live store is two
   blocks or more past its next block, with at least as much work. A fleet
   of one is never outpaced.

   *Why:* if the keeper's node is stuck at block 100 while every other
   node is at 102, the tip stays at 100 for as long as the keeper keeps.
   This rule hands the keeping to a store that can move the tip.

5. **Take only what you would keep.** When no tenure runs, a store takes
   the keeping only if rules 3 and 4 would not make it step down at once.

   *Why:* without it, a store on a losing branch takes the keeping, steps
   down at its next turn, takes it again, and so on. The keeping would
   change hands again and again while nothing in the fleet changes.

6. **Votes not yet cast are read.** A ballot may have been cast on
   another block than the one the rules are judging, such as the last
   keeper's next block. The rules then work out the vote that the store
   would cast on the block in question, from its recent blocks and its
   newest block.

   *Why:* during a reorganisation, the ballots in Redis are on the old
   keeper's block. Without this reading, a store would take the keeping on
   ballots cast on that other block, and give the keeping up as soon as
   the stores voted on its own block. The keeping would go round the fleet
   for as long as the nodes disagree.

7. **The keeper agrees with its own block.** The keeper's own ballot is
   always "agrees", whatever its store has imported.

   *Why:* during a reorganisation, the keeper's node switches to the new
   branch at once, and its next block is on that branch. The keeper's own
   database follows a moment later: it first takes back the blocks of the
   old branch, one by one, then imports the new ones. While it does, the
   store's newest block is below its node's best block, and an ordinary
   vote would say "behind" or "in conflict". Without this rule
   the keeper would vote against its own next block and make itself
   unwell. A fleet of one would then have nobody to answer requests until
   the store had imported the new blocks.

   The rule ends with the keeping. A keeper that gives the keeping up
   casts an ordinary ballot in the same step. Say its node left its own
   next block for another branch, which is why it steps down. An ordinary
   ballot then says "in conflict", and the store is unwell and sends its
   requests elsewhere. Had it kept its old "agrees", it would look well
   and hold its requests for a tip that it will never have.

8. **The last next block stays.** When the keeper gives the keeping up,
   its next block stays in Redis until another store takes the keeping.

   *Why:* the stores go on voting on that block while nobody keeps. A
   store on another branch then stays in conflict, and unwell, and answers
   503 at once, so its clients are sent to a store that can answer.
   Without the block it would have nothing to vote on. A store with no
   vote cannot be in conflict, and is not unwell by this check, so it
   would look well, and its clients' requests would wait for a block that
   its node will never take.

### Why two blocks

Rules 2 and 4 use one figure, two blocks (`closeBlocks`), on every
network. It is a fact of the protocol, not a span of time. The tip is the
keeper's newest block, and never above its next block. So a store one
block below the next block lacks one block at most, which its own import
brings in a moment. A store two blocks below it lacks the tip's block and
more. It is better unwell at once, its requests sent elsewhere, than well
and holding them while it catches up. And a change of keeper is cheap:
the pool is not emptied, requests go on being answered, and the new
keeper only reads its node's mempool and writes the difference into the
pool ([mempool-mirror.md](mempool-mirror.md#the-stores-pool-as-the-machine-sees-it)).
When the two nodes hold nearly the same mempool, the difference is
small.

- **What a burst does.** Blocks come at random, and a node can hear two
  of them a few seconds late. Its store is unwell for those seconds, which
  costs a load balancer a probe. If it is the keeper's node, and every
  other store has both blocks, the keeper steps down and another store
  takes the keeping: one change of keeper. On Bitcoin, one block in sixty
  comes within ten seconds of the one before. So a node ten seconds late
  does this about twice a day, and a node one second late about once in
  four days. With blocks a minute apart, as on Bitcoin Cash after its
  upgrade, one block in seven comes within ten seconds of the one before,
  and one in sixty within a second: a node one second late does it about
  twenty-four times a day.
- **A store whose node is stuck** is unwell once the chain is two blocks
  above it. A keeper whose node is stuck steps down once every other store
  is two blocks past it. Until then, the stuck store holds its requests
  ([one-fleet.md](one-fleet.md#at-each-block)), and the other stores
  answer at the new tip.

### What the rules mean for a fleet

- **The other stores' nodes decide what is valid.** Say the keeper's node
  rightly refuses a heavier chain that every other node took. The keeper
  steps down anyway (rule 4). The store leaves validity to its node, and a
  fleet follows what all its other nodes follow.
- **A fleet without a keeper** goes on answering from the last tip. The
  tip stays where the last keeper moved it, and the last keeper's next
  block stays too (rule 8). The stores on its branch answer. A store in
  conflict with that block, or two blocks below it, stays unwell and
  answers 503 at once, rather than wait for a block that its node will
  never take. The tip does not move, and the pool takes nothing new and
  lets nothing go.
- **A fleet split three ways** has no keeper. Take five stores: two on
  block X, two on block Y and one on block Z, three blocks of the same
  work. Each branch is outnumbered by the other two. The
  fleet waits for the next block, which brings the nodes onto one branch,
  and then one store takes the keeping. Meanwhile the fleet is as a fleet
  without a keeper (above): it answers from the last tip. No tie-break is
  built: a split of three is rare, and the next block settles it.
- **What Redis cannot know.** Say store C's node moves to a new block, and
  C has not reported it yet. A store that takes the keeping in that moment
  may have to step down once C's report lands. Each store reports as soon
  as its node gives it a new best block, so the moment is short, and a
  store takes the keeping only while nobody keeps. The checker counts
  such changes (below).
- **The one event of a change of keeper** is a new tenure. The step that
  takes it says so (`hold` gives `TakenAnew`), and `keepingBegins` of
  `Haskoin.Store.Fleet.Member` runs once for it. Whatever a new keeper does
  once starts there. Its mirror starts from its node, and repairs the pool
  that the last keeper left from a reading of its node's mempool
  ([mempool-mirror.md](mempool-mirror.md#who-mirrors)).

## What was checked, and how far

`Haskoin.Store.Fleet.KeepingSpec` is the checker. A checker of this kind
is often called a model checker: a program that tries every possible
order of events in a small example, rather than a few orders chosen at
random.

It runs the stores' own code. Every step that writes Redis is the very
decision that a store runs (`turn`, `advance` of
`Haskoin.Store.Fleet.Pool.Decide`). The decision runs against a model of
Redis in Haskell (`Haskoin.Store.Fleet.Atomic`) instead of a real Redis.
Every choice that a store makes between its steps is the store's own
function (`ailment`, `nextStep`). What the checker adds is the world: the
blocks, the stores, what each store's node has, and the events still to
come (a node hears a block, a store stops, a store starts).

From the first state of a world, the checker follows every order of:

- the stores' steps;
- their followers' imports;
- the events of the world;
- a ballot, a lease or a tenure running out, between any two steps.

The clock of the model stands still. Instead, a ballot, a lease or a
tenure runs out by a step of its own, which can come at any moment. That
allows more orders than a real clock would. Two states that differ only
in the names of the stores, or in the random word of a tenure, count as
one.

The properties, each checked in every state, or of every run:

- **(a) Safety: one writer.** Only the keeper changes the next block or
  the tip. Exactly: a step that changes either is a step of the store
  whose tenure is in Redis just after the step, and, for a move, just
  before it too. A second half, that a store answers only from a
  block that it has, is by the code and not checked here: a request at a
  tip that its store lacks waits (`memberAwaitTip`).
- **(b) No deadlock, and (d) liveness.** A deadlock is a state from which
  nothing can go on. Liveness means that the fleet gets where it should.
  Every fair run without events ends in states of one of two kinds:
  - a store keeps, has said its node's block, has imported it, and has
    moved the tip to it;
  - or no store may keep, each one outnumbered or outpaced.

  So a stuck keeper, or a keeper on a losing branch, is replaced.
- **(c) No livelock.** A livelock is a cycle in which the stores keep
  acting and nothing settles. No fair cycle of steps changes the keeping.
- **(e) Health.** A store that is well should have the tip's block, or be
  about to get it. A store breaks this rule when it is well, has imported
  its node's best block, has reported it, and still lacks the tip's
  block. There is one exception: its node is one block below the next
  block, or one block below the tip, with less work. Such a store holds
  its requests until its node hears the block. A store may break the rule
  for a few steps, as when a new keeper has taken the keeping and not yet
  moved the tip. So the checker asks two things: that no fair run stays
  among such states for ever, and that no run without events comes to
  rest in one.
- **The changes of keeper**: the most that a fair run without events can
  make, from any state that the world reaches. The table below gives the
  figure for each world.
- **(f) No race.** See "Races" below.
- **(g) The fleet only moves forward.** No step takes the fleet back to
  an older state. The state is measured by a pair: the count of moves of
  the tip (`fleet:moves`), then the published version of the pool
  (`pool:published`). After every step the pair is the same or higher,
  comparing the first number and then the second. This holds in every
  world, and in the runs drawn at random. That a request is answered from
  the state of Redis after it began is by the code, and tested
  ([one-fleet.md](one-fleet.md), "The fleet only moves forward").

**The bounds.** Every state of each world of the table is checked, and no
other world. Between them, the worlds have:

- fleets of one, two and three stores: three for an election on one
  block, and for nodes that start on two branches, one against two;
- one or two blocks above the first, on one chain, or on two branches of
  more work or of the same work;
- each store's node hearing its blocks in their order, and the stores in
  any order between them; one store stopping and starting again;
- a ballot, a lease or a tenure running out between any two steps;
- recent blocks reported deeper than any chain of these worlds.

| World | States | Changes of keeper, at most | Time |
| --- | --- | --- | --- |
| a store alone takes the keeping and a block | 93 | 1 | 0.04 s |
| two stores elect a keeper, which takes a block to the tip | 3,180 | 1 | 2 s |
| three stores elect a keeper, which takes a block to the tip | 60,520 | 1 | 53 s |
| a burst of two blocks, heard in any order and as late as can be | 32,661 | 2 | 64 s |
| each node goes over to a branch of more work, one at a time | 35,285 | 1 | 38 s |
| a node never goes over to the branch of more work | 21,238 | 1 | 20 s |
| two of three nodes go over to a branch of more work, and one never does | 44,214 | 2 | 52 s |
| two nodes take two blocks of the same work | 6,573 | 1 | 3 s |
| a store stops and starts again while a block comes | 23,379 | 1 | 13 s |

The times are of one run of the worlds one after another (2026-12-07, on
a machine shared with other builds). Each world is a group of its own
(`slow-specs`), so the suite runs them side by side, in about the time of
the longest.

The first election counts as a change of keeper. Where a world allows two
changes, here is why:

- **Two of three nodes go over.** The store that imports first may be
  elected on its block before the others have imported theirs. They then
  outnumber it: the election, and one change.
- **A burst.** The keeper hangs and its tenure runs out. It wakes and
  takes a new tenure, which counts as a change. Then it steps down,
  outpaced, when the other store's node hears both blocks before its own.

One more thing the worlds with a reorganisation check: while the
keeper's store is taking blocks back, its recent blocks may still name a
block that it is about to take back. The keeper moves the tip only to a
block that is still on its main chain (`Unsettled` of `moveTip`), so the
tip never lands on a block that is on its way out.

**Beyond the bounds.** A fleet of four stores has too many states for the
suite. So a second test draws runs at random: 300 runs at each run of
the suite, in a few seconds. Each run has 20 to 120 steps, over a fleet of
two to four stores on five blocks of two branches, with a store that
stops and starts again, and things that run out. It checks that a store
that breaks the rule of health is mended within three rounds of turns.
A round is: each running store imports what it may and takes a whole
turn. The rounds are counted from the moment when what a stopped store
held has run out: its ballot, and a tenure that no running store holds,
both of which run out within a lease. A store that restarts does not know
its old tenure, and waits for it to run out as any other store does.

## Races

A race is a pair of steps whose order matters. Here are the pairs of the
keeping, and why each order is sound. "Checked" means that the checker
goes through both orders. "By the code" means an argument that the
checker does not make.

1. **Another store's turn step comes between this store's look and its
   turn step.** The other step may change the next block after the look
   read it. So the turn step reads the next block again, inside its own
   step, and votes on the block of that moment. If it is the block that
   the look found, the vote uses what the look found. If it is another
   block, the vote is worked out from the store's recent blocks, as in
   rule 6. The ballots and the tenure are read in the step too.
   Checked, but in a simpler form: the checker runs the look and the turn
   step as one move. That is enough because the vote on a changed block
   comes from the recent blocks alone, and in the checker's small worlds
   the recent blocks a store reports cover its whole chain. So the vote
   worked out from them is the vote the store's database would give.
2. **The store's node moves, or its follower imports, between its look
   and its turn step.** The turn step uses the node's best block and the
   store's blocks as the look found them, and reads neither again. So
   this is the same as a node that moves just after the turn step.
   Checked.
3. **Two turn steps at once.** Each is one step, so one comes first. Two
   stores never both take the keeping: the second reads the tenure that
   the first wrote. Checked.
4. **A turn step takes the keeping, and the old keeper moves.** The move
   checks the tenure inside its own step (the fence), and writes nothing
   once another tenure is in Redis. Checked: property (a).
5. **The keeper moves, and its lease runs out.** The move reads the
   keeper's lease and its newest block inside its own step
   (`keeperBlock`), and moves nothing if the lease ran out. Checked.
6. **The keeper's tenure runs out, and then it takes its turn step.** A
   turn step that finds its own tenure ran out takes a new one, if it may,
   as any store would. That is a change of keeper to the same store.
   Checked.
7. **The keeper writes the pool, and the keeper changes.** The writes of
   the pool are not steps of this machine. Each batch of writes is a
   transaction of Redis that watches `fleet:tenure` and the pool's counter
   of versions, and Redis carries it out only if neither changed
   (`Haskoin.Store.Fleet.Pool.Write`). An old keeper may have written
   ahead of the published version, and never published it. The next
   keeper takes that back before it writes (`discardAhead`, under its own
   tenure), so readers never see it. This checker does not model the
   pool's versions. It is checked instead against a real Valkey (a free copy of
   Redis that the tests run), by the
   property "a change of keeper with writes ahead" of
   `Haskoin.Store.Fleet.RedisSpec`. That property runs every order of:
   the old keeper's batch ahead, the loss of its tenure, the new keeper's
   `discardAhead`, and its first published batch. Requests read at a fixed
   version before and after each of these, and the property fails when
   `discardAhead` takes nothing back.

## What fails without each rule

Each rule was taken out of the code in turn, and the checker run on the
worlds of the table (all but the election of three) and on the runs at
random. Here is what fails without each rule: the world, and the first
property that breaks. For the rules that the checker does not need, it
says why the rule stays.

1. **One writer.** In every world: a keeper's tenure runs out between its
   turn step and its move, and another store takes the keeping. The old
   keeper then writes the tip under a tenure that is not its own (a).
2. **Close is one figure.** A burst of two blocks: a store whose node has
   neither block is two blocks below the next block. It stays well, and
   holds its requests for a block that its own import does not bring (e).
3. **Outnumbered.** Two of three nodes on the new branch: the keeper on
   the old branch keeps the keeping for ever, and the two others stay
   unwell (d).
4. **Outpaced.** A burst: a keeper whose node hears neither block keeps
   the keeping while the other node is two blocks past it, and the tip
   never moves (d).
5. **Take only what you would keep.** A burst, and two of three on the
   new branch: a store takes the keeping and steps down at once, again
   and again (c).
6. **Votes not yet cast are read.** Nothing fails in the checker. The
   rule stays because it gives rule 5 its sense. Without it, every ballot
   cast on another block than the candidate's counts for neither side. So
   a store that would be outnumbered at once takes the keeping whenever
   the ballots are on the last keeper's block, which is the hand-over that
   rule 5 is there to prevent. The small worlds do not show it, because
   such a hand-over stays within the number of changes of keeper that
   their table allows.
7. **The keeper agrees with its own block.** Nothing fails in the
   checker, which does not ask that some store is well. The rule stays by
   the code: without it, a keeper whose store takes blocks back over a
   reorganisation votes against its own next block and is unwell, and a
   fleet of one has nobody to answer until its store has imported the new
   blocks.
8. **The last next block stays.** In every world, taking the next block
   away is a write of `fleet:next` by a store that does not keep, which
   (a) counts as a fault. Past that, nothing fails. The rule stays so that
   a store on another branch is unwell while nobody keeps, rather than
   well with nothing to vote on.

And the parts of the rules that read as details:

- **A tie keeps the keeper** (in rule 3). Without it, each node going
  over one at a time, and a node that never goes over, change the keeping
  twice; and with two blocks of the same work a store breaks the rule of
  health.
- **A store that is only behind counts for neither side** (in rule 3).
  Without it, two of three on the new branch change the keeping three
  times.
- **The move only while the keeper's lease runs** (in rule 1). Nothing
  fails in the checker. The rule stays because the move reads the
  keeper's recent blocks, and Redis forgets the recent blocks of a store
  whose lease and ballot ran out only when another store reports. Without
  the rule, whether a keeper whose lease ran out still moves the tip
  would depend on when the other stores happen to report: the same fleet
  could move the tip or not by luck, and no test could pin it down.

## Designs that were rejected

- **A turn in four steps** (report, take the keeping, vote again, say the
  next block). Each step read what the others wrote. The checker found a
  store that took the keeping on a report a moment old, after another
  keeper had moved the tip.
- **Refusing the report of a store that lacks the tip's block.** The
  checker found the fleet stuck for ever, with two of three nodes on a new
  branch. The keeper on the old branch is outnumbered and steps down. The
  store left there may not take the keeping. The two on the new branch
  are refused, as neither has the old tip's block. So every report is
  taken: a store that lacks the tip's block holds its requests until it
  has it.
- **A span of time for "behind"** (thirty minutes of blocks). Two blocks
  is a fact of the protocol, and a change of keeper costs only a repair of
  the pool, so nothing needs the longer wait.
- **The times in the blocks' headers** (a store is behind only when its
  newest block is also older than the block above it). It fails in an
  honest world: a long gap, then two blocks a few seconds apart, make a
  node a few seconds late look behind. Its repair needed header times in
  three places.
