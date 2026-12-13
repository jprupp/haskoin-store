{
  description = "haskoin-store, its nodes and Valkey, built with Nix";

  # The binary cache of haskoin-store (containers/pod/nix-cache), offered to
  # whoever builds from this flake: the Haskell libraries that the flake
  # compiles, those of its tests included, come from it rather than being
  # compiled. Nix takes these settings only from a user that the machine
  # trusts and who accepts them, or from nix.conf (docs/nix.md, "The
  # binary cache for development").
  nixConfig = {
    extra-substituters = [ "https://packages.haskoin.com/nix" ];
    extra-trusted-public-keys = [ "packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=" ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # The owner's libraries at the commits that stack.yaml pins: haskoin-core,
    # warpy and warpy-server.
    haskoin-core = {
      url = "github:jprupp/haskoin-core/03a1353be77c7708e773ccd36d3e12ed5d0d116c";
      flake = false;
    };
    warpy = {
      url = "github:jprupp/warpy/a48276c34a756c407033685fddf6e9e5395f4b8f";
      flake = false;
    };
    warpy-server = {
      url = "github:jprupp/warpy-server/b8ecab1ccf80ff9f6f09134130bd103f9ac6928a";
      flake = false;
    };
    # secp256k1-haskell 3.1.2 is not on Hackage yet: its release must
    # replace this input by `hackage "secp256k1-haskell" "3.1.2"` below
    # -- LOCAL podman-test: pin 2270333 when pushed
    # podman-test 0.3.0 is not pushed yet: the local clone's master
    podman-test = {
      url = "git+file:///home/jprupp/Source/podman-test?ref=master";
      flake = false;
    };
    secp256k1-haskell = {
      url = "github:jprupp/secp256k1-haskell/4a8910257e40e1b371964a7c82ce0c4e7bfe8da4";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, haskoin-core, warpy, warpy-server, secp256k1-haskell, podman-test }:
    let
      inherit (nixpkgs) lib;
      # The systems of the outputs. x86_64-linux is the one built, tested
      # and served by the binary cache; aarch64-linux is offered untested:
      # its outputs evaluate, but nothing of the store was built or run on
      # it (docs/nix.md, "Processors").
      systems = [ "x86_64-linux" "aarch64-linux" ];

      # Everything that depends on the system, the same expressions for each.
      perSystem = lib.genAttrs systems (system: let
      pkgs = nixpkgs.legacyPackages.${system};
      hl = pkgs.haskell.lib.compose;
      # The versions that stack.yaml names and nixpkgs lacks or has older.
      # From Hackage by the hash of the release archive: the copy of
      # Hackage's index in nixpkgs 26.11 (all-cabal-hashes) is older than
      # some of them, so callHackage cannot find them.
      overlay = final: prev:
        let
          hackage = pkg: ver: sha256: final.callHackageDirect { inherit pkg ver sha256; } { };
          # A revision of Hackage replaces the package's .cabal, often to
          # widen its bounds; the hash is that of the revised .cabal, which
          # stack.yaml.lock records too.
          revised = revision: cabal: hl.overrideCabal { inherit revision; editedCabalFile = cabal; };
          # cabal2nix takes the C library libsecp256k1 for the Haskell
          # package secp256k1 of the same name, an old binding that nixpkgs
          # marks broken: name the C library.
          c = { secp256k1 = pkgs.secp256k1; };
        in {
        # Tests off: haskoin-core runs its own in its CI, and a property of
        # them that gave up on its random cases (3241 examples, one
        # "Gave up after 9 tests") failed a first install of the pod
        haskoin-core = hl.dontCheck (final.callCabal2nix "haskoin-core" haskoin-core { });
        warpy = final.callCabal2nix "warpy" warpy { };
        warpy-server = final.callCabal2nix "warpy-server" warpy-server { };
        statsd-rupp = hackage "statsd-rupp" "0.6.0"
          "sha256-2h5rpryiLeTrwBxwUKBFjhim+mvRseJTlDmfzxI+vXM=";
        secp256k1-haskell = final.callCabal2nix "secp256k1-haskell" secp256k1-haskell c;
        rocksdb-haskell-jprupp = hackage "rocksdb-haskell-jprupp" "2.8.1"
          "sha256-nJSUTBRnpUCUoESBUfMzT3HJrWQdaaMGawin3PdrzZI=";
        rocksdb-query = hackage "rocksdb-query" "0.7.0"
          "sha256-rpj6kg9BMrkBGeOdkTD75ziaW2QU+XVaoWrCF2xTn5M=";
        nqe = hackage "nqe" "0.7.0"
          "sha256-JiVBMRnRuRZhgzSuWm01O2dq+se01SpMZJf4mNMvl+k=";
        # -- LOCAL podman-test: pin 2270333 when pushed
        # its own tests run in its own flake
        podman-test = hl.dontCheck (final.callCabal2nix "podman-test" podman-test { });
        time-manager = hackage "time-manager" "0.4.2"
          "sha256-tbSqIQWrhEh6rYaKqyRugRNpaBlDkE5xq1/QRLEfIo8=";
        # three tests of warp call curl, which its build lacks
        warp = hl.dontCheck (hackage "warp" "3.4.17"
          "sha256-J6uZtwoJ25G9aJ6IRKu1+Z/m5+4EoI/ZMEtLOScwaCs=");
        # Rebuilt here because network is: three tests of TLS 1.3 session
        # resumption (PSK, 0-RTT) failed in one of two runs, randomised
        tls = hl.dontCheck prev.tls;
        fast-logger = hackage "fast-logger" "3.2.9"
          "sha256-hLjBona2BHNQnUZfp/+QZvB5EwCw3HyAXtV9FcYRsZ0=";
        # Versions of the snapshot of stack.yaml newer than nixpkgs': those
        # that nixpkgs has refuse time-manager 0.4 (network-run 0.6.0 takes
        # it from its revision 2 only)
        network-run = revised "2" "7ab437ee06b989bd8f1db52d8f8d0364001c26d6cfee047c9ac42664964b64ff"
          (hackage "network-run" "0.6.0" "sha256-1XUy8niuPIdjgoEyx7r9ruAE0EKK9GfjSVygLwUsOP8=");
        http2 = hackage "http2" "5.4.9"
          "sha256-mwfT7tLhlLccNe3MRKn/6sJ2MmGogf+7GpT1ntFGAZg=";
        http-semantics = hackage "http-semantics" "0.4.2"
          "sha256-S/14+gi+H4KTZEAKrx8TJgZgZHgsnFvDbYLG97J1xXs=";
        network = hackage "network" "3.2.12.0"
          "sha256-OLWecRLDgqq9CmlS8XVnNtx/7bU0XWKIVRG8hJFunyQ=";
        # Tests off: they start nodes and Valkey in Podman, which the build
        # sandbox has not. The source is only what the build reads, so that
        # a change elsewhere (docs/, scripts/, nix/) builds nothing.
        haskoin-store = hl.dontCheck (final.callCabal2nix "haskoin-store" storeSource { });
      };
      storeSource = pkgs.lib.fileset.toSource {
        root = ./.;
        fileset = pkgs.lib.fileset.unions [
          ./haskoin-store.cabal
          ./LICENSE
          # extra-doc-files of the package, which Cabal installs
          ./README.md
          ./CHANGELOG.md
          ./docs/concurrency.md
          ./app
          ./src
          ./cbits
          ./integration
          # the table of the tests' images, which the library of the tests
          # embeds; not the pod's installer, whose change then builds no
          # store
          ./containers/test-images
          ./tools
        ];
      };
      hs = pkgs.haskellPackages.extend overlay;

      # The flags of stack.yaml, on the packages that the overlay builds:
      # -O2, and on the store and nqe the specialisation of stack.yaml too.
      # nixpkgs builds with Cabal's default, -O1. Every other library comes
      # from the public cache at -O1 (docs/nix.md has what -O2 on all of
      # them would cost).
      optimise = final: prev:
        let
          o2 = hl.appendConfigureFlags [ "--ghc-option=-O2" ];
          special = hl.appendConfigureFlags [
            "--ghc-option=-O2"
            "--ghc-option=-fspecialise-aggressively"
            "--ghc-option=-fexpose-all-unfoldings"
          ];
        in
          builtins.mapAttrs (_: o2) (builtins.removeAttrs (overlay final prev) [ "haskoin-store" "nqe" ])
          // {
            nqe = special prev.nqe;
            haskoin-store = special prev.haskoin-store;
          };
      hsO2 = hs.extend optimise;

      # The programs alone, without the library and with no reference to
      # GHC: what the image holds. The store of a release is the build with
      # the flags of stack.yaml on the flake's own packages (optimise):
      # it answers the heaviest request a tenth faster than nixpkgs' -O1
      # (docs/nix.md). The -O1 build costs nothing unless it is asked for,
      # and builds in a fraction of the time, for a change tried out.
      # Each is a derivation of its own: building the plain package as
      # well compiles the whole store once more.
      haskoin-store = hl.justStaticExecutables hsO2.haskoin-store;
      haskoin-store-O1 = hl.justStaticExecutables hs.haskoin-store;

      # The development shell, for Cabal and `haskell-dev --nix`: GHC with
      # the dependencies of the package and of its tests from the package
      # set above, cabal-install and hpack, and the three programs of the
      # tests (testPrograms below), so that `nix develop -c cabal test`
      # runs every spec on plain processes. Cabal's configuration there
      # names no Hackage, so Cabal downloads nothing: its one repository
      # is a folder of the Nix store with the source of each tool of
      # build-tool-depends, which Cabal builds itself. allow-older and
      # allow-newer: the tests are built with nixpkgs' hspec and QuickCheck,
      # below the bounds of package.yaml (nix/tests.nix, jailbreak).
      cabalTools = [ hs.hspec-discover ];
      cabalRepository = pkgs.runCommand "cabal-repository" { nativeBuildInputs = [ pkgs.cabal-install ]; } ''
        mkdir "$out"
        ${lib.concatMapStrings (tool: ''
          cp ${tool.src} "$out/${tool.pname}-${tool.version}.tar.gz"
        '') cabalTools}
        # Cabal writes the cache of the folder at its first use: here, while it can
        export HOME="$TMPDIR"
        printf 'repository nix-store\n  url: file+noindex://%s\n' "$out" > "$HOME/config"
        cabal --config-file="$HOME/config" list --simple-output > /dev/null
        test -e "$out/noindex.cache"
      '';
      shell = (hs.shellFor {
        packages = p: [ (hl.doCheck p.haskoin-store) ];
        nativeBuildInputs = [ pkgs.cabal-install pkgs.hpack ];
        shellHook = ''
          export CABAL_CONFIG=${pkgs.writeText "cabal.config" ''
            allow-newer: *:*
            allow-older: *:*
            repository nix-store
              url: file+noindex://${cabalRepository}
          ''}
        '';
      }).overrideAttrs (old: testPrograms);

      # Bitcoin Core: nixpkgs' package, built from source with only what
      # the store needs compiled in (docs/nix.md lists it): bitcoind with
      # its RPC server and ZeroMQ, and bitcoin-cli, which the pod's health
      # checks call. The options are those of CMakeLists.txt at 32.1.
      # Another version than nixpkgs' comes from the source archive of
      # bitcoincore.org, pinned by its SHA-256 as SHA256SUMS of that release
      # gives it; nixpkgs' own check of SHA256SUMS against the builders'
      # signatures names its one release, so it is dropped for another.
      # The wallet stays: the store's tests call wallet RPCs of the node.
      # At 32.1 it needs SQLite alone (no Berkeley DB), which nixpkgs adds.
      bitcoindBuild = { version, sha256 }:
        let
          base = pkgs.bitcoind.override { enableTracing = false; };
          pinned = if version == base.version then base else base.overrideAttrs {
            inherit version;
            src = pkgs.fetchurl {
              url = "https://bitcoincore.org/bin/bitcoin-core-${version}/bitcoin-${version}.tar.gz";
              inherit sha256;
            };
            preUnpack = "";
          };
        in pinned.overrideAttrs (old: {
          # capnproto serves the multiprocess build only, turned off below
          buildInputs = builtins.filter (p: (p.pname or "") != "capnproto") old.buildInputs;
          # nixpkgs runs the unit tests, which need the test binaries
          doCheck = false;
          cmakeFlags = old.cmakeFlags ++ map (f: pkgs.lib.cmakeBool f false) ([
            "BUILD_TESTS" "BUILD_BENCH" "BUILD_FUZZ_BINARY" "BUILD_GUI" "BUILD_GUI_TESTS"
            # the tools: transactions, util, the wallet's, the kernel's, and
            # the `bitcoin` wrapper that starts the others
            # (no test, unit or script of the store calls any of them)
            "BUILD_TX" "BUILD_UTIL" "BUILD_WALLET_TOOL" "BUILD_UTIL_CHAINSTATE" "BUILD_BITCOIN_BIN"
            # the multiprocess executables (bitcoin-node) and their IPC
            "ENABLE_IPC"
            # signing through an outside program, a wallet feature
            "ENABLE_EXTERNAL_SIGNER"
            # tracepoints (USDT) for eBPF
            "WITH_USDT"
            # the map of addresses to networks, used only with -asmap
            "WITH_EMBEDDED_ASMAP"
            "WITH_CCACHE"
          ]) ++ [
            # the store reads the node's ZeroMQ messages
            (pkgs.lib.cmakeBool "WITH_ZMQ" true)
          ];
        });
      bitcoindPin = {
        version = "32.1";
        sha256 = "a5f2f61e32cf7f790641c9ec306a3c88ca7b5a556946956b1f35ffd7e27813f9";
      };
      bitcoind = bitcoindBuild bitcoindPin;

      bitcoin-cash-node = pkgs.callPackage ./nix/bitcoin-cash-node.nix { };

      # The configuration files of the pods, from their table of networks
      # (nix/settings.nix), for the images of nix/pod.nix.
      settings = import ./nix/settings.nix { inherit (pkgs) lib formats; };

      # The test suite, built here and run in the sandbox (checks.tests)
      # or on the machine (nix/tests.nix; docs/nix.md, "Running the tests")
      tests = pkgs.callPackage ./nix/tests.nix { inherit hsO2 storeSource testPrograms; };

      # The programs that the tests start as plain processes
      # (Test.Process of podman-test, Haskoin.Store.Services): one environment variable for
      # each, holding its full path in the store. The tests read the
      # variables, ask the program its version, and use no program that
      # the machine has on its PATH. The check phase and the development
      # shell set them (the devShell below, the `tests` check and the app).
      testPrograms = {
        HASKOIN_TEST_BITCOIND = "${bitcoind}/bin/bitcoind";
        HASKOIN_TEST_BCHN = "${bitcoin-cash-node}/bin/bitcoind";
        HASKOIN_TEST_VALKEY = "${pkgs.valkey}/bin/valkey-server";
      };

      # The image of each network's pod (nix/pod.nix): the store, Valkey,
      # the network's node and their files, for containers/pod/install.
      mkPods = haskoin-store: pkgs.callPackage ./nix/pod.nix {
        inherit settings haskoin-store;
        inherit (pkgs) valkey;
        nodes = { btc = bitcoind; bch = bitcoin-cash-node; };
      };
      pods = mkPods haskoin-store;

      # The image of the toy fleet of examples/fleet-pod: the pod's
      # programs and files, three stores and nginx in front of them.
      fleetPods = pkgs.callPackage ./examples/fleet-pod/image.nix {
        inherit settings haskoin-store bitcoind;
        inherit (pkgs) valkey nginx;
      };

      # The images of the test suite's containers (nix/test-images.nix),
      # published on ghcr.io, where the tests pull them by digest.
      testImages = pkgs.callPackage ./nix/test-images.nix { inherit bitcoind bitcoin-cash-node; };

      # The store, its node and Valkey as services of the machine, with no
      # pod (nix/native.nix): read by the NixOS module (nix/nixos-native.nix)
      # and, as one package, installed by nix/services on other systems.
      native = import ./nix/native.nix { inherit (pkgs) lib; inherit settings; };
      haskoin-services = pkgs.callPackage ./nix/services.nix {
        inherit native haskoin-store;
        inherit (settings) networks;
        inherit (pkgs) valkey;
        nodes = { btc = bitcoind; bch = bitcoin-cash-node; };
      };

      app = program: description: {
        type = "app";
        inherit program;
        meta.description = description;
      };
    in {
      # for the NixOS modules
      inherit mkPods haskoin-store bitcoind bitcoin-cash-node native settings;
      inherit (pkgs) valkey;
      # for Cabal and Stack runs of the tests, and `haskell-dev --nix`:
      # `nix develop -c cabal test` (the shell, above)
      devShells.default = shell;
      checks.tests = tests.check;
      packages = {
        inherit haskoin-store haskoin-store-O1 bitcoind bitcoin-cash-node haskoin-services;
        inherit (pkgs) valkey;
        default = haskoin-store;
        # one file linked statically with musl, at -O2 as above (docs/nix.md)
        haskoin-store-static = import ./nix/static.nix { inherit pkgs overlay optimise; };
      }
      # the image of the pod of each network: pod-btc, pod-bchreg...; only
      # the images, since callPackage adds `override` to what it returns,
      # which is no package and fails `nix flake check`
      // pkgs.lib.mapAttrs' (net: image: pkgs.lib.nameValuePair "pod-${net}" image)
        (pkgs.lib.filterAttrs (_: pkgs.lib.isDerivation) pods)
      # and of the toy fleet: pod-fleet-btctest4, pod-fleet-btcreg, so that
      # the pod's builder (nix_build of containers/pod/common.sh) builds it
      // pkgs.lib.mapAttrs' (net: image: pkgs.lib.nameValuePair "pod-fleet-${net}" image)
        (pkgs.lib.filterAttrs (_: pkgs.lib.isDerivation) fleetPods)
      # and of the tests: test-image-bitcoin-core, test-image-valkey...
      // pkgs.lib.mapAttrs' (n: image: pkgs.lib.nameValuePair "test-image-${n}" image)
        (pkgs.lib.filterAttrs (_: pkgs.lib.isDerivation) testImages);
      apps = {
        default = app "${haskoin-store}/bin/haskoin-store" "The store";
        haskoin-store = app "${haskoin-store}/bin/haskoin-store" "The store";
        test = app "${tests.app}/bin/haskoin-store-test" "Run the test suite on this machine, with its Podman";
      };
    });

      # The pod as a NixOS module (nix/nixos-module.nix, docs/nixos.md), an
      # option beside the native module below: the
      # images above, built with this flake's nixpkgs for the machine's
      # system whatever the machine's own nixpkgs, so that their packages
      # are those of the binary cache; the installer's templates of units,
      # which it renders with --units; and the address and key of the
      # binary cache, for its option binaryCache.
      nixosModule = import ./nix/nixos-module.nix {
        inherit systems;
        forSystem = system: perSystem.${system};
        podFiles = lib.fileset.toSource {
          root = ./containers/pod;
          fileset = lib.fileset.unions [
            ./containers/pod/install
            ./containers/pod/common.sh
            ./containers/pod/networks
            ./containers/pod/units
          ];
        };
        nixCache = ./containers/pod/nix-cache;
      };

      # The way on NixOS: the store, its node and Valkey as services of the
      # machine, with no pod (nix/nixos-native.nix, docs/nixos.md).
      nativeModule = import ./nix/nixos-native.nix {
        inherit systems;
        forSystem = system: perSystem.${system};
        nixCache = ./containers/pod/nix-cache;
      };
    in {
      packages = lib.mapAttrs (_: s: s.packages) perSystem;
      apps = lib.mapAttrs (_: s: s.apps) perSystem;
      devShells = lib.mapAttrs (_: s: s.devShells) perSystem;
      checks = lib.mapAttrs (_: s: s.checks) perSystem;
      nixosModules = {
        default = nativeModule;
        haskoin-store = nativeModule;
        # the pod, an option on NixOS
        pod = nixosModule;
        haskoin-store-pod = nixosModule;
      };
    };
}
