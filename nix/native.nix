# The services of the machine, with no pod, of each network: the store,
# its node and Valkey as units of systemd, and their settings, from the
# pods' own (nix/settings.nix, nix/networks). Two readers:
#
#   - the NixOS module (nix/nixos-native.nix), which takes `units`,
#     `nodeConf`, `valkeyConf` and `tmpfiles` with the programs' paths in
#     the Nix store;
#   - scripts/install-native, for Nix on any Linux and for a store built
#     from source: `folder`, which scripts/generate-quadlet copies into
#     native/ and the check native-generated keeps equal. Its units name the
#     programs by placeholders, which the script replaces:
#
#       @STORE@   the store's program
#       @NODE@    the node's bitcoind
#       @VALKEY@  valkey-server
#
#     and native/versions gives the release archive of each node, with its
#     SHA-256, for the script's --store (the flake pins the nodes' source
#     archives only). scripts/check-nix-pins checks those hashes against
#     the releases' SHA256SUMS.
#
# `nodeVersions` (chain: the flake's version of its node) ties the archives
# to the flake's nodes: a new pin of a node fails the build of `folder`
# until its archive below is of the same version.
{ lib, runCommand, writeText, settings, nodeVersions ? { } }:

let
  table = settings.networks;
  root = "/var/lib/haskoin-store";
  user = "haskoin-store";
  # these are names of systemd units and folders: one place for each
  home = net: "${root}/${net}";
  datadir = net: "${home net}/.bitcoin";
  zmqSocket = net: "/run/haskoin-${net}-node/zmq.sock";
  valkeySocket = net: "/run/haskoin-${net}-valkey/valkey.sock";
  # Valkey's own folders: nothing of the operating system's Valkey
  # (/etc/valkey, /var/lib/valkey, /var/log/valkey) is used
  valkeyData = net: "${root}/${net}-valkey";
  logRoot = "/var/log/haskoin-store";
  valkeyLog = net: "${logRoot}/${net}-valkey.log";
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
  # no port, its data in and its log to folders of the store. 700: the store, its one client, runs as the same user.
  # `maxmemory` is the network's valkey.maxmemory.
  valkeyConf = net: maxmemory: settings.valkeyConfWith {
    inherit maxmemory;
    port = 0;
    unixsocket = valkeySocket net;
    unixsocketperm = 700;
    dir = valkeyData net;
    logfile = valkeyLog net;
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
  #   conf.valkey                       the file of Valkey's settings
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
          # its data folder (the `dir` of its settings) and the log's
          StateDirectory = "haskoin-store/${net}-valkey";
          StateDirectoryMode = "0700";
          LogsDirectory = "haskoin-store";
          LogsDirectoryMode = "0750";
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
          # the store's exit for a setting or a database that it refuses:
          # starting it again would loop
          RestartPreventExitStatus = 78;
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
    "d ${valkeyData net} 0700 ${user} ${user} -"
  ] ++ lib.optional (nodeConf != null) "L+ ${datadir net}/bitcoin.conf - - - - ${nodeConf}";

  # A unit's sections as the text of a unit file, in systemd's order: a
  # list is a key repeated.
  value = v: if v == true then "yes" else if v == false then "no" else toString v;
  unitFile = sections: lib.concatMapStringsSep "\n" (name: lib.generators.toINI {
    listsAsDuplicateKeys = true;
    mkKeyValue = k: v: "${k}=${value v}";
  } { ${name} = sections.${name}; }) (lib.filter (n: sections ? ${n}) [ "Unit" "Service" "Install" ]);

  # The release archive of each chain's node for x86-64 Linux, the same
  # version as the flake's (nodeVersions): where the archive is, its SHA-256
  # as the release's SHA256SUMS gives it, where that list is (signed by the
  # builders), and the folder of the programs inside the archive. When a
  # pin changes: the new values here, scripts/generate-quadlet, then
  # scripts/check-nix-pins.
  archives = {
    btc = rec {
      version = "32.1";
      url = "https://bitcoincore.org/bin/bitcoin-core-${version}/bitcoin-${version}-x86_64-linux-gnu.tar.gz";
      sha256 = "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963";
      sums = "https://bitcoincore.org/bin/bitcoin-core-${version}/SHA256SUMS";
      bin = "bitcoin-${version}/bin";
    };
    bch = rec {
      version = "29.2.0";
      url = "https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/v${version}/"
        + "bitcoin-cash-node-${version}-x86_64-linux-gnu.tar.gz";
      sha256 = "23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc";
      # one list for each builder who signed it, all alike: the first's
      sums = "https://gitlab.com/bitcoin-cash-node/announcements/-/raw/master/release-sigs/${version}/"
        + "SHA256SUMS.${version}.asc.Calin_Culianu";
      bin = "bitcoin-cash-node-${version}/bin";
    };
  };
  pinned = lib.mapAttrs (chain: a:
    let want = nodeVersions.${chain} or a.version; in
    if want == a.version then a
    else throw "nix/native.nix: the archive of ${chain} is ${a.version}, the flake's node ${want}: update it")
    archives;

  versionsFile = writeText "versions" (''
    # The release archive of each chain's node, for scripts/install-native
    # --store: written by nix/native.nix, checked by scripts/check-nix-pins.
    # A line is CHAIN FIELD VALUE: the archive is FROM/ARCHIVE, its line in
    # SUMS-FROM/SUMS gives SHA256, and BIN is its folder of the programs.
  '' + lib.concatMapStrings (c: let a = pinned.${c}; in lib.concatMapStrings (f: "${c} ${f}\n") [
    "version ${a.version}"
    "from ${dirOf a.url}"
    "archive ${baseNameOf a.url}"
    "sha256 ${a.sha256}"
    "sums-from ${dirOf a.sums}"
    "sums ${baseNameOf a.sums}"
    "bin ${a.bin}"
  ]) (lib.attrNames pinned));

  # The files of a network for scripts/install-native: the units with the
  # placeholders, and the settings of Valkey and of the node, which the
  # script writes to /etc/haskoin-store/NET-valkey.conf and to the node's
  # data folder.
  said = "# Written by scripts/install-native from native/ of haskoin-store (nix/native.nix).\n";
  networkFiles = net:
    let
      u = units {
        inherit net;
        bin = { store = "@STORE@"; node = "@NODE@"; valkey = "@VALKEY@"; };
        conf.valkey = "/etc/haskoin-store/${net}-valkey.conf";
      };
      file = name: text: "cp ${writeText name text} $out/${net}/${name}\n";
    in ''
      mkdir $out/${net}
      { printf '%s' ${lib.escapeShellArg said}; cat ${nodeConf net { }}; } > $out/${net}/bitcoin.conf
      { printf '%s' ${lib.escapeShellArg said}; cat ${valkeyConf net "2gb"}; } > $out/${net}/valkey.conf
    '' + lib.concatStrings (lib.mapAttrsToList (name: sections: file name (said + unitFile sections)) u);

  folder = runCommand "haskoin-store-native" { } (''
    mkdir $out
    cp ${versionsFile} $out/versions
  '' + lib.concatMapStrings networkFiles (lib.attrNames table));
in
{
  inherit title root user nodeConf valkeyConf units tmpfiles unitFile folder;
  archives = pinned;
}
