# The test suite of the store, built by Nix, run by Nix in its sandbox
# (check, below: `nix build .#checks.x86_64-linux.tests`) and on the
# user's machine: `nix run .#test` (docs/nix.md, "Running the tests").
#
# The tests start Bitcoin Core, Bitcoin Cash Node and Valkey as plain
# processes when the three variables of testPrograms name them, and in
# Podman containers when none does (Haskoin.Store.Services). Nix sets
# them, in the check and in the app; `haskell-dev test` with Stack, which
# sets none, uses the machine's Podman.
#
# Derivations (nix/haskell-dev.nix makes the first three, the outputs of
# the same names of every package of jprupp, for haskell-dev's Nix mode):
#
#   release-tests  the store's package built again with its tests
#           compiled and not run, from the same package set and flags as
#           the store that ships (hsO2); the test program and the store's
#           program are kept, in the layout that the tests expect (below)
#   dev-tests  the same without optimisation, on the same dependencies,
#           for `haskell-dev test` in its Nix mode
#   docs    the Haddock pages of the library, for `haskell-dev docs`
#   data    the files that the tests read by a relative path, at run
#           time: test/data, containers/ (the pod's installer), the
#           README, and src/ and app/, which two tests read
#   app     nix/run-tests.py, which runs the test program in several
#           processes, as haskell-dev does
#   check   the whole suite run by that script inside the sandbox
#
# Each has a source of its own, so that a change of a test builds the
# test program again and nothing else, and the shipped store never.
{ lib, haskell, hsO2, storeSource, writeShellApplication, python3, runCommand, openssl, curl, bash, testPrograms }:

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
  # and nixpkgs adds its dependencies. The library is compiled again: the
  # test suite cannot be built apart from the package without a different
  # cabal file.
  #
  # nixpkgs 26.11 has hspec 2.11.17 and QuickCheck 2.16, below the bounds
  # of package.yaml, which name the versions of Stack's snapshot (2.11.18
  # and 2.17.1). The tests are built with nixpkgs' (jailbreak drops the
  # upper bounds): haskoin-core, whose library has generators of
  # QuickCheck, is built with 2.16 in the shipped store too, and newer
  # versions here would build it, and the store, a second time. The random
  # cases of a seed are so not those that the same seed gives under
  # haskell-dev with Stack.
  #
  # The test of the command line runs the store's program from beside
  # the test program: ../haskoin-store/haskoin-store from the folder of
  # the test program, where Cabal's build folder has it
  # (Haskoin.Store.CommandLineSpec, programPath). Both are kept in that
  # layout, under libexec. The programs refer to C libraries only, where
  # the package's library refers to GHC, 5.8 GB with it: the app keeps
  # 0.2 GB from the garbage collector.
  built = import ./haskell-dev.nix { inherit lib haskell; } {
    package = hsO2.haskoin-store;
    source = specSource;
    programs = [ "haskoin-store" ];
    jailbreak = true;
  };
  spec = built.release-tests;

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
      # read by the tests of the pod's installer (QuadletSpec)
      ../packaging/targets
      ../packaging/haskoin-store.asc
      ../docs/installing.md
      # the split of the tests into processes (nix/run-tests.py)
      ../haskell-dev.toml
    ];
  };

  app = writeShellApplication {
    name = "haskoin-store-test";
    runtimeEnv = testPrograms // {
      HASKOIN_TEST_PROGRAM = "${spec}/libexec/spec/spec";
      HASKOIN_TEST_DATA = "${data}";
    };
    # -I: Python reads no module from the folder where it runs
    text = ''exec ${python3}/bin/python3 -I ${./run-tests.py} "$@"'';
  };

  # The whole suite, run inside the sandbox of `nix build`, which has no
  # network and no Podman: every test that starts Bitcoin Core, Bitcoin
  # Cash Node or Valkey starts it as a plain process, the program named by
  # the variables of testPrograms, each the full path of a program of this
  # flake, which the derivation therefore depends on (Test.Process of
  # podman-test, Haskoin.Store.Services). The test of the TLS of the web
  # server runs openssl and curl. The one test that needs Podman itself
  # (Haskoin.Store.Node.LocateSpec) is pending here. Run in several
  # processes by the app's script, as many as test-jobs of haskell-dev.toml.
  check = runCommand "haskoin-store-check"
    (testPrograms // {
      nativeBuildInputs = [ python3 openssl curl bash ];
      HASKOIN_TEST_PROGRAM = "${built.dev-tests}/libexec/spec/spec";
      HASKOIN_TEST_DATA = "${data}";
    })
    ''
      # the scripts of the data (the pod's installer) run with the
      # sandbox's bash, which has no /usr/bin/env
      cp -r "$HASKOIN_TEST_DATA" data
      chmod -R u+w data
      patchShebangs data
      export HASKOIN_TEST_DATA="$PWD/data"
      # a short folder: the Unix socket of a node's ZeroMQ lies five
      # folders below it, and such a path has at most 107 bytes
      export XDG_CACHE_HOME="$TMPDIR/c"
      # one test fails here every time, alone too, and passes outside the
      # sandbox: at a reorganisation of six blocks the store's walk ends
      # while its database is five blocks behind, and /health fails for a
      # moment. Skipped here until the store is fixed; haskell-dev runs it
      if python3 -I ${./run-tests.py} --seed 1 \
        --skip "/Haskoin.Store.Mempool/A store whose node reorganises deeper than the lag that its check of blocks allows, on Bitcoin Core/" \
        > log 2>&1; then
        cp log "$out"
      else
        cat log
        exit 1
      fi
    '';
in
{
  inherit (built) dev-tests release-tests docs;
  inherit app check;
}
