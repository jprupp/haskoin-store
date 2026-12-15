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
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # The owner's libraries, at the commits that stack.yaml pins (flake.lock
    # holds them; scripts/check-nix-pins checks that it does): haskoin-core,
    # warpy, warpy-server, testbed and secp256k1-haskell. To move one:
    # `nix flake update NAME`, after the commit of stack.yaml.
    # haskoin-core also holds the Nix definitions of the nodes (below).
    haskoin-core = {
      url = "github:jprupp/haskoin-core";
      flake = false;
    };
    warpy = {
      url = "github:jprupp/warpy";
      flake = false;
    };
    warpy-server = {
      url = "github:jprupp/warpy-server";
      flake = false;
    };
    # testbed after 0.2.0 (Docker support) is not on Hackage yet: its
    # commit stands in for it
    testbed = {
      url = "github:jprupp/testbed";
      flake = false;
    };
    # secp256k1-haskell 3.1.2 is not on Hackage yet: its release must
    # replace this input by `hackage "secp256k1-haskell" "3.1.2"` below
    secp256k1-haskell = {
      url = "github:jprupp/secp256k1-haskell";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, haskoin-core, warpy, warpy-server, secp256k1-haskell, testbed }:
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
        # tests off: haskoin-core runs its own in its CI
        haskoin-core = hl.dontCheck (final.callCabal2nix "haskoin-core" haskoin-core { });
        # not in nixpkgs; from git until released
        warpy = final.callCabal2nix "warpy" warpy { };
        warpy-server = final.callCabal2nix "warpy-server" warpy-server { };
        # nixpkgs has 1.5.0; needs >= 3.1.2; from git until released
        secp256k1-haskell = final.callCabal2nix "secp256k1-haskell" secp256k1-haskell c;
        # our libraries, newer than nixpkgs' (statsd-rupp 0.5.0.1,
        # rocksdb-haskell-jprupp 2.3.0, rocksdb-query 0.6.0, nqe 0.6.6)
        statsd-rupp = hackage "statsd-rupp" "0.6.0"
          "sha256-2h5rpryiLeTrwBxwUKBFjhim+mvRseJTlDmfzxI+vXM=";
        rocksdb-haskell-jprupp = hackage "rocksdb-haskell-jprupp" "2.8.1"
          "sha256-nJSUTBRnpUCUoESBUfMzT3HJrWQdaaMGawin3PdrzZI=";
        rocksdb-query = hackage "rocksdb-query" "0.7.0"
          "sha256-rpj6kg9BMrkBGeOdkTD75ziaW2QU+XVaoWrCF2xTn5M=";
        nqe = hackage "nqe" "0.7.0"
          "sha256-JiVBMRnRuRZhgzSuWm01O2dq+se01SpMZJf4mNMvl+k=";
        # not on Hackage yet (the test suite only); its own tests run in
        # its own flake, and some need Podman, which the sandbox lacks
        testbed = hl.dontCheck (final.callCabal2nix "testbed" testbed { });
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
        # with Stack. The suite runs on a copy of the source without the
        # build folder: the tests read their data by paths relative to the
        # root of the repository, and some write beside it.
        #
        # It runs in processes, split as `haskell-dev test` splits it: a
        # process for each spec module, and for each group of the modules of
        # slow-specs (haskell-dev.toml, names without *), each with a
        # temporary folder of its own; at most 12 at once (test-jobs), and no
        # more than NIX_BUILD_CORES. hspec's own --jobs cannot do it in one
        # process: the tests are written for a process each. Some measure
        # the live heap of the whole process (MempoolSpec, MirrorNodeSpec),
        # one sends SIGTERM to it (StartupSpec), and the examples of a group
        # share one node or one Redis and must run one after another, which
        # hspec's parallel, item by item, cannot express. The run fails
        # when a process fails or when fewer examples ran than the listing
        # has.
        haskoin-store = hl.overrideCabal (old: {
          testToolDepends = (old.testToolDepends or [ ]) ++ [ pkgs.openssl pkgs.curl ];
          preCheck = ''
            ${lib.concatStrings (lib.mapAttrsToList (name: path: "export ${name}=${lib.escapeShellArg path}\n") testPrograms)}
            # a short folder: the Unix socket of a node's ZeroMQ lies five
            # folders below it, and such a path has at most 107 bytes
            export XDG_CACHE_HOME="$TMPDIR/c"
          '';
          checkPhase = ''
            runHook preCheck
            spec="$PWD/dist/build/spec/spec"
            data="$TMPDIR/data"
            mkdir "$data"
            for entry in *; do
              if [ "$entry" != dist ]; then cp -r "$entry" "$data/"; fi
            done
            chmod -R u+w "$data"
            source="$PWD"
            cd "$data"
            "$spec" --dry-run --no-color > "$TMPDIR/listing"
            slow=$(sed -n '/^slow-specs/,/^]/p' haskell-dev.toml | grep -v '^ *#' | grep -o '"[^"]*"' | tr -d '"')
            # the listing: a module at the margin, its groups two spaces in,
            # each test with its result at the end of its line
            awk -v slow="$slow" '
              BEGIN { n = split(slow, s, "\n"); for (i = 1; i <= n; i++) isSlow[s[i]] = 1 }
              /^(Finished in|Randomized with|[0-9]+ examples?,)/ || /^ *$/ { next }
              /^[^ ]/ { module = $0; group = ""; next }
              /\[[^]]*\]( \([0-9]+ms\))?$/ {
                if (group == "" || /^  [^ ]/) loose[module] = 1
                if (!((module, group) in seen)) { seen[module, group] = 1; order[++k] = module SUBSEP group }
                next
              }
              /^  [^ ]/ { group = substr($0, 3) }
              END {
                # the groups of the slow modules first, which take longest
                for (pass = 1; pass <= 2; pass++)
                  for (i = 1; i <= k; i++) {
                    split(order[i], mg, SUBSEP)
                    apart = (mg[1] in isSlow) && !(mg[1] in loose)
                    p = apart ? "/" mg[1] "/" mg[2] "/" : "/" mg[1] "/"
                    if (apart == (pass == 1) && !(p in out)) { out[p] = 1; print p }
                  }
              }' "$TMPDIR/listing" > "$TMPDIR/shares"
            jobs=$(( NIX_BUILD_CORES < 12 ? NIX_BUILD_CORES : 12 ))
            echo "$(wc -l < "$TMPDIR/shares") shares, $jobs processes at once"
            xargs -d '\n' -P "$jobs" -n 1 sh -c '
              own=$(mktemp -d "$TMPDIR/s.XXXXXX")
              printf "%s\n" "$1" > "$own/share"
              TMPDIR="$own" "$0" --no-color --seed 1 --match "$1" > "$own/log" 2>&1 || touch "$own/failed"
            ' "$spec" < "$TMPDIR/shares"
            failed=0
            for own in "$TMPDIR"/s.*; do
              if [ -e "$own/failed" ] || ! grep -q '^[0-9]* examples\?, 0 failures' "$own/log"; then
                failed=1
                echo "--- $(cat "$own/share")"
                cat "$own/log"
              fi
            done
            count='/^[0-9]+ examples?,/ { n += $1 } END { print n + 0 }'
            listed=$(awk "$count" "$TMPDIR/listing")
            ran=$(cat "$TMPDIR"/s.*/log | awk "$count")
            echo "$ran of $listed examples ran"
            if [ "$failed" != 0 ] || [ "$ran" != "$listed" ]; then exit 1; fi
            # the phases after this one run in the source
            cd "$source"
            runHook postCheck
          '';
        }) (final.callCabal2nix "haskoin-store" storeSource { });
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
          ./tools
          # read by the tests, by a path relative to the root: the test data,
          # the files of the docs' tables (RpcSpec, DbStatsSpec), and the
          # flake that the tests of the Podman way copy
          ./test
          ./docs/monitoring.md
          # the pods' Quadlet files (Haskoin.Store.QuadletSpec)
          ./quadlet
          ./nix/networks
          ./flake.nix
          ./flake.lock
          ./haskell-dev.toml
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
      pods = lib.optionalAttrs (system == "x86_64-linux") {
        inherit image quadlet-tarballs;
        quadlet = quadlet.folder;
      };
      # the derivations alone: callPackage adds override functions too
      podChecks = lib.optionalAttrs (system == "x86_64-linux") (lib.filterAttrs (_: lib.isDerivation)
        (pkgs.callPackage ./nix/pod-checks.nix {
        inherit quadlet image;
        tarballs = quadlet-tarballs;
        inherit (settings) networks;
        source = quadletSource;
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
