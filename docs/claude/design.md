# Design: what is settled

Read this before a change of design.

- The node is the judge: a mempool transaction that the store's own node
  accepted is never turned away.
- The store never starts a node, Valkey or a container of its own.
- Redis is required. The mempool lives only there, written only by the
  keeper; a fleet of one store works the same way.
- What a request reads (chain, mempool, cached xpubs) is an immutable view,
  named by its version and written once. Dropping it is fine; replacing it
  under a reader is not. The state of a fleet only moves forward.
- No defence against broken disks or a corrupt database, and no check of
  mined blocks. The exception is a checksum of a file that never changes,
  read on merges and by a command only.
- Keep old parameters and the Blockchain.info endpoints as clients know them.
  What is new and unused may still change.
- The wallet-wide `n_tx` of the Blockchain.info endpoints counts the
  transactions of the answer. Never read a whole history for a count.
- A new health condition is a check or a `data` field of `/health`
  (`docs/monitoring.md`), never a new field at the root. Yes or no is a
  boolean, named by one word.
- A change of `storeVersion` ships no migration for now: a first build is quick enough to take its place
  ([release-and-style.md](release-and-style.md)).
