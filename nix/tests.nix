# The test suite of the store, built by Nix and run on the user's machine:
# `nix run .#test` (docs/nix.md, "Running the tests").
#
# Nix only builds the test program here, in its sandbox, which has no
# Podman: most tests start Bitcoin Core, Bitcoin Cash Node and Valkey in
# containers. The app then runs it outside the sandbox, as an ordinary
# program of the user's, with the machine's own Podman, as `haskell-dev
# test` does with the program that Stack built.
#
# Three derivations:
#
#   spec    the store's package built again with its tests compiled and
#           not run, from the same package set and flags as the store
#           that ships (hsO2); the test program and the store's program
#           are kept, in the layout that the tests expect (below)
#   data    the files that the tests read by a relative path, at run
#           time: test/data, containers/ (the pod's installer), the
#           README, and src/ and app/, which two tests read
#   app     nix/run-tests.py, which runs the test program in several
#           processes, as haskell-dev does
#
# Each has a source of its own, so that a change of a test builds the
# test program again and nothing else, and the shipped store never.
{ lib, hl, hsO2, storeSource, writeShellApplication, python3, runCommand }:

let
  fs = lib.fileset;

  # What the shipped store compiles, and the Haskell modules of test/.
  # The data of the tests is left out, so that a change of it builds
  # nothing.
  specSource = fs.toSource {
    root = ./..;
    fileset = fs.unions [
      (fs.fromSource storeSource)
      (fs.fileFilter (file: file.hasExt "hs") ../test)
    ];
  };

  # The package with the tests on: Cabal then builds the test suite too,
  # and nixpkgs adds its dependencies. Nix runs no test (checkPhase), and
  # builds no documentation and no profiling library, which only the
  # library would use. The library is compiled again: the test suite
  # cannot be built apart from the package without a different cabal file.
  #
  # nixpkgs 26.11 has hspec 2.11.17 and QuickCheck 2.16, below the bounds
  # of package.yaml, which name the versions of Stack's snapshot (2.11.18
  # and 2.17.1). The tests are built with nixpkgs' (doJailbreak drops the
  # upper bounds): haskoin-core, whose library has generators of
  # QuickCheck, is built with 2.16 in the shipped store too, and newer
  # versions here would build it, and the store, a second time. The random
  # cases of a seed are so not those that the same seed gives under
  # haskell-dev.
  #
  # The test of the command line runs the store's program from beside
  # the test program: ../haskoin-store/haskoin-store from the folder of
  # the test program, where Cabal's build folder has it
  # (Haskoin.Store.CommandLineSpec, programPath). Both are kept in that
  # layout.
  build = (hl.overrideCabal (old: {
    src = specSource;
    doCheck = true;
    jailbreak = true;
    doHaddock = false;
    enableLibraryProfiling = false;
    postInstall = (old.postInstall or "") + ''
      mkdir -p $out/libexec/haskoin-store-tests/spec $out/libexec/haskoin-store-tests/haskoin-store
      cp dist/build/spec/spec $out/libexec/haskoin-store-tests/spec/
      cp dist/build/haskoin-store/haskoin-store $out/libexec/haskoin-store-tests/haskoin-store/
    '';
  }) hsO2.haskoin-store).overrideAttrs { checkPhase = ":"; };

  # The two programs alone: they refer to C libraries only, where the
  # package's library refers to GHC, 5.8 GB with it. The app keeps this
  # from the garbage collector, 0.2 GB with its libraries.
  spec = runCommand "haskoin-store-tests" { } ''
    mkdir -p $out
    cp -r ${build}/libexec $out/
  '';

  data = fs.toSource {
    root = ./..;
    fileset = fs.unions [
      ../test/data
      ../containers
      # read by the tests of the README's tables (DbStatsSpec, RpcSpec)
      ../README.md
      # read by the tests that check the code itself: which RPC methods it
      # calls (RpcSpec), what the web handlers import (PinnedSpec)
      ../src
      ../app
      # the split of the tests into processes (nix/run-tests.py)
      ../haskell-dev.toml
    ];
  };

  app = writeShellApplication {
    name = "haskoin-store-test";
    runtimeEnv = {
      HASKOIN_TEST_PROGRAM = "${spec}/libexec/haskoin-store-tests/spec/spec";
      HASKOIN_TEST_DATA = "${data}";
    };
    # -I: Python reads no module from the folder where it runs
    text = ''exec ${python3}/bin/python3 -I ${./run-tests.py} "$@"'';
  };
in
{
  inherit spec app;
}
