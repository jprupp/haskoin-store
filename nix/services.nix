# What nix/services installs on a Linux with Nix that is not NixOS: one
# package, `packages.haskoin-services` of the flake, that holds the
# programs, the files of every network and the units that name them, so
# that the machine's profile /nix/var/nix/profiles/haskoin-store holds one
# thing and an upgrade moves it as a whole.
#
#   bin/haskoin-store, bin/valkey-server
#   libexec/haskoin-store/NET/bitcoind, bitcoin-cli   the node of NET's chain
#   share/haskoin-store/NET/bitcoin.conf, valkey.conf
#   share/haskoin-store/units/haskoin-NET-*.service, haskoin-NET.target
#   share/haskoin-store/tmpfiles/NET.conf             the folders of NET
#   share/haskoin-store/tmpfiles/NET-node.conf        the link of the node's settings
#   share/haskoin-store/sysusers.conf                 the user haskoin-store
#
# The units and the link name the profile (`profile`), never this
# package's path: what they run is what the profile holds, so that the
# installer copies them once and an upgrade is a new profile and a restart
# (nix/native.nix).
{ lib, runCommand, writeText, native, networks, haskoin-store, valkey, nodes,
  profile ? "/nix/var/nix/profiles/haskoin-store" }:

let
  share = "${profile}/share/haskoin-store";
  networkFiles = net: n:
    let
      units = native.units {
        inherit net;
        bin = {
          store = "${profile}/bin/haskoin-store";
          valkey = "${profile}/bin/valkey-server";
          node = "${profile}/libexec/haskoin-store/${net}/bitcoind";
        };
        conf.valkey = "${share}/${net}/valkey.conf";
        # the store's settings of the machine: the layout's (REDIS_URL,
        # NODE_RPC, NODE_BLOCKS) and the user's; "-": it may be missing
        envFile = "-/etc/haskoin-store/${net}/store.env";
      };
      write = name: sections:
        "cp ${writeText name (native.unitFile sections)} $out/share/haskoin-store/units/${name}\n";
      node = nodes.${n.chain};
    in ''
      mkdir -p $out/libexec/haskoin-store/${net} $out/share/haskoin-store/${net}
      ln -s ${node}/bin/bitcoind ${node}/bin/bitcoin-cli $out/libexec/haskoin-store/${net}/
      cp ${native.nodeConf net { }} $out/share/haskoin-store/${net}/bitcoin.conf
      cp ${native.valkeyConf net} $out/share/haskoin-store/${net}/valkey.conf
      cp ${writeText "${net}.conf" (lib.concatLines (native.tmpfiles { inherit net; }))} \
        $out/share/haskoin-store/tmpfiles/${net}.conf
      cp ${writeText "${net}-node.conf"
        (lib.last (native.tmpfiles { inherit net; nodeConf = "${share}/${net}/bitcoin.conf"; }) + "\n")} \
        $out/share/haskoin-store/tmpfiles/${net}-node.conf
      ${lib.concatStrings (lib.mapAttrsToList write units)}
    '';
in
runCommand "haskoin-services-${haskoin-store.version}" { inherit (haskoin-store) version; } ''
  mkdir -p $out/bin $out/share/haskoin-store/units $out/share/haskoin-store/tmpfiles
  ln -s ${haskoin-store}/bin/haskoin-store $out/bin/
  ln -s ${valkey}/bin/valkey-server $out/bin/
  echo 'u ${native.user} - "haskoin-store, its nodes and Valkey" ${native.root}' \
    > $out/share/haskoin-store/sysusers.conf
  ${lib.concatStrings (lib.mapAttrsToList networkFiles networks)}
''
