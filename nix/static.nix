# haskoin-store linked fully statically with musl: one file, no dynamic
# library at all, that runs on any Linux of the same architecture with
# nothing else installed (docs/nix.md, "The static build").
#
# The route is nixpkgs' pkgsStatic: every C library built for musl as a
# static archive, and a GHC that targets musl. nixpkgs treats it as a
# cross build (the build machine runs glibc), so Template Haskell, which
# the store uses (file-embed), runs in GHC's external interpreter: a
# static musl program that the build machine runs directly
# (iserv-proxy, set up by nixpkgs' Haskell builder). The other route,
# pkgsMusl with static C libraries, rebuilds the whole toolchain for musl
# and needs a musl GHC to start from; neither GHC is in the public cache.
#
# The optimisation is that of haskoin-store-O2 in flake.nix: the same
# overlay and the same `optimise` (-O2 on the packages the overlay builds,
# the specialisation flags on the store and nqe). Its malloc is mimalloc,
# not musl's (below).
{ pkgs, overlay, optimise }:

let
  static = pkgs.pkgsStatic;
  hl = pkgs.haskell.lib.compose;

  # The libraries that RocksDB itself needs, in the order a static link
  # takes them: an archive must come after the archives that call it.
  # rocksdb-haskell-jprupp names only `rocksdb` (extra-libraries), which a
  # shared librocksdb is enough for, as it names its own dependencies; an
  # archive names none. liburing: nixpkgs builds RocksDB with it on Linux.
  # stdc++: RocksDB is C++, and GHC links with the C compiler.
  rocksdbLibraries = "rocksdb snappy lz4 zstd bz2 z uring stdc++";

  # Mozilla's bundle of certificate authorities as nixpkgs packages it,
  # embedded in the program and used only where the system has no
  # certificates at all (Haskoin.Store.Web.Certificates); its version,
  # pkgs.cacert.version, is that of NSS, whose certdata.txt is its source.
  # This file holds the certificates trusted for servers, without the
  # rules of trust of OpenSSL's format, which the TLS library cannot read.
  bundle = "${pkgs.cacert}/etc/ssl/certs/ca-no-trust-rules-bundle.crt";

  # mimalloc in place of musl's malloc, in the program haskoin-store: with
  # musl's, the store answered up to a third fewer requests a second than
  # the glibc build (docs/nix.md); with mimalloc, as many. The object, not
  # the archive, so that it always goes in, and its malloc and free win
  # over those of musl's libc.a. It is given to GHC as an input of that
  # program alone: with -optl it comes after libc.a, which then defines
  # malloc first; given to every component of the package, the external
  # interpreter loads it beside its own malloc and stops.
  mimalloc = "${static.mimalloc}/lib/mimalloc.o";

  fixes = final: prev: {
    # The external interpreter stops (exit code 1) when Template Haskell
    # lists a folder (getDirectoryContents, tried alone); reading a file,
    # canonicalizePath, the current folder and the splice's location
    # work. file-embed's makeRelativeToProject lists the folders above the
    # source file to find its .cabal, and the store (its Lua scripts) and
    # wai-app-static call it. The patch takes the path from the folder
    # where Cabal compiles, the package's root, when it is there, and
    # only otherwise looks as before.
    file-embed = hl.appendPatch ./file-embed-root.patch prev.file-embed;
    # Its example program embeds a folder (embedDir), which lists it: the
    # library alone, which is all the store takes
    wai-websockets = hl.disableCabalFlag "example" prev.wai-websockets;
    # The overlay names the glibc libsecp256k1 for the Haskell binding.
    secp256k1-haskell = prev.secp256k1-haskell.override { secp256k1 = static.secp256k1; };
    rocksdb-haskell-jprupp = hl.overrideCabal (old: {
      postPatch = (old.postPatch or "") + ''
        # the field is on two lines: `extra-libraries:`, then `rocksdb`
        sed -i '/^ *extra-libraries:$/{n;s/^\( *\)rocksdb$/\1${rocksdbLibraries}/}' rocksdb-haskell-jprupp.cabal
        grep -q '^ *${rocksdbLibraries}$' rocksdb-haskell-jprupp.cabal
      '';
      librarySystemDepends = (old.librarySystemDepends or [ ]) ++ [ static.liburing ];
    }) prev.rocksdb-haskell-jprupp;
    # The macros reach the Template Haskell of Haskoin.Store.Web.Certificates
    # through GHC's preprocessor; variables of the environment do not reach
    # the external interpreter. Each flag is one word, quotes and all:
    # nixpkgs splits configureFlags at spaces and passes the quotes on.
    haskoin-store = hl.overrideCabal (old: {
      configureFlags = (old.configureFlags or [ ]) ++ [
        "-ffallback-certificates"
        "--ghc-option=-DHASKOIN_STORE_CA_BUNDLE=\"${bundle}\""
        "--ghc-option=-DHASKOIN_STORE_CA_BUNDLE_VERSION=\"${pkgs.cacert.version}\""
      ];
      postPatch = (old.postPatch or "") + ''
        # the first ghc-options of the section of the program haskoin-store
        sed -i '/^executable haskoin-store$/,/^  ghc-options:/s|^  ghc-options: |  ghc-options: ${mimalloc} |' \
          haskoin-store.cabal
        grep -q '^  ghc-options: ${mimalloc} ' haskoin-store.cabal
      '';
    }) prev.haskoin-store;
  };

  hs = ((static.haskellPackages.extend overlay).extend optimise).extend fixes;
in
hl.justStaticExecutables hs.haskoin-store
