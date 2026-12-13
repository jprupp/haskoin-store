# The documents of haskoin-store

These pages say how the store works inside, and why. They describe the
code; they are not part of the package. The [README](../README.md) is
for running and using the store, and [installing.md](installing.md) for
installing it.

Each page starts with the problem it solves, in a few sentences, and
with the words it uses. Read as far as you need.

## Where to start

Read [architecture.md](architecture.md) first: the parts of a store,
where each piece of data lives, with figures of every key of the
database, and how a store starts, reorganises and bootstraps. Then, as
far as you need:

1. [node.md](node.md): how a store follows its node, which judges every
   block and transaction for it.
2. [one-fleet.md](one-fleet.md): what the store is built around, in five
   rules.
3. [fleet-mempool.md](fleet-mempool.md): the shared mempool, all of it,
   and what happens when a block arrives.

## Every page

| Page | The question it answers |
| --- | --- |
| [installing.md](installing.md) | How do I install a store with one command, what does the script do and ask, and how do I install by hand, from a pod package, on NixOS, from a checkout or on the host? |
| [pod.md](pod.md) | How do I run, watch and adjust the Podman pod of a network: its ports, logs, a Redis of my own, a Unix socket, its node's settings, where the data is? |
| [configuration.md](configuration.md) | Which options and environment variables does a store take, and which values are fixed? |
| [api.md](api.md) | How is the HTTP API served (HTTP, HTTPS, Unix sockets), where is its reference, and how are CashTokens answered? |
| [monitoring.md](monitoring.md) | What does `/health` say, check by check, and what do the metrics, `/dbstats`, the memory and the logs tell an operator? |
| [development.md](development.md) | How do I build, test and change the store, and where do I look for a leak? |
| [architecture.md](architecture.md) | What are the parts of a store, how does data flow between them, and how is every key of the database laid out? |
| [one-fleet.md](one-fleet.md) | Why does every store need Redis, and what do the stores of a fleet share? |
| [fleet.md](fleet.md) | How do I install several stores of one network on Ubuntu 26.04, each with its own node or sharing one, so that they answer as one service? |
| [keeper.md](keeper.md) | How do the stores of a fleet choose the one that writes the pool, step by step? |
| [fleet-mempool.md](fleet-mempool.md) | How does a transaction get into the shared mempool, stay there, and leave? |
| [mempool-mirror.md](mempool-mirror.md) | How does the keeper keep the pool equal to its node's mempool, with the double-spend proofs, after a crash of the node. (`scripts/check-mirror.sh`) |
| [node.md](node.md) | How does a store follow my own node, through its RPC and its ZeroMQ socket, and when does it ask the node? |
| [concurrency.md](concurrency.md) | What runs at the same time, who may change what, and why does nothing break? |
| [coverage.md](coverage.md) | What must never happen in each part of the store, and is it held by a type, by a property, or neither? (`scripts/coverage.sh`) |
| [xpub-indexing.md](xpub-indexing.md) | How are the questions about an extended public key answered fast? |
| [block-import.md](block-import.md) | How is a block written to the database, and what does it cost? |
| [block-files.md](block-files.md) | How does the store read its blocks in the node's block files, why does it never write one, and what does the database say of them? |
| [shared-files.md](shared-files.md) | How does a store find the block files of its node, on the node's machine, when does it refuse to start, and why can a crash of the node not make it read the wrong bytes? |
| [bootstrap.md](bootstrap.md) | How does a new store get the whole chain from its node quickly, how does it know that it is right, and what does it need? |
| [publishing.md](publishing.md) | What does `POST /transactions` do with a transaction? |
| [containers.md](containers.md) | How are the images of the node, of Valkey and of the store in `containers/` pinned and built, how is the Podman pod of `containers/pod/` made and why, and which Redis does a store use? |
| [nixos.md](nixos.md) | How do the store, its node and Valkey run on NixOS from a module of the flake, and on another Linux with Nix from `nix/services`? The pod there, as an option (`scripts/release-tests nixos-native`, `nixos-pod`) |
| [nix.md](nix.md) | How does the flake build the store, both nodes and Valkey, the static store and the test suite, for developers? (`scripts/check-nix-pins`) |
| [packaging.md](packaging.md) | How are the packages of Debian, Ubuntu and Fedora built, signed and published, what is in them, which rules of each system they follow, and how they are tried? (`packaging/`) |
| [testing.md](testing.md) | Which tests are there, from one spec to the virtual machines of a release, what does each prove, and how long does it take cold and warm? (`haskell-dev test`, `scripts/release-tests`) |
| [congestion-control.md](congestion-control.md) | How many heavy requests does a store answer at once? |
| [cashtokens.md](cashtokens.md) | How does the store read, index and serve the tokens of Bitcoin Cash? |
| [block-gaps.md](block-gaps.md) | How long may a node go without a block before it is stuck, for ten-minute and one-minute blocks, and how were the limits of `/health` worked out from real block times? (`scripts/block-gaps/`) |
| [hsq.md](hsq.md) | How do I ask a store something from the command line? |
| [grafana.md](grafana.md) | How do I see a store's metrics on a dashboard? |

## One home for each mechanism

Each mechanism is explained in full on one page, its home. Another page
that needs it says what it needs in a sentence or two, and links to the
section of the home.

| Mechanism | Its home |
| --- | --- |
| The parts of a store, how data flows, every key of the database, the start, a reorganisation | [architecture.md](architecture.md) |
| What the stores of a fleet share, the fleet tip, one state for a request, "the fleet only moves forward" | [one-fleet.md](one-fleet.md) |
| The keeper: its lease, its tenure, its election, a store's turn | [keeper.md](keeper.md) |
| The pool in Redis: its versions, the put, what a move of the tip does to it, filling it again, reading it | [fleet-mempool.md](fleet-mempool.md) |
| The mirror of the node's mempool, its guarantees M1 to M6, the double-spend proofs | [mempool-mirror.md](mempool-mirror.md) |
| Following the node: its RPC, its ZeroMQ messages, the walk of its chain, what stops the store | [node.md](node.md) |
| Decisions in one step, who may change what at the same time | [concurrency.md](concurrency.md) |
| Reading blocks in the node's files, their places in the database, a database of another version | [block-files.md](block-files.md) |
| Finding the node's files, their permissions, which undo record, what a crash of the node does | [shared-files.md](shared-files.md) |
| Building an empty database from the node's files | [bootstrap.md](bootstrap.md) |
| Importing a block | [block-import.md](block-import.md) |
| The cache of xpubs: the balances kept in Redis, and what it costs | [xpub-indexing.md](xpub-indexing.md) |
| How many heavy requests are answered at once | [congestion-control.md](congestion-control.md) |
| The limit of the age of the best block, from the real gaps between blocks | [block-gaps.md](block-gaps.md) |
| The images of the nodes, of Valkey and of the store, the pod that runs them, and which Redis | [containers.md](containers.md) |
| Installing: the script `install.sh`, its ways and options, each way by hand, upgrading and removing | [installing.md](installing.md) |
| The packages of Debian, Ubuntu and Fedora, their repositories and their key | [packaging.md](packaging.md) |
| The packages of Nix, the static build, `nix run .#test`, the pins of Nix and Stack | [nix.md](nix.md) |
| The NixOS modules, `nix/services`, `install --host-nix`, `default.nix` | [nixos.md](nixos.md) |
| Every way the repository is tested, the gate, CI, the tests before a release | [testing.md](testing.md) |
| Running and adjusting a pod | [pod.md](pod.md) |
| Options and environment variables | [configuration.md](configuration.md) |
| How the API is served, the endpoints in full | [api.md](api.md) |
| The checks of `/health`, metrics, `/dbstats`, memory, logs | [monitoring.md](monitoring.md) |
| Troubleshooting an install | [installing.md](installing.md#troubleshooting) |

## Notes for Claude

`docs/claude/` holds the procedures and reference that `CLAUDE.md` sends
Claude to when a task needs them; they are written for Claude, not as
pages of this set: [build-and-test.md](claude/build-and-test.md),
[concurrency-rules.md](claude/concurrency-rules.md),
[node-files.md](claude/node-files.md) and
[release-and-style.md](claude/release-and-style.md).

## Words used on every page

A page lists the words of its own subject. These are the ones they share.

| Word | What it means here |
| --- | --- |
| **store** | One running `haskoin-store`: a database, a web server, and the link to its node. |
| **node** | The full node that a store follows, through its RPC and its ZeroMQ messages: Bitcoin Core or Bitcoin Cash Node. It judges every block and transaction; the store judges nothing. |
| **keeper** | The one store of a fleet that writes the pool and moves the tip, and keeps the pool equal to its node's mempool ([keeper.md](keeper.md)). |
| **the keeping** | The keeper's job. A store's hold on it, from when it takes it to when it gives it up or loses it, is its **tenure**, kept in Redis. |
| **fleet** | The stores that share one Redis. A store alone is a fleet of one. |
| **the chain** | The blocks of the node's best chain, in a store's own database (RocksDB), with the blocks themselves in the node's block files, which the store reads and never writes. Nothing else is in them. |
| **mempool** | The transactions that no block has confirmed yet. Each node has one. |
| **the pool** | The mempool of a fleet: one, in Redis, shared by its stores. |
| **the tip** | The block that requests are answered from: the keeper's newest block. It is kept in Redis, so every store of a fleet answers from the same block. It is also called the fleet tip. |
| **move of the tip** | The keeper's step that sets the tip to a newer block, and takes out of the pool, in the same step, what that block confirmed or made invalid ([fleet-mempool.md](fleet-mempool.md#when-the-tip-moves)). |
| **version of the pool** | A number that each write of the pool raises. A request reads the pool at one version, so it never sees half a write ([fleet-mempool.md](fleet-mempool.md#reading)). |
| **mirror** | The part of the keeper that keeps the pool equal to its node's mempool ([mempool-mirror.md](mempool-mirror.md)). |
| **reorganisation** | The node replaces its newest blocks with another branch that has more work: the store takes back the blocks the node left and imports the new ones. |
| **work** | The amount of computing that a chain of blocks proves, as the node counts it (`chainwork`). The chain of the most work is the best chain. |
| **view** | A store's database as it was at one block. A request reads the view at the tip, and lays the pool on top. |
| **xpub** | An extended public key: one key from which a wallet derives all its addresses. |
| **the cache** | The answers about xpubs that the fleet keeps in Redis. Each cached xpub has an **entry**. |
| **decision** | One change to what Redis holds, worked out in Haskell and then applied in one step, only if nothing it depended on has changed meanwhile. |
| **script** | A small Lua program that Redis runs in one go, without doing anything else meanwhile. |
| **turn** | One round of a store's upkeep, every two seconds and at each new block: it reports its newest blocks, takes or renews the keeping, moves the tip if it keeps and it should, and cleans up. |

## How sure we are

The pages use five words for how a claim is known, from strongest to
weakest. They are never mixed up.

| Word | What was done |
| --- | --- |
| **by construction** | The code cannot be written any other way: the types, or the one function that everything goes through, leave no other possibility. |
| **proved** | A tool checked it for every possible state and input. Nothing in the store is proved this way: what such a tool could prove is held by a type (by construction) or sampled by a property. |
| **checked** | A program went through every possible order of events in a small example. |
| **sampled** | Random cases were tried: ten at each run of the tests, unless the page says how many. The edges that so few would miss (empty, the largest, one past a limit, every order of a few events) are tried beside them, one by one: those are tested or checked. |
| **tested** | Particular cases were tried, often against a real node or a real Redis. |
