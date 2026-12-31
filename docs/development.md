# Developing haskoin-store

How to build the store, test a change, profile it, and send it in. What each
kind of test proves is in [testing.md](testing.md).

## In short

Follow the [Haskoin development guide](https://github.com/jprupp/haskoin/blob/master/DEVELOPMENT.md).
Work in `repos/haskoin-store`. Run `haskell-dev test Fleet.Redis Web` for selected specs
or `haskell-dev test` for the whole suite, then `haskell-dev docs`.

## Words used here

- **testbed** starts the nodes and Valkey used by the integration tests.
- **hspec** runs the examples in the suite. The [testing guide](testing.md) explains how
  the development build divides them among processes. See [coverage](coverage.md) for
  differences between nodes.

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

See [Contributing to Haskoin](https://github.com/jprupp/haskoin/blob/master/CONTRIBUTING.md).
These details are specific to the Store.

- Lua for Redis is under `src/Haskoin/Store/Fleet/lua/` and
  `src/Haskoin/Store/XPub/lua/`, shell scripts under `scripts/`.
- Catch any error with `catchAny`, `handleAny` or `tryAny` of
  `Haskoin.Store.Exception`, and clean up with its `bracket`, `finally` and
  `onException`, not with those of `Control.Exception`: a request that times
  out and a loop that is cancelled are stopped by an exception, and a handler
  for `SomeException` would take it for an error and go on.
- A change of the API is a change of its endpoint values in haskoin-client
  (`Haskoin.Store.Api`), which carry its documentation too; the store serves
  what they say.
