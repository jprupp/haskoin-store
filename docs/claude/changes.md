# Changes: what goes with them

Read this before changing code, configuration or tests.

- The gate between releases is `haskell-dev test` plus `haskell-dev docs`; benchmarks run with `stack bench`.
- Tests reach the programs of `Integration.Programs`, which testbed finds or gets, through Unix sockets.
- A node that a test starts never listens for peers nor maps a port, and runs with `-checkmempool=0
  -checkblockindex=0`.
- A new call of the node's RPC is a typed method, added to `followMethods` and to the README's whitelist.
- A change of what the import writes (`Haskoin.Store.Database.Logic`) is a change of the bootstrap too: run
  `haskell-dev test Bootstrap`.
- The web server's routes are the endpoint values of haskoin-client: a path, parameter or answer changes there.
- Every protocol that runs at once is a pure machine or one decision, described in `docs/concurrency.md`.
- A change of configuration keeps the tables of `README.md` in step with `app/Main.hs`.
