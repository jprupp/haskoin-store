# haskoin-store on NixOS, with no pod: nixosModules.default of the flake
# (docs/nixos.md). The store, its node and Valkey are services of the
# machine's systemd, built by the rebuild from this flake, each network
# with its own:
#
#   services.haskoin-store.networks.btc.enable = true;
#
# The units name the programs at their paths in the Nix store, so a
# rebuild that changes a program or a setting restarts what it changed, and
# nothing else.
#
# Three layouts, as the pod has them:
#
#   - all three here (the default);
#   - the node and the store here, with a Redis or Valkey elsewhere:
#     `redis = "redis://..."`, and no Valkey runs;
#   - the store alone: `node.rpc` (or NODE_RPC in `environmentFile`) and
#     `node.blocks`, the node's blocks folder as this machine sees it
#     (docs/fleet.md), and no node runs here; with `redis` too, no Valkey.
#
# A plain module of NixOS: it reads the machine's own pkgs, and takes from
# the flake (`self`, which flake.nix gives it) only the programs that
# nixpkgs lacks, the store and the nodes, for the machine's system. The
# address and key of the binary cache are in nix/nix-cache,
# their one home.
self:

{ config, lib, pkgs, ... }:

let
  cfg = config.services.haskoin-store;
  # a network that is listed runs only when it is enabled
  enabled = lib.filterAttrs (_: n: n.enable) cfg.networks;
  inherit (lib) mkOption types;

  system = pkgs.stdenv.hostPlatform.system;
  systems = builtins.attrNames self.packages;
  unsupported = "services.haskoin-store: the flake has outputs for ${lib.concatStringsSep " and " systems} only";
  flake = self.packages.${system} or (throw unsupported);
  settings = pkgs.callPackage ./settings.nix { };
  # The units, as sections of systemd's unit files, shared by every network:
  native =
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
    # `maxmemory` is the network's valkey.maxmemory.
    valkeyConf = net: maxmemory: settings.valkeyConfWith {
      inherit maxmemory;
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
    inherit title root user nodeConf valkeyConf units tmpfiles unitFile;
  };
  table = settings.networks;

  # The address and the public key of the binary cache (nix/cache.nix).
  cache = pkgs.callPackage ./cache.nix { nixCache = ./nix-cache; };

  # The units of one network that run here, as NixOS's options of
  # systemd.services: each section of `native` (below) as it is.
  unitsOf = net: n:
    let
      all = native.units {
        inherit net;
        inherit (n) port socket;
        bin = {
          store = lib.getExe' cfg.package "haskoin-store";
          valkey = lib.getExe' cfg.valkeyPackage "valkey-server";
          node = "${n.node.package}/bin/bitcoind";
        };
        conf.valkey = native.valkeyConf net n.valkey.maxmemory;
        env = lib.optional (n.redis != null) "REDIS_URL=${n.redis}"
          ++ lib.optional (n.node.rpc != null) "NODE_RPC=${n.node.rpc}"
          ++ lib.optional (n.node.blocks != null) "NODE_BLOCKS=${n.node.blocks}"
          ++ lib.optional n.replaceOldDatabase "REPLACE_OLD_DATABASE=true"
          ++ lib.mapAttrsToList (k: v: "${k}=${v}") n.environment;
        envFile = n.environmentFile;
      };
      keep = name: _:
        lib.hasSuffix ".service" name
        && !(lib.hasSuffix "-node.service" name && !n.node.enable)
        && !(lib.hasSuffix "-valkey.service" name && !n.valkey.enable);
      service = name: u: lib.nameValuePair (lib.removeSuffix ".service" name) ({
        description = u.Unit.Description;
        unitConfig = builtins.removeAttrs u.Unit [ "Description" ];
        serviceConfig = u.Service;
        wantedBy = u.Install.WantedBy;
      } // lib.optionalAttrs (lib.hasSuffix "-node.service" name) {
        # the node reads its settings through a link, which its unit does
        # not name: a change of them restarts it all the same
        restartTriggers = [ (nodeConfOf net n) ];
      });
    in lib.mapAttrs' service (lib.filterAttrs keep all);

  nodeConfOf = net: n: native.nodeConf net n.node.settings;

  networkOptions = { name, config, ... }: {
    options = {
      enable = lib.mkEnableOption "the network ${name} (node, Valkey and store)";
      port = mkOption {
        type = types.port;
        default = table.${name}.api or 3000;
        defaultText = "the network's port of nix/networks";
        description = "The port on which the store serves its HTTP API.";
      };
      socket = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Serve the API on the Unix socket /run/haskoin-NETWORK/api.sock, of
          the user haskoin-store, rather than on a port.
        '';
      };
      redis = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "redis://redis.example.com:6379";
        description = ''
          The address of a Redis or Valkey elsewhere (REDIS_URL of the store);
          no Valkey then runs here. It ends up in the Nix store, which every
          user may read: a password goes in environmentFile instead, with
          valkey.enable = false.
        '';
      };
      valkey.enable = mkOption {
        type = types.bool;
        default = config.redis == null;
        defaultText = "redis == null";
        description = "Run a Valkey of this network on this machine, on a Unix socket.";
      };
      valkey.maxmemory = mkOption {
        type = types.str;
        default = "2gb";
        example = "8gb";
        description = ''
          The most memory that the data of this network's Valkey may take
          (its maxmemory), as a number with a unit that Valkey reads. It
          counts only where this module runs the Valkey. The shared mempool
          comes first; when it fills, Valkey evicts entries of the xpub
          cache to make room, and so the cache takes all that the pool
          leaves. Raise it when the pool needs more, or the cache is to
          hold more wallets. The machine needs room above it, as the process
          takes somewhat more than its data.
        '';
      };
      node = {
        enable = mkOption {
          type = types.bool;
          default = config.node.rpc == null;
          defaultText = "node.rpc == null";
          description = "Run the network's node on this machine.";
        };
        package = mkOption {
          type = types.package;
          default = if table.${name}.chain or "btc" == "bch" then flake.bitcoin-cash-node else flake.bitcoind;
          defaultText = lib.literalMD "the flake's Bitcoin Core or Bitcoin Cash Node, by the network's chain";
          description = "The node, which must be of the network's chain.";
        };
        settings = mkOption {
          type = types.attrsOf (types.oneOf [ types.bool types.int types.str ]);
          default = { };
          example = { dbcache = 4000; maxconnections = 40; };
          description = ''
            Options of the node's bitcoin.conf, in its network's section, over
            those that the store needs (README, "What the pod's node has on,
            and off"). A boolean is written 1 or 0.
          '';
        };
        rpc = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "http://haskoin:CHANGE-ME@10.0.0.2:8332/";
          description = ''
            The JSON-RPC URL of a node elsewhere (NODE_RPC of the store); no node
            then runs here, and node.blocks is needed. Its password ends up in
            the Nix store: put it in environmentFile instead, with
            node.enable = false. The node must publish its ZeroMQ messages
            where this machine reaches them (README, "The node").
          '';
        };
        blocks = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "/srv/node/blocks";
          description = ''
            The blocks folder of the node elsewhere, as this machine sees it,
            readable by haskoin-store (NODE_BLOCKS; docs/fleet.md).
          '';
        };
      };
      environment = mkOption {
        type = types.attrsOf types.str;
        default = { };
        example = { BLOCK_CACHE_MB = "4096"; };
        description = "More of the store's environment: any variable of the README's \"Configuration\".";
      };
      environmentFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/run/secrets/haskoin-btc.env";
        description = ''
          A file of NAME=value lines that the store's service reads last, kept
          out of the Nix store: for NODE_RPC or REDIS_URL with a password.
        '';
      };
      replaceOldDatabase = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Let the store delete a database of an older version that no
          migration converts, and build it again from the node's files.
        '';
      };
    };
  };
in
{
  options.services.haskoin-store = {
    networks = mkOption {
      type = types.attrsOf (types.submodule networkOptions);
      default = { };
      example = { btc.enable = true; bchreg = { enable = true; socket = true; }; };
      description = ''
        The networks, by the names of nix/networks (btc, bch, btctest4,
        bchtest4, btcreg, bchreg), each with its options. A network runs here
        only when its enable is true.
      '';
    };
    package = mkOption {
      type = types.package;
      default = flake.haskoin-store;
      defaultText = lib.literalMD "the store of this flake, for the machine's system";
      description = "The store.";
    };
    valkeyPackage = mkOption {
      type = types.package;
      default = pkgs.valkey;
      defaultText = lib.literalExpression "pkgs.valkey";
      description = "The Valkey of the networks that run one.";
    };
    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Open, in NixOS's firewall, the peer-to-peer port of the node and the
        HTTP port of the store of every enabled public network (btc, bch,
        btctest4, bchtest4). Never the node's RPC port, and nothing of the
        regtest networks, which listen on 127.0.0.1 alone.
      '';
    };
    binaryCache.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Add the binary cache of haskoin-store (nix/nix-cache) to the
        machine's Nix, so that a rebuild downloads the store and the nodes
        rather than compiles them; if the cache cannot be reached, Nix
        compiles them (fallback). It takes effect from the next rebuild.
      '';
    };
  };

  config = lib.mkMerge [
  (lib.mkIf cfg.binaryCache.enable {
    nix.settings = {
      substituters = [ cache.url ];
      trusted-public-keys = [ cache.key ];
      # a cache that cannot be reached means a build, not a failure
      fallback = lib.mkDefault true;
    };
  })
  (lib.mkIf (enabled != { }) {
    assertions = [
      {
        assertion = self.packages ? ${system};
        message = unsupported;
      }
    ] ++ lib.concatLists (lib.mapAttrsToList (net: n: let at = "services.haskoin-store.networks.${net}"; in [
      {
        assertion = table ? ${net};
        message = "${at}: no such network in nix/networks";
      }
      {
        assertion = !(n.valkey.enable && n.redis != null);
        message = "${at}: redis is given and valkey.enable is true; choose one";
      }
      {
        assertion = n.valkey.enable || n.redis != null || n.environmentFile != null;
        message = "${at}: no Valkey here and no Redis given (redis, or REDIS_URL in environmentFile)";
      }
      {
        assertion = !(n.node.enable && (n.node.rpc != null || n.node.blocks != null));
        message = "${at}: node.rpc or node.blocks is given and node.enable is true; choose one";
      }
      {
        assertion = n.node.enable || (n.node.blocks != null && (n.node.rpc != null || n.environmentFile != null));
        message = "${at}: no node here: give node.blocks, and node.rpc or NODE_RPC in environmentFile";
      }
    ]) enabled);

    users.users.${native.user} = {
      isSystemUser = true;
      group = native.user;
      home = native.root;
      description = "haskoin-store, its nodes and Valkey (services.haskoin-store)";
    };
    users.groups.${native.user} = { };

    # the folders, and the link of the node's settings where the node runs
    systemd.tmpfiles.rules = lib.unique (lib.concatLists (lib.mapAttrsToList (net: n:
      native.tmpfiles ({ inherit net; }
        // lib.optionalAttrs n.node.enable { nodeConf = nodeConfOf net n; })) enabled));

    systemd.services = lib.mkMerge (lib.mapAttrsToList unitsOf enabled);
    systemd.targets = lib.mapAttrs' (net: _: lib.nameValuePair "haskoin-${net}" {
      description = "haskoin-store on ${native.title table.${net}}";
      wantedBy = [ "multi-user.target" ];
    }) enabled;

    # the store's program, for the administrator (haskoin-store --help)
    environment.systemPackages = [ cfg.package ];

    # P2P (where the node runs here) and HTTP (unless on a socket) of the
    # public networks that are enabled; never RPC, never regtest
    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall (lib.concatLists (lib.mapAttrsToList
      (net: n: lib.optional n.node.enable table.${net}.peers ++ lib.optional (!n.socket) n.port)
      (lib.filterAttrs (net: _: table.${net}.public or false) enabled)));
  })
  ];
}
