# Concurrency rules: details

Moved from CLAUDE.md. Read it when you change a protocol that runs at once, the shared mempool or the xpub cache. `docs/concurrency.md` is the main text.

Every protocol that runs at once, in a store or across a fleet, is a pure
machine, a decision of `Haskoin.Store.Fleet.Atomic` or a Lua script that
decides it in one call, and `docs/concurrency.md` says which, who owns
each piece of shared state, and why no interleaving breaks it. A change to one of them updates that
document, and adds the property that the change keeps to the machine's
spec. Change shared state only from its owner, or in one STM transaction
that reads what the decision depends on.

What a write to Redis does to one cell is said once, in
`Haskoin.Store.Fleet.Atomic.Cells`, for the model of Redis and for what a
decision sees of its own writes. Its properties are in
`Haskoin.Store.Fleet.Atomic.CellsSpec` (`haskell-dev test Cells`): a
change to it, or a new kind of write, is not done until they pass. Its bytes are a type of any kind:
Liquid Haskell does not load `ByteString` here.

The shared mempool in Redis is written only by the keeper's batches of
`Haskoin.Store.Fleet.Pool.Write`: read, planned in Haskell, and written
in one `MULTI` that Redis carries out only if the keeper's tenure and the
counter of versions (`pool:ver`) are unchanged. Its keys are named in
`Haskoin.Store.Fleet.Pool.Layout`, and nothing of it is deleted between
two blocks. The move of the tip, which publishes what was written ahead,
is a decision of `Haskoin.Store.Fleet.Pool.Decide`, and the cache of
extended public keys is changed only by the decisions of
`Haskoin.Store.Fleet.XPub.Decide`: Haskell that asks Redis
questions and lists writes, which `lua/atomic.lua` carries out only if
every answer is still the same. Do not write a rule of the fleet in Lua: a script that
fails after its first write leaves Redis half changed. A decision imports
`Haskoin.Store.Fleet.Atomic.Keys`, where a key has its kind in its type
and a write of another kind does not compile, and never the writes of
`Haskoin.Store.Fleet.Atomic`; a new key is named, with its kind, in the
record of keys of its module. A key under `fx:` is named with its
area (`inArea`, `cacheArea`): `wipe` deletes
the index that `atomic.lua` keeps of an area, never a walk of the keyspace
(`docs/concurrency.md`, "The index of an area"). A new kind of write is put
in `indexing` of `Haskoin.Store.Fleet.Atomic.Redis`. The pool's keys are in
no area, and `pool:ver` is never set back: `pool:epoch` tells a pool from
the one that a Redis that lost its data starts again.

A decision is carried out only if nothing that it read has changed, which
makes it right and does not make it happen: one that reads much loses
every race to those that read little. The move of the tip has the floor
for that (`docs/concurrency.md`, "The floor"). A new decision that writes
to the pool or to the cache gives way to it (`floorHeld`). A decision that
reads much needs a turn of its own. Test a decision at the size and under
the traffic of a full block: `crowded` in `Haskoin.Store.Fleet.DecideSpec`
and `unceasing` in `Haskoin.Store.MempoolSpec` are the examples. A test
that lets the node go quiet before it looks does not see a store that
cannot keep up. Test it too at the time that it takes on a slow machine,
with leases of ten seconds as stores have them: `longMove` carries a move
out twelve seconds after it was decided. A test whose move takes under a
second sees no limit of ten.

The scan of an xpub's entry runs only in `xpub.lua` (modes `bals` and
`page`); `window` of `XPubSpec` is the old Haskell scan, kept as the
oracle of `XPubPageSpec`. Random entries there are nearly all misses
unless the gap is 2 or more and the used addresses are dense, as its
generator makes them; its `edgeCases` must give each answer (a miss, short
or not, with and without transactions), which the test checks.

A test of what a member does as its store starts behind its node: a
regtest store catches up 60 blocks in less than a lease, so the warnings
of `TooFar` and `LeaseOver` that a slow catch-up gives do not show there.
Read the member's `turns` before the store's height at each look, as
`farBehind` of `Haskoin.Store.MempoolSpec` does: a turn taken behind is
then caught.

## The path into the shared mempool

The path from a node's mempool to the pool is the mirror
(`docs/mempool-mirror.md`, `scripts/check-mirror.sh`). Do not fix a
failure of it seen on a server by trying a build there. Reproduce it in
the model or in `Haskoin.Store.MempoolSpec` first.
