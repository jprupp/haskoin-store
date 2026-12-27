# Instructions for Claude

Long procedures, reference and history are in `docs/claude/`; the
"Reference" list at the end says when to read each file. What is here
applies to every session.

## Build and test

- Build: `haskell-dev build`. All tests: `haskell-dev test`. One spec:
  `haskell-dev test Fleet.Redis` (a word of the module name). Documentation:
  `haskell-dev docs`.
- `haskell-dev` is a script of [jprupp/tools](https://github.com/jprupp/tools),
  not a file of this repository; it must be on the `PATH`. A change to the
  script is a change to jprupp/tools.
- Between releases nothing of Stack runs: the gate is one `haskell-dev test`
  pass plus `haskell-dev docs` (the Nix build's check phase runs the suite
  too, in one process; not part of the gate). `stack build`, `stack test`, `stack haddock`
  and `stack bench` are the release build; do not mix them with
  `haskell-dev` in one session.
- `haskell-dev` builds without optimisation: never time the store with it;
  benchmarks run with `stack bench`.
- A property runs 10 cases. Put the edges (boundaries, each branch,
  overflow) in an enumeration or example beside the property.
- Tests on events only (JP): a verdict comes from events or counts (a
  message, an STM variable, a thread's status), never from elapsed time.
  Where no event can be hooked, poll with randomised exponential backoff
  of tens to hundreds of ms (`pollWithin`, `holdsWithin`). A timeout is
  only a hang backstop whose expiry fails. A test that cannot be written
  so is deleted.
- Tests name no address or port of the machine and use no program of the
  machine: nodes, Valkey and the rest run in containers of testbed,
  reached through Unix sockets. A real node is tested against, not a mock.
- A node that a test starts never listens for peers nor maps a port, and
  runs with `-checkmempool=0 -checkblockindex=0`.
- A new call of the node's RPC: a typed method, added to `followMethods`
  and to the README's whitelist.
- A change of what the import writes (`Haskoin.Store.Database.Logic`) is a change of
  the bootstrap too: run `haskell-dev test Bootstrap`.
- The web server's routes are the endpoint values of haskoin-client; a path,
  parameter or answer changes there, never here.
- The rest (timings, Podman and CI traps, pod and NixOS tests, mirror
  tests, headers of `cbits/`, Haddock traps): `docs/claude/build-and-test.md`.

## Design rules

- The node is the judge. Never turn away a mempool transaction that the
  store's own node accepted.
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

## The files of a node

`Haskoin.Store.NodeFiles` reads the node's block and undo files and checks
no rule of the chain: the node is the judge. No running module writes a
`blk`, `rev` or `xor.dat` file; tests write files of a made-up chain with
`Integration.BlockWriter`. The database holds no transaction, so import
with `importWritten` or `mine` of `Histories`. Details and test recipes:
`docs/claude/node-files.md`.

## Concurrency

Every protocol that runs at once is a pure machine, a decision of
`Haskoin.Store.Fleet.Atomic` or a Lua script that decides it in one call.
Change shared state only from its owner, or in one STM transaction. A change
to a protocol updates `docs/concurrency.md` and adds the property that keeps
the machine to its spec. A failure of the shared mempool seen on a server is
reproduced in the model or in `Haskoin.Store.MempoolSpec`, never by trying a
build there. Keys, decisions, Lua and member tests:
`docs/claude/concurrency-rules.md`.

## The nodes at a release

"Always pin the latest node version whenever we release haskoin-store."
(the owner, 2026-12-07). Steps: `docs/claude/release-and-style.md`.

## Database migrations

A change of `storeVersion` ships no migration for now: a first build is quick
enough to take its place (the owner, 2026-12-26). That may change years from
now. Details: `docs/claude/release-and-style.md`.

## Documentation

- A change is not finished until its documentation is, in the same commit:
  `README.md`, `CHANGELOG.md`, Haddock, the tables in step with
  `app/Main.hs`. Say so when none is needed, with the reason. Endpoints and
  data types live in haskoin-client: change them there, push, update the pin
  of `stack.yaml`.
- Document the current design only: what problem each piece solves and why
  it is designed so. No history, measurement, date or rejected alternative;
  they go in the commit message. Write for speaking speed, with the rules
  and the four words of `docs/README.md`. A new page goes in its table.
- Every line of code and of configuration is shorter than 120 columns (forms
  and exceptions: `docs/claude/release-and-style.md`).
- Multi-line scripts go in their own files, not in a workflow's `run:`
  block.
- Check with `haskell-dev docs`: no warnings about broken markup, nothing
  added to the comment check's report. Long lines:
  `git ls-files '*.hs' '*.yaml' '*.md' | xargs grep -n '.\{120,\}'`.

## Reference

- `docs/claude/build-and-test.md`: timings, test rules, Podman/CI traps,
  pod, NixOS and mirror tests. Read when running or writing tests.
- `docs/claude/node-files.md`: node-file readers, the watch, test data.
  Read when touching `NodeFiles` or its tests.
- `docs/claude/concurrency-rules.md`: the rules of the fleet's protocols,
  Redis keys, decisions, member tests, the path into the shared mempool.
  Read when touching `Fleet.*`.
- `docs/claude/release-and-style.md`: node pinning, migrations, what to
  update with a change, writing style, long-string forms, embedded scripts,
  documentation checks. Read before a release or when writing documentation.
