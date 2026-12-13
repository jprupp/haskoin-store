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
is already out of date.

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
| **close** | A store is close to a block when its newest block is fewer than two blocks below it ([one-fleet.md](one-fleet.md#close-to-the-keepers-block)). |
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

### The words, one by one

A **step** is the unit of everything on this page. Redis runs one script
at a time, from start to end, so a step sees and changes Redis with no
other store's step in the middle. How a step is made from Haskell code is
in [concurrency.md](concurrency.md#decisions-in-one-step).

A store's **lease** says "I am running". If the store dies, it stops
renewing its lease, and ten seconds later the other stores stop counting
it. The lease is not the keeping: every store has a lease, and only one
has the keeping. The lease says which stores count when the ballots are
added up, so that a dead store's old ballot does not keep a keeper in
place or push it out. The tenure says which one store may write.

The **tenure** is the keeping itself: the name of the store that keeps
and a random word, kept in `fleet:tenure`, with the time it runs out in
`fleet:tenure-ends`. The random word makes each tenure different, even
when the same store takes the keeping a second time. The code calls the
tenure the lease of the pool (`leaseTurn` of `Haskoin.Store.Mirror.Run`).

The keeper's **next block** is its node's best block, with the block's
height and the work of its chain. The keeper says it again at each turn
(`nextValue` of `Haskoin.Store.Fleet`).

A store's **vote** on the next block is one of three:

- it **agrees**: the block is on the store's own chain;
- it is **behind**: its chain lacks the block and has less work, so its
  node will go over to the block as soon as it hears of it;
- it is **in conflict**: its chain lacks the block and has at least as
  much work, so its node follows another branch and will not go over by
  itself.

A **ballot** is that vote with the block voted on, and the height and work
of the store's own newest block. It counts for ten seconds, as a lease
does.

A store is **unwell** when the check `fleet` of `/health` fails for it: it
is not close to the next block, or it is in conflict with it (`ailment` of
`Haskoin.Store.Fleet`). A load balancer then sends its requests elsewhere.
An unwell store still takes turns, reports and votes, so that the fleet
counts it.

**Fit for turns** is a different test, of the store's own blocks: it has
heard its node's best block since it started, and its blocks are within
the lag allowed of that block (`memberWell`;
[concurrency.md](concurrency.md#the-members-own-state)). A store that is
not fit takes no turn at all, so its lease runs out. Without this test, a
store that started far behind its node could take the keeping of an empty
Redis and set the tip at its old best block; the next move would go
through more blocks than a move goes through (fifty, `farthest`), and the
pool would be emptied and filled again from the node.

A store that lacks the tip's block **holds its requests** until its
follower has imported the block, which is right for a store one block
short. A store that is unwell answers 503 at once, so that a load
balancer sends the request to another store.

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
| **move** | `advance` of `Decide`, fenced | `fleet:tenure`, `fleet:tip`, the keeper's lease and recent blocks, the pool's version | `fleet:tip`, with the published pool |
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

Each rule is stated, then why it exists. "What fails without each rule"
says what the checker found when each rule was taken out. The rules are
`stepsDown` of `Haskoin.Store.Fleet`, the same for the keeper and for a
store that would take the keeping, and `ailment` for health. What an
unwell store says in `/health` is in [one-fleet.md](one-fleet.md#health).

1. **One writer.** Every write of the keeper names its tenure. Redis
   carries the write out only if that tenure is still the one in
   `fleet:tenure`: this is the fence. The keeper moves the tip only to its
   own newest block, as its last report gave it, and only while its lease
   runs.

   *Why:* two writers would put two mempools into one pool, as in the
   example of T and T' above.

2. **Close is one figure.** A store that is not close to the next block
   (fewer than two blocks below it, [one-fleet.md](one-fleet.md#close-to-the-keepers-block))
   is unwell. So is a store in conflict with it.

   *Why:* a store one block below the next block lacks at most one block,
   which its own follower brings in a moment, so it holds its requests. A
   store two blocks below is catching up, and is better unwell at once, so
   that its requests go elsewhere ("Why two blocks", below).

3. **Outnumbered.** The keeper steps down when more live stores are in
   conflict with its next block than agree with it. The keeper counts as
   one that agrees, so a tie keeps it. A store that is only behind counts
   for neither side.

   *Why:* with three stores, if A keeps and its node stays on a branch
   that the nodes of B and C left for a heavier one, B and C are in
   conflict with A's block: two against one. Without this rule, A would
   keep for ever and B and C would stay unwell. A store that is only
   behind goes over to the keeper's branch as soon as its node hears of
   it, so counting it would outvote a keeper whose node took a
   reorganisation first.

4. **Outpaced.** The keeper steps down when every other live store is two
   blocks or more past its next block, with at least as much work. A fleet
   of one is never outpaced.

   *Why:* if the keeper's node is stuck at block 100 while every other
   node is at 102, the tip stays at 100 for as long as the keeper keeps.

5. **Take only what you would keep.** When no tenure runs, a store takes
   the keeping only if rules 3 and 4 would not make it step down at once.

   *Why:* otherwise a store on a losing branch takes the keeping, steps
   down at its next turn, takes it again, and so on.

6. **Votes not yet cast are read.** A ballot may have been cast on
   another block than the one the rules are judging, such as the last
   keeper's next block. The rules then work out the vote that the store
   would cast on the block in question, from its recent blocks and its
   newest block.

   *Why:* during a reorganisation, the ballots in Redis are on the old
   keeper's block. Without this reading, a store would take the keeping on
   them and give it up as soon as the stores voted on its own block, and
   the keeping would go round the fleet while the nodes disagree.

7. **The keeper agrees with its own block.** The keeper's own ballot is
   always "agrees", whatever its store has imported.

   *Why:* during a reorganisation, the keeper's node switches to the new
   branch at once, and its database follows a moment later, so its newest
   block is below its node's best block and an ordinary vote would say
   "behind" or "in conflict". The keeper would vote against its own next
   block and make itself unwell, and a fleet of one would have nobody to
   answer requests until the store had imported the new blocks.

   The rule ends with the keeping. A keeper that gives the keeping up
   casts an ordinary ballot in the same step: if its node left its own
   next block for another branch, the ballot says "in conflict", and the
   store is unwell and sends its requests elsewhere.

8. **The last next block stays.** When the keeper gives the keeping up,
   its next block stays in Redis until another store takes the keeping.

   *Why:* the stores go on voting on that block while nobody keeps, so a
   store on another branch stays in conflict, and unwell, and answers 503
   at once. A store with no vote cannot be in conflict, would look well,
   and its clients' requests would wait for a block that its node will
   never take.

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
  takes the keeping: one change of keeper, which is rare.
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
- **A fleet split three ways** (say two stores on block X, two on Y and
  one on Z, of the same work) has no keeper, since each branch is
  outnumbered by the other two. It answers from the last tip until the
  next block brings the nodes onto one branch. No tie-break is built.
- **What Redis cannot know.** A store that takes the keeping before
  store C has reported its node's new block may have to step down once C's
  report lands. Each store reports as soon as its node gives it a new best
  block, so the moment is short.
- **The one event of a change of keeper** is a new tenure. The step that
  takes it says so (`hold` gives `TakenAnew`), and `keepingBegins` of
  `Haskoin.Store.Fleet.Member` runs once for it. Whatever a new keeper does
  once starts there. Its mirror starts from its node, and repairs the pool
  that the last keeper left from a reading of its node's mempool
  ([mempool-mirror.md](mempool-mirror.md#who-mirrors)).

## What was checked, and how far

`Haskoin.Store.Fleet.KeepingSpec` is the checker: a model checker, a
program that tries every possible order of events in a small example,
rather than a few orders chosen at random. It runs in the test suite
(`haskell-dev test`).

It runs the stores' own code. Every step that writes Redis is the very
decision that a store runs (`turn`, `advance` of
`Haskoin.Store.Fleet.Pool.Decide`), run against a model of Redis in
Haskell (`Haskoin.Store.Fleet.Atomic`). Every choice that a store makes
between its steps is the store's own function (`ailment`, `nextStep`).
What the checker adds is the **world**: the blocks, the stores, what each
store's node has, and the events still to come (a node hears a block, a
store stops, a store starts). From the first state of a world it follows
every order of the stores' steps, their followers' imports, the events,
and a ballot, a lease or a tenure running out between any two steps. The
clock of the model stands still, and things run out by a step of their
own, which allows more orders than a real clock would.

The worlds have fleets of one, two and three stores; one or two blocks on
one chain or on two branches of more work or of the same work; a store
that stops and starts again; and recent blocks reported deeper than any
chain of these worlds. Each world is a group of its own (`slow-specs`).
A fleet of four stores has too many states, so a second test draws 300
random runs of two to four stores on five blocks of two branches, and
checks that a store that breaks the rule of health is mended within three
rounds of turns.

The properties, each checked in every state, or of every run:

- **(a) Safety: one writer.** Only the keeper changes the next block or
  the tip: a step that changes either is a step of the store whose tenure
  is in Redis just after the step, and, for a move, just before it too.
  That a store answers only from a block that it has is by the code: a
  request at a tip that its store lacks waits (`memberAwaitTip`).
- **(b) No deadlock, and (d) liveness.** Every fair run without events
  (one in which every running store goes on taking its steps) ends in
  states where a store keeps, has said its node's block, has imported it
  and has moved the tip to it, or where no store may keep, each one
  outnumbered or outpaced. So a stuck keeper, or one on a losing branch,
  is replaced.
- **(c) No livelock.** No fair cycle of steps changes the keeping.
- **(e) Health.** A store that is well has the tip's block, or is about to
  get it, except when its node is one block below the next block or the
  tip, with less work: such a store holds its requests until its node
  hears the block. No fair run stays among states that break this for
  ever, and no run without events comes to rest in one.
- **The changes of keeper**: each world has a bound on the most that a
  fair run without events can make (one, or two for a burst of two blocks
  and for two of three nodes going over to a heavier branch). The first
  election counts as one.
- **(f) No race.** See "Races" below.
- **(g) The fleet only moves forward.** After every step the pair of the
  count of moves of the tip (`fleet:moves`) and the published version of
  the pool (`pool:published`) is the same or higher. That a request is
  answered from the state of Redis after it began is by the code, and
  tested ([one-fleet.md](one-fleet.md), "The fleet only moves forward").

The worlds with a reorganisation also check that the keeper moves the tip
only to a block that is still on its main chain (`Unsettled` of
`moveTip`), so the tip never lands on a block that is on its way out.

## Races

A race is a pair of steps whose order matters. Here are the pairs of the
keeping, and why each order is sound. "Checked" means that the checker
goes through both orders; "by the code" means an argument that it does not
make.

1. **Another store's turn step comes between this store's look and its
   turn step.** The turn step reads the next block again, inside its own
   step, and votes on the block of that moment: with what the look found
   if it is the same block, and from the store's recent blocks (rule 6)
   if not. The ballots and the tenure are read in the step too. Checked,
   in a simpler form: the checker runs the look and the turn step as one
   move, which is enough because the recent blocks that a store reports
   cover its whole chain in the small worlds.
2. **The store's node moves, or its follower imports, between its look
   and its turn step.** The turn step uses the look's values and reads
   neither again, so this is the same as a node that moves just after the
   turn step. Checked.
3. **Two turn steps at once.** Each is one step, so one comes first, and
   the second reads the tenure that the first wrote. Checked.
4. **A turn step takes the keeping, and the old keeper moves.** The move
   checks the tenure inside its own step (the fence). Checked: (a).
5. **The keeper moves, and its lease runs out.** The move reads the
   keeper's lease and newest block inside its own step (`keeperBlock`),
   and moves nothing if the lease ran out. Checked.
6. **The keeper's tenure runs out, and then it takes its turn step.** It
   takes a new tenure, if it may, as any store would: a change of keeper
   to the same store. Checked.
7. **The keeper writes the pool, and the keeper changes.** The writes of
   the pool are not steps of this machine. Each batch is a transaction of
   Redis that watches `fleet:tenure` and the pool's counter of versions
   (`Haskoin.Store.Fleet.Pool.Write`). An old keeper may have written
   ahead of the published version and never published it; the next
   keeper takes that back before it writes (`discardAhead`, under its own
   tenure), so readers never see it. The checker does not model the
   pool's versions; the property "a change of keeper with writes ahead"
   of `Haskoin.Store.Fleet.RedisSpec` checks it against a real Valkey,
   over every order of the old keeper's batch, the loss of its tenure,
   the new keeper's `discardAhead` and its first published batch.

## What fails without each rule

Each rule was taken out of the code in turn, and the checker run. The
world and the first property that breaks:

1. **One writer.** Every world: a keeper's tenure runs out between its
   turn step and its move, and another store takes the keeping. The old
   keeper writes the tip under a tenure that is not its own (a).
2. **Close is one figure.** A burst of two blocks: a store whose node has
   neither block stays well, and holds its requests for a block that its
   own import does not bring (e).
3. **Outnumbered.** Two of three nodes on the new branch: the keeper on
   the old branch keeps for ever, and the two others stay unwell (d).
4. **Outpaced.** A burst: a keeper whose node hears neither block keeps
   while the other node is two blocks past it, and the tip never moves (d).
5. **Take only what you would keep.** A burst, and two of three on the new
   branch: a store takes the keeping and steps down, again and again (c).
6. **Votes not yet cast are read.** Nothing fails in the checker. Without
   the rule, every ballot cast on the last keeper's block counts for
   neither side, so a store that would be outnumbered takes the keeping
   at once: the hand-over that rule 5 prevents.
7. **The keeper agrees with its own block.** Nothing fails in the checker,
   which does not ask that some store is well. The rule stays by the
   code: see its reason above.
8. **The last next block stays.** Taking the next block away is a write of
   `fleet:next` by a store that does not keep, which (a) counts as a
   fault. Past that nothing fails; the rule stays so that a store on
   another branch is unwell while nobody keeps.

And the rules inside rules:

- **A tie keeps the keeper** (rule 3): without it, a world where each
  node goes over in turn changes the keeping twice, and with two blocks of
  the same work a store breaks the rule of health.
- **A store that is only behind counts for neither side** (rule 3):
  without it, two of three on the new branch change the keeping three
  times.
- **The move only while the keeper's lease runs** (rule 1): nothing fails
  in the checker. Redis forgets the recent blocks of a store whose lease
  and ballot ran out only when another store reports, so without the rule
  the move would depend on when the other stores happen to report.
