# The keeper

How the stores of a fleet choose the one store that writes the pool and moves the tip, the keeper; how that store
hands the job over; and what the checker proves of it. Read it to change the rules of the keeping or to understand a
change of keeper. This page is the home of the keeper: its lease, its tenure, the rules by which it is chosen and
steps down, and the checker.

## In short

Take two stores, A and B, that share one Redis. Each follows its own node, and each node has its own mempool. The
fleet has one pool, in Redis. If A wrote its node's mempool into the pool and B wrote its own, the pool could end up
with a transaction T from A's node and a transaction T' from B's node that both spend the same output of a
transaction U. No node would ever hold both. So one store at a time writes the pool and moves the tip: the
**keeper**. The others only read.

Choosing that one store is hard:

- The stores share nothing but Redis. No store can ask another anything.
- A store can stop or hang at any moment, and must not hold the others up.
- Between two steps of one store, any number of steps of other stores can happen. Store A reads Redis and sees
  the fleet at block 100; the keeper B moves the tip to block 101 and hangs; A takes the keeping on what it read,
  which is out of date.

So a store's whole decision about the keeping is one **step** that Redis carries out alone, on what Redis holds at
that moment: a Lua script, run from start to end with nothing else in between
([concurrency.md](concurrency.md#decisions-in-one-step)). In outline:

1. Every store takes a **turn** every two seconds and at each new block.
2. In its turn, a store tells Redis which blocks it has, and casts a **ballot** on the block that the keeper says
   it will move the tip to next.
3. When nobody keeps, a store takes the keeping, if the rules would not make it give the keeping up at once, and if
   it is not below what the last keeper had reached.
4. The keeper's hold on the keeping, its **tenure**, lasts ten seconds, and the keeper renews it at each turn.
   Every write of the keeper checks, in the same step, that the tenure is still its own.
5. The keeper steps down when the other stores' ballots show that its node is on a losing branch, or has fallen
   behind them all.

The production code is a small machine of steps. A test program, the **checker**, runs that very code through every
possible order of the steps of the stores, in small examples, and checks that the rules hold in every state.

## Words used here

The words that every page shares (store, fleet, the pool, the tip, turn, decision) are in [README.md](README.md).

- **the keeping**: The job of the keeper: writing the pool and moving the tip.
- **step**: One thing a store does that Redis carries out alone and whole: a decision of
  `Haskoin.Store.Fleet.Pool.Decide`.
- **lease**: A store's claim, in Redis, that it is running (`fleet:lease`). It lasts ten seconds; each turn renews it.
- **live**: A store whose lease has not run out.
- **report**: What a store tells Redis at each turn: its recent blocks (`fleet:recent`) and its ballot.
- **recent blocks**: The newest blocks of a store's own chain, newest first, that it can still answer from.
- **next block**: The block that the keeper says it will move the tip to: its node's best block, with height and work
  (`fleet:next`).
- **vote**, **ballot**: A store's vote on the next block, with the block voted on and the height and work of its own
  newest block (`fleet:votes`). It counts for ten seconds.
- **close**: A store is close to a block when its newest block is fewer than two blocks below it
  ([one-fleet.md](one-fleet.md#close-to-the-keepers-block)).
- **tenure**: One store's hold on the keeping, from when it takes it to when it gives it up or loses it
  (`fleet:tenure`, `fleet:tenure-ends`).
- **fence**: The check, inside the step of each write of the keeper, that the tenure in Redis is still its own.
- **turn step**, **look**, **move**: The one step of a turn that reports, takes or renews the keeping, and votes; the
  reads before it (no writes); the keeper's step that moves the tip.
- **follower**: The thread of a store that imports its node's blocks into its database. It is **in sync** when its
  last walk ended at its node's best block.
- **hold its requests**: A store that lacks the tip's block makes each request wait until its follower has imported
  it.
- **unwell**: A store that fails the check `fleet` of `/health`: it is not close to the next block, or it is in
  conflict with it.
- **fit for turns**: A store whose own blocks are healthy enough for it to take turns at all.
- **change of keeper**: A new tenure. A store that takes the keeping again after losing it makes a change too.

### The words, one by one

A store's **lease** says "I am running". If the store dies, ten seconds later the other stores stop counting it.
Every store has a lease, and only one has the keeping: the lease says which stores count when the ballots are added
up, so that a dead store's old ballot does not keep a keeper in place or push it out.

The **tenure** is the keeping itself: the name of the store that keeps and a random word, kept in `fleet:tenure`,
with the time it runs out in `fleet:tenure-ends`. The random word makes each tenure different, even when the same
store takes the keeping a second time. The code calls the tenure the lease of the pool (`leaseTurn` of
`Haskoin.Store.Mirror.Run`).

The keeper's **next block** is its node's best block, said again at each turn (`nextValue` of
`Haskoin.Store.Fleet`). A store's **vote** on it is one of three:

- it **agrees**: the block is on the store's own chain;
- it is **behind**: its chain lacks the block and has less work, so its node will go over to the block as soon as
  it hears of it;
- it is **in conflict**: its chain lacks the block and has at least as much work, so its node follows another
  branch and will not go over by itself.

A store is **unwell** when the check `fleet` of `/health` fails for it (`ailment` of `Haskoin.Store.Fleet`). A load
balancer then sends its requests elsewhere. An unwell store still takes turns, reports and votes, so that the
fleet counts it.

**Fit for turns** is a different test, of the store's own blocks: it has heard its node's best block since it
started, and its blocks are within the lag allowed of that block (`memberWell`;
[concurrency.md](concurrency.md#the-members-own-state)). A store that is not fit takes no turn, so its lease runs
out. A second condition holds a store back once, after each start: its follower must first have been in sync with
its node (`noteSynced` of `Haskoin.Store.Fleet.Member`, `turn` of `Haskoin.Store.Fleet`). Until then the store
reports, votes and keeps nothing, and holds no lease. A store that starts again replays the blocks above what it
kept, and may be far below what it last reported; a lone store that took the keeping during the replay would move
the tip back to an old block. Without this test, a store that started far behind its node could take the keeping of an empty Redis and set
the tip at its old best block, and the next move would go over more blocks than a move can (fifty, `farthest`).

A store that lacks the tip's block **holds its requests** until its follower has imported the block, which is right
for a store one block short. A store that is unwell answers 503 at once.

## One store's turn

A store's turn has two or three steps, always in this order:

1. **The look.** The store asks its node for its best block, and reads its own recent blocks, its own newest block
   and the keeper's next block. It writes nothing.
2. **The turn step.** In one step of Redis, the store reports, takes, renews or gives up the keeping, and votes on
   the next block.
3. **The move**, for the keeper only. In one step, the keeper moves the tip to its own newest block, if its tenure
   is still its own. It takes this step only when its next block has at least the work of its newest block (rule 6).

Apart from its turns, the store's follower imports each block as soon as the store's node has it. In the code, a
turn is `memberTick` of `Haskoin.Store.Fleet.Member`, and the order of its steps is `nextStep` of
`Haskoin.Store.Fleet`.

### The life of a tenure

The keeping of the whole fleet is in one of two states: a tenure runs, or none does.

```mermaid
stateDiagram-v2
    direction LR
    [*] --> NoKeeper
    NoKeeper --> Kept: a turn step takes the keeping
    Kept --> Kept: the keeper's turn step renews it
    Kept --> NoKeeper: the keeper steps down, its store stops, or ten seconds pass without a renewal
```

Only a turn step takes or renews a tenure. A tenure ends in one of three ways:

- **The keeper steps down**, in its turn step, by the rules below.
- **Its store stops.** A store that stops gives its tenure up at once (`release`).
- **It runs out.** If the keeper dies, nobody renews its tenure. The fleet then goes without a keeper for ten
  seconds at most, plus one turn of another store.

A keeper whose store is not fit for turns takes no turns, so it does not renew its tenure. Its mirror, the part of
the keeper that writes the pool, must stop writing by the time the tenure runs out, since another store may keep by
then, and two keepers would write two mempools into one pool. So the mirror lets the keeping go by a timer of the
tenure's length, started at the keeper's last renewal (`Haskoin.Store.Mirror.Run`).

### A change of keeper, step by step

This figure shows why every write of the keeper carries the fence. Store A keeps, and hangs, for example in a long
pause of its garbage collector.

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

Without the fence, A would move the tip after B had taken over, and the fleet would have two writers: the tip could
jump back and forth between A's block and B's, and the pool would receive writes from two mempools, as in the
example of T and T'. With the fence, A's late write does nothing.

## The steps, and what each reads and writes

- **look**: code `memberTick` and the start of `memberTurn`, before its step; reads the node's best
  block; the store's recent blocks and newest block; `fleet:next`; writes nothing.
- **turn step**: code `turn` of `Decide`; reads `fleet:lease`, `fleet:votes`, `fleet:recent`, `fleet:tenure`,
  `fleet:tenure-ends`, `fleet:next`; writes the store's recent blocks, ballot and lease; the tenure; `fleet:next` if
  it keeps.
- **move**: code `advance` of `Decide`, fenced; reads `fleet:tenure`, `fleet:tip`, the keeper's lease and recent
  blocks, the pool's version; writes `fleet:tip`, with the published pool.
- **import**: code the follower; reads its node's blocks; writes the store's own database only.
- **release**: code `release` of `Decide`, when a store stops; reads `fleet:tenure`; writes the tenure, given up.
- **running out**: code the clock of Redis; writes nothing: a ballot, lease or tenure not renewed stops counting.

The turn step does all of its work in one step, so that the keeping is taken on the ballots as they are at that
moment, not as the look found them; a new keeper says its next block in the same step that gives it the keeping, so no
store sees the new keeper with the last keeper's block; and each ballot is cast on the next block of that moment. A
store that takes the keeping reads the last keeper's next block (rule 6), then clears what the last keeper said in
Redis: its next block and the status of its mirror.

## The rules

The rules are `stepsDown` of `Haskoin.Store.Fleet`, the same for the keeper and for a store that would take the
keeping, and `ailment` for health. What an unwell store says in `/health` is in
[one-fleet.md](one-fleet.md#health).

1. **One writer.** Every write of the keeper names its tenure. Redis carries the write out only if that tenure is
   still the one in `fleet:tenure`: this is the fence. The keeper moves the tip only to its own newest block, as
   its last report gave it, and only while its lease runs (Redis forgets the recent blocks of a store whose lease
   ran out only when another store reports, so without that check the move would depend on when the others report).

   *Why:* two writers would put two mempools into one pool.

2. **Close is one figure.** A store that is not close to the next block (fewer than two blocks below it,
   [one-fleet.md](one-fleet.md#close-to-the-keepers-block)) is unwell. So is a store in conflict with it.

   *Why:* a store one block below the next block lacks at most one block, which its own follower brings in a
   moment, so it holds its requests. A store two blocks below is catching up, and is better unwell at once, so that
   its requests go elsewhere ("Why two blocks", below).

3. **Outnumbered.** The keeper steps down when more live stores are in conflict with its next block than agree
   with it. The keeper counts as one that agrees, so a tie keeps it. A store that is only behind counts for
   neither side.

   *Why:* with three stores, if A keeps and its node stays on a branch that the nodes of B and C left for a
   heavier one, B and C are in conflict with A's block: two against one. Without this rule, A would keep for ever
   and B and C would stay unwell. A store that is only behind goes over to the keeper's branch as soon as its node
   hears of it, so counting it would outvote a keeper whose node took a reorganisation first.

4. **Outpaced.** The keeper steps down when every other live store is two blocks or more past its next block, with
   at least as much work. A fleet of one is never outpaced.

   *Why:* if the keeper's node is stuck at block 100 while every other node is at 102, the tip would stay at 100
   for as long as the keeper keeps.

5. **Take only what you would keep.** When no tenure runs, a store takes the keeping only if rules 3 and 4 would not
   make it step down at once.

   *Why:* otherwise a store on a losing branch takes the keeping, steps down at its next turn, takes it again, and
   so on.

6. **Take only from where the fleet had got to.** When no tenure runs, a store takes the keeping only if its newest
   block has at least the work of the last keeper's next block (`fleet:next`, which stays: rule 9), and its node's
   best block at least the work of its newest block (`mayTakeAfter` of `Haskoin.Store.Fleet`). A tie passes. With no
   next block in Redis, only the second half asks something. The keeper has its part: while its node is behind the
   store itself, it leaves the next block that it said before, and it moves the tip only to a block of no more work
   than its next block. So the next block never has less work than the tip.

   *Why:* a store that loses power may come back many blocks below what it had, and its node may have lost its newest
   blocks too. Alone, the store agrees with its node, is in sync with it, and has nobody to outnumber it. Without
   this rule it would take the keeping, move the tip back, and empty the shared pool, for blocks that its node has
   again a moment later. The rule compares work and not blocks, so a last block that was abandoned for good does not
   stand in the way: the branch that won has at least its work.

7. **Votes not yet cast are read.** A ballot may have been cast on another block than the one the rules are
   judging, such as the last keeper's next block. The rules then work out the vote that the store would cast on the
   block in question, from its recent blocks and its newest block.

   *Why:* during a reorganisation, the ballots in Redis are on the old keeper's block. Without this reading, a
   store would take the keeping on them and give it up as soon as the stores voted on its own block, and the keeping
   would go round the fleet while the nodes disagree.

8. **The keeper agrees with its own block.** The keeper's own ballot is always "agrees", whatever its store has
   imported.

   *Why:* during a reorganisation, the keeper's node switches to the new branch at once, and its database follows
   a moment later, so an ordinary vote would say "behind" or "in conflict". The keeper would vote against its own
   next block and make itself unwell, and a fleet of one would have nobody to answer requests until the store had
   imported the new blocks. The rule ends with the keeping: a keeper that gives it up casts an ordinary ballot in
   the same step, so if its node left its own next block for another branch, the store is unwell and sends its
   requests elsewhere.

9. **The last next block stays.** When the keeper gives the keeping up, its next block stays in Redis until
   another store takes the keeping.

   *Why:* the stores go on voting on that block while nobody keeps, so a store on another branch stays in
   conflict, and unwell, and answers 503 at once. A store with no vote cannot be in conflict, would look well, and
   its clients' requests would wait for a block that its node will never take.

### Why two blocks

Rules 2 and 4 use one figure, two blocks (`closeBlocks`), on every network. It is a fact of the protocol, not a
span of time. The tip is the keeper's newest block, and never above its next block. So a store one block below the
next block lacks one block at most, which its own import brings in a moment. A store two blocks below it lacks the
tip's block and more: better unwell at once, its requests sent elsewhere, than well and holding them while it
catches up. A change of keeper is cheap: the pool is not emptied, requests go on being answered, and the new keeper
only reads its node's mempool and writes the difference into the pool
([mempool-mirror.md](mempool-mirror.md#the-stores-pool-as-the-machine-sees-it)).

- **A burst.** A node can hear two blocks a few seconds late. Its store is unwell for those seconds, which costs a
  load balancer a probe. If it is the keeper's node, and every other store has both blocks, the keeper steps down
  and another store takes the keeping: one change of keeper, which is rare.
- **A store whose node is stuck** is unwell once the chain is two blocks above it. A keeper whose node is stuck
  steps down once every other store is two blocks past it. Until then, the stuck store holds its requests
  ([one-fleet.md](one-fleet.md#at-each-block)), and the other stores answer at the new tip.

### What the rules mean for a fleet

- **The other stores' nodes decide what is valid.** Say the keeper's node rightly refuses a heavier chain that
  every other node took. The keeper steps down anyway (rule 4). The store leaves validity to its node, and a fleet
  follows what all its other nodes follow.
- **A fleet without a keeper** goes on answering from the last tip, and the last keeper's next block stays too
  (rule 9). The stores on its branch answer. A store in conflict with that block, or two blocks below it, stays
  unwell and answers 503 at once. The tip does not move, and the pool takes nothing new and lets nothing go.
- **A fleet split three ways** (say two stores on block X, two on Y and one on Z, of the same work) has no keeper,
  since each branch is outnumbered by the other two. It answers from the last tip until the next block brings the
  nodes onto one branch. No tie-break is built.
- **A fleet that waits for a block.** After a loss of power, or when the last keeper is gone and no other node has its
  next block yet, no store may take the keeping (rule 6). The stores that have the tip's block go on answering at it;
  the others hold their requests or answer 503. It ends by itself when a node of the fleet hears a block with the
  work of the last keeper's next block: that block, or another branch as heavy. The log says so once (*No store keeps
  the pool, and this one does not take the keeping*).
- **The one wait without an end** is for a block that no node will ever have again: a regtest chain wiped while Redis
  was kept, or `invalidateblock` on the node of a lone store that is down. Delete the key `fleet:next` (after the
  store's prefix) in Redis: a store then takes the keeping, and the tip goes back.
- **A reorganisation while a lone store was down** passes the rule. The store may have no way from the old tip to its
  own block then, and the pool is emptied and fills again from the node.
- **What Redis cannot know.** A store that takes the keeping before store C has reported its node's new block may
  have to step down once C's report lands. Each store reports as soon as its node gives it a new best block, so the
  moment is short.
- **The one event of a change of keeper** is a new tenure. The step that takes it says so (`hold` gives
  `TakenAnew`), and `keepingBegins` of `Haskoin.Store.Fleet.Member` runs once for it. Its mirror starts from its
  node, and repairs the pool that the last keeper left ([mempool-mirror.md](mempool-mirror.md#who-mirrors)).

## What was checked, and how far

`Haskoin.Store.Fleet.KeepingSpec` is the checker: a model checker, a program that tries every possible order of
events in a small example, rather than a few orders chosen at random. It runs in the test suite
(`haskell-dev test`).

It runs the stores' own code. Every step that writes Redis is the very decision that a store runs (`turn`, `advance`
of `Haskoin.Store.Fleet.Pool.Decide`), run against a model of Redis in Haskell (`Haskoin.Store.Fleet.Atomic`). Every
choice that a store makes between its steps is the store's own function (`ailment`, `nextStep`). What the checker adds
is the **world**: the blocks, the stores, what each store's node has, and the events still to come (a node hears a
block or loses its newest ones; a store stops, starts, or loses power and its newest blocks; Redis loses its data).
From the first state of a world it follows every order of the stores' steps, their followers' imports, the events, and
a ballot, a lease or a tenure running out between any two steps.

The worlds have fleets of one, two and three stores; one or two blocks on one chain or on two branches of more work or
of the same work; a store that stops and starts again, or stops for good; a Redis that loses its data; stores and
nodes that lose their newest blocks, one store or two, and nodes that then hear the same blocks again or another
branch of as much work or more; and recent blocks reported deeper than any chain of these worlds. The worlds of two
stores that lose blocks start with a keeper and an agreed tip. Each world is a group of its own (`slow-specs`). A
second test draws 300 random runs of two to four stores on five blocks of two branches, and checks that a store that
breaks the rule of health is mended within three rounds of turns.

The properties, each checked in every state, or of every run:

- **(a) Safety: one writer.** Only the keeper changes the next block or the tip: a step that changes either is a
  step of the store whose tenure is in Redis just after the step, and, for a move, just before it too. That a
  store answers only from a block that it has is by the code: a request at a tip that its store lacks waits
  (`memberAwaitTip`).
- **(b) No deadlock, and (d) liveness.** Every fair run without events (one in which every running store goes on
  taking its steps) ends in states where a store keeps, has said its node's block, has imported it and has moved
  the tip to it, or where no store may keep: each one outnumbered or outpaced, or with a node that has less work than
  the last keeper's next block or than its own store. So a stuck keeper, or one on a losing branch, is replaced, and
  a fleet that waits under rule 6 has a keeper once a node hears enough work. A keeper whose node is behind its store
  waits too.
- **(c) No livelock.** No fair cycle of steps changes the keeping.
- **(e) Health.** A store that is well has the tip's block, or is about to get it, except when its node is one
  block below the next block or the tip, with less work: such a store holds its requests until its node hears the
  block. No fair run stays among states that break this for ever.
- **The changes of keeper**: each world bounds the most that a fair run without events can make (one, or two for
  a burst of two blocks and for two of three nodes going over to a heavier branch). The first election counts as
  one.
- **(f) No race.** See "Races" below.
- **(g) The fleet only moves forward.** After every step the pair of the count of moves of the tip (`fleet:moves`)
  and the published version of the pool (`pool:published`) is the same or higher. That a request is answered from
  the state of Redis after it began is by the code, and tested ([one-fleet.md](one-fleet.md), "The fleet only moves
  forward"). A loss of Redis's data is left out.
- **(h) The tip does not lose work.** No move takes the tip to a block of less work, and in every state the next block
  has at least the work of the tip. The worlds have no node that takes a block back from its running store, as
  `invalidateblock` does: a keeper follows such a node down.

The worlds with a reorganisation also check that the keeper moves the tip only to a block that is still on its main
chain (`Unsettled` of `moveTip`).

What each rule is for in the checker: without rule 1, an old keeper writes the tip under a tenure that is not its own
(a); without rule 2, a store whose node has neither block of a burst stays well and holds its requests for a block
that never comes (e); without rule 3 or 4, a stuck or outnumbered keeper keeps for ever (d); without rule 5, a store
takes the keeping and steps down again and again (c); without rule 6, a store that lost its newest blocks moves the
tip back (h). Rules 7, 8 and 9 stay by the code, and their reasons above: the checker asks no store to be well while
nobody keeps. Two details inside rule 3 are checked too: without the tie that keeps the keeper, a world where each
node goes over in turn changes the keeping twice, and without leaving a store that is only behind out of the count,
two of three on the new branch change it three times.

## Races

A race is a pair of steps whose order matters. "Checked" means that the checker goes through both orders; "by the
code" means an argument that it does not make.

1. **Another store's turn step comes between this store's look and its turn step.** The turn step reads the next
   block again, inside its own step, and votes on the block of that moment: with what the look found if it is the
   same block, and from the store's recent blocks (rule 7) if not. The ballots and the tenure are read in the step
   too. Checked, in a simpler form: the checker runs the look and the turn step as one move.
2. **The store's node moves, or its follower imports, between its look and its turn step.** The turn step uses the
   look's values and reads neither again, so this is the same as a node that moves just after the turn step.
   Checked.
3. **Two turn steps at once.** Each is one step, so one comes first, and the second reads the tenure that the first
   wrote. Checked.
4. **A turn step takes the keeping, and the old keeper moves.** The move checks the tenure inside its own step (the
   fence). Checked: (a).
5. **The keeper moves, and its lease runs out.** The move reads the keeper's lease and newest block inside its own
   step (`keeperBlock`), and moves nothing if the lease ran out. Checked.
6. **The keeper's tenure runs out, and then it takes its turn step.** It takes a new tenure, if it may, as any
   store would: a change of keeper to the same store. Checked.
7. **The keeper writes the pool, and the keeper changes.** The writes of the pool are not steps of this machine.
   Each batch is a transaction of Redis that watches `fleet:tenure` and the pool's counter of versions
   (`Haskoin.Store.Fleet.Pool.Write`). An old keeper may have written ahead of the published version and never
   published it; the next keeper takes that back before it writes (`discardAhead`, under its own tenure), so
   readers never see it. The checker does not model the pool's versions; the property "a change of keeper with
   writes ahead" of `Haskoin.Store.Fleet.RedisSpec` checks it against a real Valkey.
