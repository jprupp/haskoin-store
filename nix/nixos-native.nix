# haskoin-store on NixOS, with no pod: nixosModules.default of the flake
# (docs/nixos.md). The store, its node and Valkey are services of the
# machine's systemd, built by the rebuild from this flake, each network
# with its own:
#
#   services.haskoin-store.networks.btc = { };
#
# The units are those of nix/native.nix, which nix/services installs on
# other systems with Nix: the same names, user, folders and files. Here
# they name the programs at their paths in the Nix store, so a rebuild
# that changes a program or a setting restarts what it changed, and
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
# The pod as a NixOS module stays, as an option: nixosModules.pod
# (nix/nixos-module.nix). Do not run both for one network: their ports
# are the same.
#
# The flake gives this file its systems, the outputs of each, and
# containers/pod/nix-cache, the one home of the binary cache's address and
# key.
{ systems, forSystem, nixCache }:

{ config, lib, pkgs, ... }:

let
  cfg = config.services.haskoin-store;
  inherit (lib) mkOption types;

  system = pkgs.stdenv.hostPlatform.system;
  unsupported = "services.haskoin-store: the flake has outputs for ${lib.concatStringsSep " and " systems} only";
  flake = if builtins.elem system systems then forSystem system else throw unsupported;
  native = flake.native;
  table = flake.settings.networks;

  # The address and the public key of the binary cache: the lines
  # "url ADDRESS" and "key KEY" of containers/pod/nix-cache.
  cache =
    let
      lines = lib.splitString "\n" (builtins.readFile nixCache);
      matches = builtins.filter (m: m != null) (map (builtins.match "(url|key) +([^ ]+) *") lines);
      fields = builtins.listToAttrs (map (m: lib.nameValuePair (lib.head m) (lib.last m)) matches);
      field = name: fields.${name} or (throw "containers/pod/nix-cache has no line ${name}");
    in { url = field "url"; key = field "key"; };

  # The units of one network that run here, as NixOS's options of
  # systemd.services: each section of nix/native.nix as it is.
  unitsOf = net: n:
    let
      row = table.${net};
      all = native.units {
        inherit net;
        inherit (n) port socket;
        bin = {
          store = lib.getExe' cfg.package "haskoin-store";
          valkey = lib.getExe' cfg.valkeyPackage "valkey-server";
          node = "${n.node.package}/bin/bitcoind";
        };
        conf.valkey = native.valkeyConf net;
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
      port = mkOption {
        type = types.port;
        default = table.${name}.api or 3000;
        defaultText = "the network's port of containers/pod/networks";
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
          defaultText = "the flake's Bitcoin Core or Bitcoin Cash Node, by the network's chain";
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
      example = { btc = { }; bchreg.socket = true; };
      description = ''
        The networks that run here, by the names of containers/pod/networks
        (btc, bch, btctest4, bchtest4, btcreg, bchreg), each with its options.
      '';
    };
    package = mkOption {
      type = types.package;
      default = flake.haskoin-store;
      defaultText = "the store of this flake, for the machine's system";
      description = "The store.";
    };
    valkeyPackage = mkOption {
      type = types.package;
      default = flake.valkey;
      defaultText = "the Valkey of this flake's nixpkgs";
      description = "The Valkey of the networks that run one.";
    };
    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Open the peer ports of the nodes that run here, on the networks whose
        nodes listen on every interface. Never the store's API port: put that
        in networking.firewall.allowedTCPPorts.
      '';
    };
    binaryCache.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Add the binary cache of haskoin-store (containers/pod/nix-cache) to the
        machine's Nix, so that a rebuild downloads the store and the nodes
        rather than compiles them. It takes effect from the next rebuild.
      '';
    };
  };

  config = lib.mkMerge [
  (lib.mkIf cfg.binaryCache.enable {
    nix.settings = {
      substituters = [ cache.url ];
      trusted-public-keys = [ cache.key ];
    };
  })
  (lib.mkIf (cfg.networks != { }) {
    assertions = [
      {
        assertion = builtins.elem system systems;
        message = unsupported;
      }
    ] ++ lib.concatLists (lib.mapAttrsToList (net: n: let at = "services.haskoin-store.networks.${net}"; in [
      {
        assertion = table ? ${net};
        message = "${at}: no such network in containers/pod/networks";
      }
      {
        # the pod of nixos-module.nix, when imported, would take the same
        # ports, data and names: one way for each network
        assertion = !(lib.attrByPath [ "services" "haskoin-store-pod" "networks" ] { } config ? ${net});
        message = "${at}: services.haskoin-store-pod.networks.${net} runs the same network as a pod; choose one";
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
    ]) cfg.networks);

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
        // lib.optionalAttrs n.node.enable { nodeConf = nodeConfOf net n; })) cfg.networks));

    systemd.services = lib.mkMerge (lib.mapAttrsToList unitsOf cfg.networks);
    systemd.targets = lib.mapAttrs' (net: _: lib.nameValuePair "haskoin-${net}" {
      description = "haskoin-store on ${native.title table.${net}}";
      wantedBy = [ "multi-user.target" ];
    }) cfg.networks;

    # the store's program, for the administrator (haskoin-store --help)
    environment.systemPackages = [ cfg.package ];

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall
      (lib.mapAttrsToList (net: _: table.${net}.peers)
        (lib.filterAttrs (net: n: table.${net}.public && n.node.enable) cfg.networks));
  })
  ];
}
