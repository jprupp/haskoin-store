# The store, its node and Valkey as services of the machine, with no pod:
# the way on a machine that has Nix (docs/nixos.md). One description, read
# by two installers:
#
#   - the NixOS module (nix/nixos-native.nix), which gives these units to
#     NixOS's systemd options, the programs at their paths in the Nix store;
#   - nix/services, the installer for any other Linux with Nix, which puts
#     the bundle below in a Nix profile of the machine and copies the units,
#     rendered here to files, into /etc/systemd/system; there the programs
#     are named by the profile's path, so that an upgrade is a new profile
#     and a restart.
#
# Each network has three services and a target that holds them:
#
#   haskoin-NET-node.service    the node, if it runs here
#   haskoin-NET-valkey.service  Valkey, if it runs here
#   haskoin-NET-store.service   the store
#   haskoin-NET.target          starts, stops and restarts the three
#
# All run as the system user haskoin-store, as in the pod, so that the
# store reads the node's files, which the node makes readable by their
# owner alone. The data of a network is in /var/lib/haskoin-store/NET:
# the store's home and database, and the node's data folder, .bitcoin in
# that home, where the store finds the node as bitcoin-cli would.
#
# What differs from the pod is what a pod gives each network for free: a
# loopback of its own. Here the networks share the machine's, so the node's
# RPC listens on the network's port of the machine from
# containers/pod/networks (the pod's published port: 8332, 8432, ...),
# not on the node's default, which Bitcoin and Bitcoin Cash share; ZeroMQ
# and Valkey listen on Unix sockets of the network rather than on ports.
{ lib, settings }:

let
  table = settings.networks;
  root = "/var/lib/haskoin-store";
  user = "haskoin-store";
  # these are names of systemd units and folders: one place for each
  home = net: "${root}/${net}";
  datadir = net: "${home net}/.bitcoin";
  zmqSocket = net: "/run/haskoin-${net}-node/zmq.sock";
  valkeySocket = net: "/run/haskoin-${net}-valkey/valkey.sock";
  apiSocket = net: "/run/haskoin-${net}/api.sock";

  title = n:
    let chain = if n.chain == "btc" then "Bitcoin" else "Bitcoin Cash";
    in if n.choose == null then chain else "${chain} ${n.choose}";

  # The node's bitcoin.conf on the machine: the pod's (nix/settings.nix),
  # with the RPC at the network's port of the machine, ZeroMQ on a socket
  # (Bitcoin Core writes unix:PATH, Bitcoin Cash Node ipc://PATH; the
  # store takes both), and, on regtest, the peers' port on the loopback
  # alone, as the pod publishes it. `extra` is the user's (the NixOS
  # module's node.settings).
  nodeConf = net: extra:
    let
      n = table.${net};
      at = if n.chain == "btc" then "unix:${zmqSocket net}" else "ipc://${zmqSocket net}";
      zmq = lib.listToAttrs (map (t: lib.nameValuePair "zmqpub${t}" at) n.topics);
    in settings.nodeConfWith n ({ rpcport = n.rpc; } // zmq
      // lib.optionalAttrs (!n.public) { bind = "127.0.0.1"; } // extra);

  # Valkey's valkey.conf: the pod's, on a socket of the network alone and
  # no port. 700: the store, its one client, runs as the same user.
  valkeyConf = net: settings.valkeyConfWith {
    port = 0;
    unixsocket = valkeySocket net;
    unixsocketperm = 700;
  };

  # Hardening that every one of the three takes. Not
  # MemoryDenyWriteExecute on the store: GHC's runtime may make code at
  # run time (adjustors of the FFI).
  common = {
    User = user;
    Group = user;
    PrivateTmp = true;
    ProtectSystem = "full";
    ProtectHome = true;
    NoNewPrivileges = true;
    PrivateDevices = true;
  };

  # The units of a network, as attribute sets of their sections, from the
  # paths of the programs and of the files:
  #
  #   bin.store, bin.valkey, bin.node   the programs
  #   conf.node, conf.valkey            the two files above
  #   env                               more of the store's environment,
  #                                     NAME=value, after its defaults
  #   envFile                           a file of the store's environment,
  #                                     read last, or null
  #   port, socket                      where the store serves its API
  units = { net, bin, conf, env ? [ ], envFile ? null, port ? table.${net}.api, socket ? false }:
    let
      n = table.${net};
      t = title n;
      part = {
        PartOf = [ "haskoin-${net}.target" ];
      };
      install = { WantedBy = [ "haskoin-${net}.target" ]; };
    in {
      "haskoin-${net}-node.service" = {
        Unit = part // {
          Description = "haskoin-store on ${t}: ${n.node}";
          Wants = [ "network-online.target" ];
          After = [ "network-online.target" ];
        };
        Service = common // {
          # the node reads its settings from its data folder, where the
          # store and bitcoin-cli find them too (the link of tmpfiles)
          ExecStart = "${bin.node} -datadir=${datadir net}";
          RuntimeDirectory = "haskoin-${net}-node";
          RuntimeDirectoryMode = "0750";
          # the node writes its state to disk when it stops: give it time
          TimeoutStopSec = 600;
          Restart = "on-failure";
          MemoryDenyWriteExecute = true;
        };
        Install = install;
      };
      "haskoin-${net}-valkey.service" = {
        Unit = part // { Description = "haskoin-store on ${t}: Valkey"; };
        Service = common // {
          # Valkey tells systemd when it is ready (supervised systemd)
          Type = "notify";
          ExecStart = "${bin.valkey} ${conf.valkey}";
          RuntimeDirectory = "haskoin-${net}-valkey";
          RuntimeDirectoryMode = "0750";
          Restart = "on-failure";
          MemoryDenyWriteExecute = true;
        };
        Install = install;
      };
      "haskoin-${net}-store.service" = {
        Unit = part // {
          Description = "haskoin-store on ${t}: the store";
          Wants = [ "network-online.target" ];
          # after its node and Valkey when they run here; the store waits
          # for them, and restarts, if they are not up yet
          After = [ "network-online.target" "haskoin-${net}-node.service" "haskoin-${net}-valkey.service" ];
        };
        Service = common // {
          Environment = [
            "NET=${net}"
            "HOME=${home net}"
            "LANG=C.UTF-8"
            "REDIS_URL=unix:${valkeySocket net}"
          ] ++ (if socket
            then [ "SOCKET=${apiSocket net}" ]
            else [ "PORT=${toString port}" ] ++ lib.optional (!n.public) "HOST=127.0.0.1")
            ++ env;
          ExecStart = bin.store;
          RuntimeDirectory = "haskoin-${net}";
          RuntimeDirectoryMode = "0750";
          Restart = "always";
          RestartSec = 5;
        } // lib.optionalAttrs (envFile != null) { EnvironmentFile = envFile; };
        Install = install;
      };
      "haskoin-${net}.target" = {
        Unit = { Description = "haskoin-store on ${t}"; };
        Install = { WantedBy = [ "multi-user.target" ]; };
      };
    };

  # The folders of a network, for systemd-tmpfiles: never cleaned, since
  # they hold databases that take hours to build again. The link of the
  # node's settings only where the node runs here.
  tmpfiles = { net, nodeConf ? null }: [
    "d ${root} 0755 root root -"
    "d ${home net} 0750 ${user} ${user} -"
    "d ${datadir net} 0750 ${user} ${user} -"
  ] ++ lib.optional (nodeConf != null) "L+ ${datadir net}/bitcoin.conf - - - - ${nodeConf}";

  # A unit's sections as the text of a unit file: a list is a key repeated.
  value = v: if v == true then "yes" else if v == false then "no" else toString v;
  unitFile = sections: lib.generators.toINI {
    listsAsDuplicateKeys = true;
    mkKeyValue = k: v: "${k}=${value v}";
  } sections;
in
{
  inherit title root user home datadir zmqSocket valkeySocket apiSocket nodeConf valkeyConf units tmpfiles unitFile;
}
