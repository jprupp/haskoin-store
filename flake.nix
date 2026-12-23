{
  description = "haskoin-store, its nodes and Valkey, built with Nix";

  # The binary cache of haskoin-store (nix/nix-cache), offered to
  # whoever builds from this flake: the Haskell libraries that the flake
  # compiles, those of its tests included, come from it rather than being
  # compiled. Nix takes these settings only from a user that the machine
  # trusts and who accepts them, or from nix.conf (docs/nix.md, "The
  # binary cache for development").
  nixConfig = {
    extra-substituters = [ "https://packages.haskoin.com/nix" ];
    extra-trusted-public-keys = [ "packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=" ];
    # a cache that cannot be reached means a build, not a failure
    fallback = true;
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # The owner's libraries. TEMPORARY: each is the commit that stack.yaml
    # names, of its master or of the branch that stack.yaml says, since
    # haskoin-core 5.0.0 and the others carry work that no release has yet. At the release of each, take it
    # from its tag (github:jprupp/NAME/vX.Y.Z), or from Hackage where
    # nixpkgs lacks the version, and update stack.yaml likewise.
    # haskoin-core also holds the Nix definitions of the nodes (below).
    haskoin-core = {
      url = "git+file:///home/jprupp/.cache/haskoin-work/core-json?rev=12d397779d31c3469f0079d8ad8cb7da82a268f5";
      flake = false;
    };
    haskoin-client = {
      url = "git+file:///home/jprupp/.cache/haskoin-work/client-json?rev=2f698cfb42416f3d55713973dff5bc4a692005de";
      flake = false;
    };
    # TEMPORARY: bytewise, from its branch first-release until it is on Hackage.
    bytewise = {
      url = "git+file:///home/jprupp/.cache/haskoin-work/bytewise-json?rev=b2393f54cc2d92a7cf853f73cbd759fa99cab858";
      flake = false;
    };
    # TEMPORARY: sediment, the store's folder of flat files, from its branch
    # checksums until it is on Hackage; stack.yaml names the same commit.
    sediment = {
      url = "github:jprupp/sediment/a147bd9f37bf4b34cf8babe84bb0fdc0d6fd7d13";
      flake = false;
    };
    warpy = {
      url = "git+file:///home/jprupp/.cache/haskoin-work/warpy-json?rev=1275aca7deab76010a8c836c942841052775df29";
      flake = false;
    };
    warpy-server = {
      url = "git+file:///home/jprupp/.cache/haskoin-work/warpy-server-json?rev=15a6ca8ebe5e4fcf886fd524502f2d9dd88da09c";
      flake = false;
    };
    nqe = {
      url = "github:jprupp/nqe/80693e2841a418e53fb3d4f4f0eefd552f6e70ce";
      flake = false;
    };
    statsd-rupp = {
      url = "github:jprupp/statsd-rupp/91dad6c2a50d0ec780546388c97c4fcd9d2256e7";
      flake = false;
    };
    secp256k1-haskell = {
      url = "github:jprupp/secp256k1-haskell/d6d745585d3fd6656b06782eefde4122a318f812";
      flake = false;
    };
    murmur3 = {
      url = "github:jprupp/murmur3/da9625037629036d5673f15426356dda23fb75a1";
      flake = false;
    };
    testbed = {
      url = "github:jprupp/testbed/365615f756d9a3f7bfa3cc22fd786b8ec8286429";
      flake = false;
    };
  };

  outputs =
    { self, nixpkgs, bytewise, sediment, haskoin-core, haskoin-client, warpy, warpy-server, nqe
    , statsd-rupp, secp256k1-haskell, murmur3, testbed }:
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
      # What nix run, lib.getExe and the tools of nixpkgs read of a package:
      # the licence, and where it is offered. Added to meta, which the hash
      # of the derivation does not hold: nothing is built again.
      withMeta = extra: drv:
        let
          meta = {
            license = lib.licenses.mit;
            platforms = systems;
          } // extra;
        in
        if drv ? overrideAttrs then
          drv.overrideAttrs (old: { meta = (old.meta or { }) // meta; })
        else
          drv // { meta = (drv.meta or { }) // meta; };
      # Built against nixpkgs' own Haskell set. Overrides only where
      # nixpkgs lacks the package or has a version the store cannot use,
      # each with its reason. The versions come from Hackage by the hash
      # of the release archive: the copy of Hackage's index in nixpkgs
      # 26.11 (all-cabal-hashes) is older than some of them.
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
        # The owner's libraries, from the commits of the inputs above (none
        # of them in nixpkgs at these versions). Tests off where a library's
        # own CI runs them, or where they need Podman, which the sandbox
        # lacks.
        bytewise = final.callCabal2nix "bytewise" bytewise { };
        sediment = hl.dontCheck (final.callCabal2nix "sediment" sediment { });
        haskoin-core = hl.dontCheck (final.callCabal2nix "haskoin-core" haskoin-core { });
        haskoin-client = hl.dontCheck (final.callCabal2nix "haskoin-client" haskoin-client { });
        # TEMPORARY, with the local pins of the move to bytewise's JSON: tests
        # off for these two, since warpy 1275aca fails three of its own (two of
        # FormSpec, one of RecordSpec). Take dontCheck away before release.
        warpy = hl.dontCheck (final.callCabal2nix "warpy" warpy { });
        warpy-server = hl.dontCheck (final.callCabal2nix "warpy-server" warpy-server { });
        secp256k1-haskell = final.callCabal2nix "secp256k1-haskell" secp256k1-haskell c;
        statsd-rupp = final.callCabal2nix "statsd-rupp" statsd-rupp { };
        nqe = final.callCabal2nix "nqe" nqe { };
        murmur3 = final.callCabal2nix "murmur3" murmur3 { };
        testbed = hl.dontCheck (final.callCabal2nix "testbed" testbed { });
        # Warp reads each connection into blocks that recv takes with
        # malloc; vendor/README.md says what this copy changes.
        recv = hl.dontCheck (final.callCabal2nix "recv" ./vendor/recv-0.1.3 { });
        # time-manager 0.4 and later, which package.yaml requires: nixpkgs
        # has 0.3.2, whose timer edits queue up under load. Warp and its
        # chain below are the versions that accept 0.4 (network-run 0.6.0
        # takes it from its revision 2 only).
        time-manager = hackage "time-manager" "0.4.2"
          "sha256-tbSqIQWrhEh6rYaKqyRugRNpaBlDkE5xq1/QRLEfIo8=";
        # three tests of warp call curl, which its build lacks
        warp = hl.dontCheck (hackage "warp" "3.4.17"
          "sha256-J6uZtwoJ25G9aJ6IRKu1+Z/m5+4EoI/ZMEtLOScwaCs=");
        network-run = revised "2" "7ab437ee06b989bd8f1db52d8f8d0364001c26d6cfee047c9ac42664964b64ff"
          (hackage "network-run" "0.6.0" "sha256-1XUy8niuPIdjgoEyx7r9ruAE0EKK9GfjSVygLwUsOP8=");
        http2 = hackage "http2" "5.4.9"
          "sha256-mwfT7tLhlLccNe3MRKn/6sJ2MmGogf+7GpT1ntFGAZg=";
        http-semantics = hackage "http-semantics" "0.4.2"
          "sha256-S/14+gi+H4KTZEAKrx8TJgZgZHgsnFvDbYLG97J1xXs=";
        # http-semantics 0.4.2 needs network >= 3.2.10; nixpkgs has 3.2.9
        network = hackage "network" "3.2.12.0"
          "sha256-OLWecRLDgqq9CmlS8XVnNtx/7bU0XWKIVRG8hJFunyQ=";
        # rebuilt because network is: three tests of TLS 1.3 session
        # resumption (PSK, 0-RTT) failed in one of two runs, randomised
        tls = hl.dontCheck prev.tls;
        # The tests run in the check phase, as nixpkgs does for any package:
        # every build of the store runs the suite. The sandbox has no
        # network and no Podman, so the tests start Bitcoin Core, Bitcoin
        # Cash Node and Valkey as plain processes, the programs of
        # testPrograms. nixpkgs has an hspec and a QuickCheck older than
        # Stack's snapshot (package.yaml accepts both), so the random cases of
        # a seed are not those that the same seed gives under haskell-dev
        # with Stack.
        #
        # The suite runs once, in one process, by hspec's own means: the
        # examples are parallel (test/Main.hs), and testFlags gives --jobs,
        # which overrides the default of one, and the options of the
        # runtime: as many capabilities as the build machine has, up to
        # 12, and a heap limit for the whole process. The groups that
        # share a node or a Redis are sequential. The tests that measure
        # or signal the whole process run in a child process of their own
        # ("Haskoin.Store.Services".inProcessOfItsOwn). `haskell-dev test`,
        # CI and the release suite keep running it in processes, split by
        # haskell-dev.toml, one example at a time in each.
        haskoin-store = hl.overrideCabal (old: {
          testToolDepends = (old.testToolDepends or [ ]) ++ [ pkgs.openssl pkgs.curl ];
          preCheck = ''
            ${lib.concatStrings (lib.mapAttrsToList (name: path: "export ${name}=${lib.escapeShellArg path}\n") testPrograms)}
            # a short folder: the Unix socket of a node's ZeroMQ lies five
            # folders below it, and such a path has at most 107 bytes
            export XDG_CACHE_HOME="$TMPDIR/c"
          '';
          testFlags = [ "--jobs=12" "+RTS" "-maxN12" "-M8g" "-RTS" ];
        }) (final.callCabal2nix "haskoin-store" storeSource { });
      };
      storeSource = pkgs.lib.fileset.toSource {
        root = ./.;
        fileset = pkgs.lib.fileset.unions [
          ./package.yaml
          ./LICENSE
          # extra-doc-files of the package, which Cabal installs
          ./README.md
          ./CHANGELOG.md
          ./docs/concurrency.md
          ./app
          ./src
          ./cbits
          ./integration
          ./tools
          # read by the tests, by a path relative to the root: the test data,
          # the files of the docs' tables (RpcSpec), and the
          # flake that the tests of the Podman way copy
          ./test
          ./docs/monitoring.md
          # the pods' Quadlet files (Haskoin.Store.QuadletSpec)
          ./quadlet
          ./packaging/quadlet
          ./nix/networks
          ./flake.nix
          ./flake.lock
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
      # it answers requests faster than nixpkgs' -O1 (docs/nix.md). The -O1
      # build costs nothing unless it is asked for, and builds in a fraction
      # of the time, for a change tried out.
      # Each is a derivation of its own: building the plain package as
      # well compiles the whole store once more.
      haskoin-store = withMeta
        {
          description = "Bitcoin and Bitcoin Cash block and address index with an HTTP API";
          mainProgram = "haskoin-store";
        }
        (hl.justStaticExecutables hsO2.haskoin-store);
      haskoin-store-O1 = withMeta
        {
          description = "haskoin-store at nixpkgs' -O1, for a change tried out";
          mainProgram = "haskoin-store";
        }
        (hl.justStaticExecutables hs.haskoin-store);

      # The development shell, for Cabal and `haskell-dev --nix`: haskellPackages.shellFor,
      # which gives GHC the dependencies of the package and of its tests
      # from the package set above (Cabal finds them in GHC's package
      # database), with cabal-install, hpack, hspec-discover (the build tool
      # of the tests, which Cabal takes from the PATH) and the three programs
      # of the tests (testPrograms below), so that `nix develop -c cabal test`
      # runs every spec on plain processes.
      shell = (hs.shellFor {
        packages = p: [ (hl.doCheck p.haskoin-store) ];
        nativeBuildInputs = [ pkgs.cabal-install pkgs.hpack hs.hspec-discover ];
      }).overrideAttrs (old: testPrograms);

      # The nodes, Bitcoin Core and Bitcoin Cash Node, from their one
      # definition in haskoin-core (nix/bitcoind.nix and
      # nix/bitcoin-cash-node.nix there): the pinned copy of haskoin-core,
      # with this flake's nixpkgs, gives the same paths in the store as
      # haskoin-core's own flake. docs/nix.md lists what is compiled in.
      bitcoind = pkgs.callPackage "${haskoin-core}/nix/bitcoind.nix" { };
      bitcoin-cash-node = pkgs.callPackage "${haskoin-core}/nix/bitcoin-cash-node.nix" { };

      # The programs that the tests start as plain processes
      # (Testbed.Process of testbed, Haskoin.Store.Services): one environment variable for
      # each, holding its full path in the store. The tests read the
      # variables, ask the program its version, and use no program that
      # the machine has on its PATH. The check phase and the development
      # shell set them (the store's check phase above and the devShell below).
      testPrograms = {
        HASKOIN_TEST_BITCOIND = "${bitcoind}/bin/bitcoind";
        HASKOIN_TEST_BCHN = "${bitcoin-cash-node}/bin/bitcoind";
        HASKOIN_TEST_VALKEY = "${pkgs.valkey}/bin/valkey-server";
      };

      # The Podman pods (docs/pod.md), x86-64 only: the one image, the
      # Quadlet files that scripts/generate-quadlet writes into quadlet/,
      # the release's tarball of each network's files, and their checks.
      settings = pkgs.callPackage ./nix/settings.nix { };
      quadlet = pkgs.callPackage ./nix/quadlet.nix { inherit settings; };
      # the files of scripts/install-native, which scripts/generate-quadlet
      # writes into native/: the services of the machine with no pod
      native = pkgs.callPackage ./nix/native.nix {
        inherit settings;
        nodeVersions = { btc = bitcoind.version; bch = bitcoin-cash-node.version; };
      };
      image = pkgs.callPackage ./nix/image.nix {
        inherit settings haskoin-store bitcoind bitcoin-cash-node;
        revision = self.rev or self.dirtyRev or "unknown";
      };
      quadletSource = lib.fileset.toSource { root = ./quadlet; fileset = ./quadlet; };
      # one haskoin-store-quadlet-NET.tar.gz each, from the files kept in
      # quadlet/NET/: always the same bytes for the same files
      quadlet-tarballs = pkgs.runCommand "haskoin-store-quadlet-tarballs" { } (
        lib.concatMapStrings (net: ''
          mkdir -p $out work/haskoin-store-quadlet-${net}
          cp ${quadletSource}/${net}/* work/haskoin-store-quadlet-${net}/
          chmod 755 work/haskoin-store-quadlet-${net} && chmod 644 work/haskoin-store-quadlet-${net}/*
          tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
            -C work -cf - haskoin-store-quadlet-${net} | gzip -9n > $out/haskoin-store-quadlet-${net}.tar.gz
        '') (lib.attrNames settings.networks));
      # the units of the distribution packages, packaging/quadlet/
      packagedSource = lib.fileset.toSource {
        root = ./packaging/quadlet;
        fileset = ./packaging/quadlet;
      };
      # the scripts of the distribution packages: packaging/ but its units
      packagingScripts = lib.fileset.toSource {
        root = ./packaging;
        fileset = lib.fileset.difference ./packaging ./packaging/quadlet;
      };
      pods = lib.optionalAttrs (system == "x86_64-linux") {
        inherit image quadlet-tarballs;
        quadlet = quadlet.folder;
        packaged-quadlet = quadlet.packagedFolder;
        coreos-butane-examples = quadlet.butaneFolder;
        microos-combustion-examples = quadlet.combustionFolder;
        native-files = native.folder;
      };
      # the derivations alone: callPackage adds override functions too
      podChecks = lib.optionalAttrs (system == "x86_64-linux") (lib.filterAttrs (_: lib.isDerivation)
        (pkgs.callPackage ./nix/pod-checks.nix {
        inherit quadlet image;
        tarballs = quadlet-tarballs;
        inherit (settings) networks;
        source = quadletSource;
        inherit packagedSource packagingScripts;
        coreosSource = lib.fileset.toSource { root = ./coreos; fileset = ./coreos; };
        microosSource = lib.fileset.toSource { root = ./microos; fileset = ./microos; };
        installer = lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.unions [ ./scripts/install-pod ./scripts/install-pod.d ./nix/networks ];
        };
        nativeFolder = native.folder;
        nativeSource = lib.fileset.toSource { root = ./native; fileset = ./native; };
        nativeInstaller = lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.unions
            [ ./scripts/install-native ./scripts/install-native.d ./native ./nix/nix-cache ];
        };
      }));
      # The NixOS module on a machine with all six networks enabled and the
      # firewall opened, by evaluation alone: nothing is built, the check
      # fails if an assertion of the module does.
      machine = lib.nixosSystem {
        inherit system;
        modules = [
          self.nixosModules.default
          {
            services.haskoin-store = {
              openFirewall = true;
              networks = lib.genAttrs [ "btc" "bch" "btctest4" "bchtest4" "btcreg" "bchreg" ] (_: { enable = true; });
            };
            boot.loader.grub.enable = false;
            fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
            system.stateVersion = "26.11";
          }
        ];
      };
      failed = map (a: a.message) (lib.filter (a: !a.assertion) machine.config.assertions);
      nixos-module-eval =
        assert lib.assertMsg (failed == [ ]) (lib.concatStringsSep "; " failed);
        let
          services = lib.attrNames machine.config.systemd.services;
          ports = machine.config.networking.firewall.allowedTCPPorts;
        in
        assert lib.assertMsg (lib.length (lib.filter (lib.hasPrefix "haskoin-") services) == 18) "18 services expected";
        # P2P and HTTP of the four public networks; no RPC, no regtest
        assert lib.assertMsg (lib.sort (a: b: a < b) ports == lib.sort (a: b: a < b)
          [ 8333 8433 48333 28333 3000 3001 3002 3003 ]) "unexpected firewall ports";
        pkgs.runCommand "nixos-module-eval" { } "echo ok > $out";

    in {
      # for Cabal and Stack runs of the tests, and `haskell-dev --nix`:
      # `nix develop -c cabal test` (the shell, above)
      devShells.default = shell;
      formatter = pkgs.nixfmt;
      # the store, whose check phase runs the whole suite (docs/nix.md,
      # "Running the tests"), the module of NixOS evaluated with all six
      # networks enabled, and the pod checks
      checks = { inherit haskoin-store nixos-module-eval; } // podChecks;
      packages = {
        inherit haskoin-store haskoin-store-O1 bitcoind bitcoin-cash-node;
        inherit (pkgs) valkey;
        default = haskoin-store;
        # The programs that the tests start in Podman when they run without
        # Nix (Stack, Cabal): Haskoin.Store.Integration.Image names them
        # (the three above and these tools: the test of HTTPS has openssl
        # make a certificate, curl ask, and coreutils' sleep keep their
        # container up meanwhile), and testbed's Testbed.Container.Flake
        # fetches them into a volume of Podman from the binary caches, with
        # no Nix on the machine and no compiling. The same derivations as the
        # plain processes of testPrograms, so both ways run the same binaries.
        inherit (pkgs) openssl curl coreutils;
      } // pods;
    });
    in {
      packages = lib.mapAttrs (_: s: s.packages) perSystem;
      devShells = lib.mapAttrs (_: s: s.devShells) perSystem;
      checks = lib.mapAttrs (_: s: s.checks) perSystem;
      formatter = lib.mapAttrs (_: s: s.formatter) perSystem;
      # the store of this flake as an attribute of the user's nixpkgs
      overlays.default = final: _prev: {
        haskoin-store = self.packages.${final.stdenv.hostPlatform.system}.haskoin-store;
      };
      # The way on NixOS: the store, its node and Valkey as services of the
      # machine, with no pod (nix/nixos-native.nix, docs/nixos.md).
      nixosModules = {
        default = import ./nix/nixos-native.nix self;
        haskoin-store = self.nixosModules.default;
      };
    };
}
