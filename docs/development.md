# Developing haskoin-store

How to build the store, test a change, profile it, and send it in. What each
kind of test proves is in [testing.md](testing.md).

## In short

Between releases, one pass of `haskell-dev test` in the Nix development shell,
and `haskell-dev docs`, is the test of a change. Stack tests, and
the deep suite on real systems, are for the code freeze before a release.
`package.yaml` is the source of the package description; the `.cabal` file is
generated from it and not kept in git (run `hpack` once for `cabal` or an editor).

## Words used here

| Word | What it means here |
| --- | --- |
| **`haskell-dev`**, **`haskell-format`**, **`haskell-release`**, **`check-stack-paths`** | Scripts of [jprupp/tools](https://github.com/jprupp/tools), shared by the Haskell packages of this family. |
| **hpack** | The tool that writes `haskoin-store.cabal` from `package.yaml`. Git keeps no `.cabal` file: change `package.yaml`. |
| **hspec** | The test framework. The unit tests need no network; the integration tests run nodes and Valkey in Podman. |

## Set up

Clone [jprupp/haskoin](https://github.com/jprupp/haskoin) with its submodules: it has the `stack.yaml` and the Nix
flake that build every package of the project, and this repository in `repos/haskoin-store`, the folder to work in.

```sh
git clone --recurse-submodules https://github.com/jprupp/haskoin.git ~/Source/haskoin
git -C ~/Source/haskoin/repos/haskoin-store switch master
```

Clone the tools too and put the folder on your `PATH`, for example in
`~/.bashrc`; a terminal opened before the change needs `source ~/.bashrc`:

```sh
git clone https://github.com/jprupp/tools.git ~/Source/tools
echo 'export PATH="$HOME/Source/tools:$PATH"' >> ~/.bashrc
```

The Stack recipe of [installing.md](installing.md#from-source) lists the system packages of a
Stack build on Ubuntu and Fedora. The development shell of the store in the flake
([nix.md](nix.md#haskell-dev-with-nix)) has GHC, every dependency and the three test programs
(Bitcoin Core, Bitcoin Cash Node, Valkey).

## The loop

Run from the folder of this repository:

```sh
haskell-dev test                     # build, then run all the tests
haskell-dev test Fleet.Redis Web     # the specs of those modules only
haskell-dev test --match "/Haskoin.Store.Integration/Regtest Bitcoin Core/"
                                     # one path, in one process
haskell-dev test --seed 12345        # run a failure again
haskell-dev test --jobs 4            # fewer processes, to save memory
haskell-dev build                    # build without optimisation
haskell-dev docs                     # build the documentation and check its comments
haskell-format                       # ormolu, the code style used here
```

`test` builds first. It runs the suite in processes, one example at a time in each; the Nix check runs it in one
process, side by side ([nix.md](nix.md)). `haskell-dev.toml` sets the count of test processes and
names the slow spec modules, whose groups are shared out between the
processes. When a test fails, the output gives the seed: run it again alone
with `--seed` and `--match`. [testing.md](testing.md) has the tiers, from
one spec to the virtual machines of a release, and
[coverage.md](coverage.md) what differs by node.

A QuickCheck property tries ten random cases at each run (`test/Main.hs`)
unless a comment beside it says why it needs more. To try more once, give
`--qc-max-success 1000` to the test binary.

**Do not run `stack build` or `stack test` in the same checkout as
`haskell-dev`**: Stack keeps the objects of the other flags
([testing.md](testing.md#3-the-whole-suite-on-the-release-build)).

## Benchmarks and heap profiles

The benchmarks run on the release build, never with `haskell-dev`, which
builds without optimisation:

```sh
scripts/bench-web.sh                  # load-test the API with wrk, on a made-up chain
stack bench haskoin-store:bench:haskoin-store-bench \
  --ba 'import +RTS -N4 -A64m'        # time the import of full blocks (bench/Import.hs)
```

Other benchmarks are in `bench/`; each file says what it times. To look for
a leak, run the server with a heap profile by type, which needs no profiling
build, for example `haskoin-store ... +RTS -hT -i10 -po/tmp/heap`, and
summarise it with `scripts/heap-profile-summary.py /tmp/heap.hp`: the live
heap over time, and the types of closure that grew most.

## Dependencies and the package

The store is built with the other packages of the project as they are beside it in `repos/`, so a change across
several is tried at once. A change to the wire format is made in haskoin-client, merged there first, and then used
here: CI builds the store with the newest `master` of the others. A new dependency goes in `package.yaml`, and in
jprupp/haskoin in `stack.yaml` if the snapshot lacks it and in `nix/hackage.nix` if nixpkgs does.

## Releasing

`haskell-release` makes a release, once the version in `package.yaml` is
bumped, its CHANGELOG entry written and the commit pushed. `--dry-run` builds
and checks everything and uploads nothing.

Before it, commit in jprupp/haskoin the submodules of the release, the store's at the release commit, and push. What
is published is built from there (`scripts/workspace-flake`). Then publish the Nix binary cache of that commit
(`scripts/publish-nix-cache` of jprupp/haskoin, then the upload): the hook `release.d/before-tag/50-nix-cache` runs it
with `--check` and refuses the tag if a machine with an empty Nix store would compile
anything ([nix.md](nix.md), "The binary cache"). After the release, tag that commit of jprupp/haskoin
`haskoin-store-vX.Y.Z` and push the tag: the native installer and NixOS take the flake of a release by it.

The hooks `release.d/before-tag/60-packages` and `release.d/after-upload/60-packages` build, sign, test and publish
the `.deb` and `.rpm` packages ([packages.md](packages.md#for-maintainers)). They read `PACKAGES`,
`PACKAGES_REPO_KEY`, `PACKAGES_SITE`, `PACKAGES_PUBLISH` and `PACKAGES_URL` from
`~/.config/haskoin-store/release.env`, which is not in the repository, and stop and say which one is missing;
`PACKAGES=off` makes a release without packages, chosen in the open. If the second hook stops, the tag and Hackage
stay: run the same release again, and only what the server lacks is sent
([release.d/README.md](../release.d/README.md)). A pre-release goes to the `-pre` repositories by hand, on
Jean-Pierre's word ([packages.md](packages.md#for-maintainers)).

## Contributing

Pull requests are welcome.

- Format the code with `haskell-format` (Ormolu), and keep every line of code
  shorter than 120 columns.
- Put scripts in files of their own rather than embedding them: Lua for
  Redis under `src/Haskoin/Store/Fleet/lua/` or `src/Haskoin/Store/XPub/lua/`,
  shell under `scripts/`, called from CI rather than written into the
  workflow.
- Catch any error with `catchAny`, `handleAny` or `tryAny` of
  `Haskoin.Store.Exception`, and clean up with its `bracket`, `finally` and
  `onException`, not with those of `Control.Exception`: a request that times
  out and a loop that is cancelled are stopped by an exception, and a handler
  for `SomeException` would take it for an error and go on.
- Add tests for the behaviour you change.
- Describe the change under a new version in `CHANGELOG.md`, which follows
  [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).
- A change of the API is a change of its endpoint values in haskoin-client
  (`Haskoin.Store.Api`), which carry its documentation too; the store serves
  what they say.
