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
  pass plus `haskell-dev docs`. `stack build`, `stack test`, `stack haddock`
  and `stack bench` are the release build; do not mix them with
  `haskell-dev` in one session.
- `haskell-dev` builds without optimisation: never time the store with it;
  benchmarks run with `stack bench`.
- A property runs 10 cases. Put the edges (boundaries, each branch,
  overflow) in an enumeration or example beside the property.
- A test that waits for something waits for its sign (a message, an STM
  variable, `holdsWithin`), never a `threadDelay` that stands for an event.
- Tests name no address or port of the machine and use no program of the
  machine: nodes, Valkey and the rest run in containers of podman-test,
  reached through Unix sockets. A real node is tested against, not a mock.
- A node that a test starts never listens for peers nor maps a port, and
  runs with `-checkmempool=0 -checkblockindex=0`.
- A new call of the node's RPC: a typed method, added to `followMethods`
  and to the README's whitelist.
- A change of what the import writes (`Haskoin.Store.Logic`) is a change of
  the bootstrap too: run `haskell-dev test Bootstrap`.
- A read-only open of RocksDB must open every column family it lists.
- The web server's routes are the endpoint values of haskoin-core; a path,
  parameter or answer changes there, never here.
- The rest (timings, Podman and CI traps, pod and NixOS tests, mirror
  tests, headers of `cbits/`, Haddock traps): `docs/claude/build-and-test.md`.

## The files of a node

`Haskoin.Store.NodeFiles` reads the node's block and undo files and checks
no rule of the chain: the node is the judge. No running module writes a
`blk`, `rev` or `xor.dat` file; tests write files of a made-up chain with
`Integration.BlockWriter`. The database holds no transaction, so import
with `importWritten` or `mine` of `Histories`. Details and test recipes:
`docs/claude/node-files.md`.

## Concurrency

Every protocol that runs at once, in a store or across a fleet, is a pure
machine, a decision of `Haskoin.Store.Fleet.Atomic` or a Lua script that
decides it in one call; `docs/concurrency.md` says which, who owns each
piece of shared state, and why no interleaving breaks it. A change to one
of them updates that document and adds the property that keeps the machine
to its spec. Change shared state only from its owner, or in one STM
transaction that reads what the decision depends on.

- The effect of a write to Redis is said once, in
  `Haskoin.Store.Fleet.Atomic.Cells`; its properties (`haskell-dev test
  Cells`) must pass after any change to it.
- The shared mempool is written only by the keeper's batches
  (`Fleet.Pool.Write`). Do not write a rule of the fleet in Lua: a script
  that fails after its first write leaves Redis half changed.
- A decision imports `Fleet.Atomic.Keys`, never the writes of
  `Fleet.Atomic`. A new decision that writes to the pool is tested at the
  size and traffic of a full block and with leases of ten seconds.
- Key naming and the member tests: `docs/claude/concurrency-rules.md`.

## The path into the shared mempool

It is the mirror (`docs/mempool-mirror.md`, `scripts/check-mirror.sh`). Do
not fix a failure seen on a server by trying a build there. Reproduce it in
the model or in `Haskoin.Store.MempoolSpec` first.

## The nodes at a release

"Always pin the latest node version whenever we release haskoin-store."
(the owner, 2026-12-07). Before a release: find the newest stable Bitcoin
Core and Bitcoin Cash Node, pin them in haskoin-core's `nix/` files and pin
that commit of haskoin-core here (as `docs/containers.md` says), move every other mention of the version, and run
the whole suite. Steps: `docs/claude/release-and-style.md`.

## Database migrations

"In future versions of Store 3 I want migrations to be implemented. It's
just that no migration should happen from version 2 databases." (the
owner, 2026-12-08). A release after 3.0.0 that changes the layout
(`currentVersion`) comes with a migration from earlier Store 3 databases,
tests and documentation. No migration from Store 2 or older layouts, ever:
rebuild from the node's files.

## Keep the documentation up to date with every change

A change is not finished until its documentation is, in the same commit.
Check and update what the change touches: `README.md` (features, steps,
examples that still compile, configuration tables in step with
`app/Main.hs`), `CHANGELOG.md` (under the next version), the API reference
(generated from haskoin-core's `Haskoin.Store.Api`; change endpoints
there, push, then update the pin of `stack.yaml`), and Haddock in `src` and
`app` for every new declaration. If no update is needed, say so when you
report, with the reason. Data types, encodings, endpoints and the client
live in haskoin-core, another repository.

## How to write documentation here

Document the current design only: for each module and significant type or
function, what problem it solves and why it is designed so. Give no history,
measurement, date or rejected alternative; they go in the commit message.
Write for speaking speed: start with the problem in
everyday words, define each project word once and use it for one thing,
short sentences, numbered lists for order, tables for comparisons. Say how
a claim is known with the five words of `docs/README.md`. A new page goes in
the table of `docs/README.md`. Full rules: `docs/claude/release-and-style.md`.

## Line length

Every line of code (Haskell, tests, `package.yaml`, cabal, CI workflows,
scripts, code examples in documentation) is shorter than 120 columns. Break
long expressions, signatures and imports; split long strings and constants
(forms and exceptions: `docs/claude/release-and-style.md`).

## Embedded scripts

Multi-line scripts go in their own files (for example under `scripts/`),
not in a workflow's `run:` block. If one must stay embedded: one command per
line, clear indentation, comments, no long `&&`/`;` chains.

## Checks

Build the docs with `haskell-dev docs`: no warnings about broken markup, and
nothing added to what the comment check reports (a real problem is fixed
in the comment). List
lines of 120 columns or more with
`git ls-files '*.hs' '*.yaml' '*.cabal' '*.md' | xargs grep -n '.\{120,\}'`.

## Reference

- `docs/claude/build-and-test.md`: timings, test rules, Podman/CI traps,
  pod, NixOS and mirror tests. Read when running or writing tests.
- `docs/claude/node-files.md`: node-file readers, the watch, test data.
  Read when touching `NodeFiles` or its tests.
- `docs/claude/concurrency-rules.md`: Redis keys, decisions,
  member tests. Read when touching `Fleet.*`.
- `docs/claude/release-and-style.md`: node pinning, migrations, writing
  style, long-string forms, documentation checks. Read before a release or
  when writing documentation.
