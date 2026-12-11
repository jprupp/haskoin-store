# The pod of haskoin-store as a NixOS module: nixosModules.pod of the
# flake (docs/nixos.md). On NixOS a service is declared in the system's
# configuration, and nixos-rebuild puts it in place; containers/pod/install
# cannot write units there. A few lines give the same pod as the installer
# gives with --system elsewhere:
#
#   services.haskoin-store-pod.networks.btc = { };
#
# - the same image, nix/pod.nix of this flake, built by the rebuild in the
#   machine's own Nix store and loaded into the Podman of root: no builder
#   container, no second Nix store;
# - the same Quadlet units, written by containers/pod/install --units
#   --system from the same templates: one description of the pod, which
#   Haskoin.Store.QuadletSpec checks;
# - in the Podman of root, as units of the machine's systemd, on Podman's
#   bridge, the programs of the containers run as the system user
#   haskoin-store; started at boot and controlled with systemctl
#   haskoin-NETWORK, as with --system.
#
# What differs from the installer is around the pod, and is what NixOS does
# its own way: the user is a users.users option, with a fixed id, which
# the drop-in user.conf names; the units go to
# /etc/containers/systemd/haskoin-store/, a folder of environment.etc where
# Quadlet reads them; an upgrade is a new flake input and a rebuild, never
# a timer.
#
# A change of the image or the units reaches a running pod without
# stopping it first: haskoin-NETWORK-image.service, reloaded by the
# rebuild, loads the new image while the old pod runs, then restarts the
# pod (nix/nixos-pod-image). The volumes are never touched; removing a
# network stops its pod (its unit requires the image's, which the rebuild
# stops) and keeps its data in Podman's volumes.
#
# The flake gives this file its systems, the outputs of each (forSystem),
# the installer's files (podFiles) and containers/pod/nix-cache, the one
# home of the binary cache's address and key (nixCache).
{ systems, forSystem, podFiles, nixCache }:

{ config, lib, pkgs, ... }:

let
  cfg = config.services.haskoin-store-pod;
  inherit (lib) mkOption types;

  user = "haskoin-store";
  uid = toString cfg.uid;
  podman = config.virtualisation.podman.package;

  system = pkgs.stdenv.hostPlatform.system;
  unsupported = "services.haskoin-store-pod: the flake has outputs for ${lib.concatStringsSep " and " systems} only";
  flake = if builtins.elem system systems then forSystem system else throw unsupported;
  pods = flake.mkPods cfg.package;

  # The address and the public key of the binary cache, read from
  # containers/pod/nix-cache: its lines "url ADDRESS" and "key KEY".
  cache =
    let
      lines = lib.splitString "\n" (builtins.readFile nixCache);
      matches = builtins.filter (m: m != null) (map (builtins.match "(url|key) +([^ ]+) *") lines);
      fields = builtins.listToAttrs (map (m: lib.nameValuePair (lib.head m) (lib.last m)) matches);
      field = name: fields.${name} or (throw "containers/pod/nix-cache has no line ${name}");
    in { url = field "url"; key = field "key"; };
  table = (import ./settings.nix { inherit lib; formats = pkgs.formats; }).networks;

  # The units of one network, as the installer of the other systems writes
  # them for --system, with the drop-in of the user's ids (the module's
  # fixed ids in place of the installer's example), the drop-in that ties
  # the pod to its image's unit, and those that the options below make.
  units = net: n:
    let
      row = table.${net};
      name = "haskoin-${net}";
      at = if row.public then "" else "127.0.0.1:";
      # the ports that the pod publishes when the store's changes: the
      # node's two as in its .pod unit, then the store's unless it serves
      # on a socket
      ports = lib.concatStringsSep "\n" ([
        "PublishPort="
        "PublishPort=${at}${toString row.peers}:${toString row.peers}"
        "PublishPort=127.0.0.1:${toString row.rpc}:${toString row.rpcInside}"
      ] ++ lib.optional (!n.socket) "PublishPort=${at}${toString n.port}:3000");
      store = lib.optionalString (n.redis != null) ''
        [Container]
        Environment=REDIS_URL=${n.redis}
      '';
      # the folder of the socket, /run/haskoin-NETWORK, given to the user
      # of the container (U), as the volumes are
      socket = ''
        [Container]
        Environment=SOCKET=/run/haskoin-store/api.sock
        Volume=%t/${name}:/run/haskoin-store:z,U

        [Service]
        RuntimeDirectory=${name}
      '';
      ids = ''
        # The system user ${user}, as whom the programs of the containers run.
        [Container]
        User=${uid}
        Group=${uid}
      '';
      # the pod waits for its image, and stops when the image's unit stops
      # (a network removed); it keeps what it starts, for the image's unit
      # to compare (nix/nixos-pod-image)
      image = ''
        [Unit]
        Requires=${name}-image.service
        After=${name}-image.service

        [Service]
        ExecStartPre=${pkgs.coreutils}/bin/install -D -m 644 \
          /etc/haskoin-store-pod/${net} /run/haskoin-store-pod/${net}
      '';
      files = {
        "${name}-.container.d/user.conf" = ids;
        "${name}.pod.d/nixos.conf" = image;
      } // lib.optionalAttrs (n.redis != null) { "${name}-store.container.d/redis.conf" = store; }
        // lib.optionalAttrs n.socket { "${name}-store.container.d/socket.conf" = socket; }
        // lib.optionalAttrs (n.socket || n.port != row.api) { "${name}.pod.d/ports.conf" = "[Pod]\n${ports}\n"; }
        // n.dropIns;
      write = file: text: ''
        mkdir -p "$out/$(dirname ${lib.escapeShellArg file})"
        cp ${pkgs.writeText "dropin" text} "$out/"${lib.escapeShellArg file}
      '';
    in
    pkgs.runCommand "${name}-units" { nativeBuildInputs = [ pkgs.gawk pkgs.gnused pkgs.gnugrep ]; } ''
      bash ${podFiles}/install --units "$out" --system \
        ${lib.optionalString n.replaceOldDatabase "--replace-old-database"} ${net}
      ${lib.optionalString (n.redis != null) ''rm "$out/${name}-valkey.container"''}
      ${lib.concatStrings (lib.mapAttrsToList write files)}
    '';

  allUnits = pkgs.runCommand "haskoin-store-pod-units" { } ''
    mkdir -p $out
    ${lib.concatStrings (lib.mapAttrsToList (net: n: "cp -r ${units net n}/. $out/\n") cfg.networks)}
  '';

  # What a pod of the network is made of: its image and its units. The
  # pod keeps a copy of it while it runs, and the image's unit restarts the
  # pod when the two differ.
  generation = net: n: "image ${pods.${net}} ${pods.${net}.imageTag}\nunits ${units net n}\n";

  load = pkgs.writeShellApplication {
    name = "haskoin-pod-image";
    runtimeInputs = [ podman pkgs.coreutils pkgs.diffutils config.systemd.package ];
    text = builtins.readFile ./nixos-pod-image;
  };

  networkOptions = { name, ... }: {
    options = {
      port = mkOption {
        type = types.port;
        default = table.${name}.api or 3000;
        defaultText = "the network's port of containers/pod/networks";
        description = "The port of the machine on which the pod publishes the store's HTTP API.";
      };
      socket = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Serve the API on the Unix socket /run/haskoin-NETWORK/api.sock,
          of the user haskoin-store, rather than on a port.
        '';
      };
      redis = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "redis://redis.example.com:6379";
        description = ''
          The address of a Redis or Valkey of your own (REDIS_URL of the store),
          in place of the pod's own Valkey, which is then left out. null: the pod's.
        '';
      };
      replaceOldDatabase = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Let the store delete a database of an older version that no
          migration converts, and build it again from the node's files
          (install --replace-old-database).
        '';
      };
      dropIns = mkOption {
        type = types.attrsOf types.lines;
        default = { };
        example = { "haskoin-btc-node.container.d/rpcauth.conf" = "[Container]\nExec=..."; };
        description = ''
          Drop-ins of the pod's units, by their path in the unit folder: the
          drop-ins of the README, which the installer's users write in
          /etc/containers/systemd/.
        '';
      };
    };
  };
in
{
  options.services.haskoin-store-pod = {
    networks = mkOption {
      type = types.attrsOf (types.submodule networkOptions);
      default = { };
      example = { btc = { }; btcreg.socket = true; };
      description = ''
        The networks whose pods run, by the names of containers/pod/networks
        (btc, bch, btctest4, bchtest4, btcreg, bchreg), each with its options.
      '';
    };
    package = mkOption {
      type = types.package;
      default = flake.haskoin-store;
      defaultText = "the store of this flake, for the machine's system";
      description = "The store that the images hold.";
    };
    uid = mkOption {
      type = types.int;
      default = 391;
      description = ''
        The user and group id of haskoin-store, fixed: the drop-in of the pod's
        containers names it at the time of the build. Below 400, NixOS never
        gives it to a user of its own choice.
      '';
    };
    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Open the nodes' peer ports in the firewall, on the networks that
        publish them. It never opens the store's API port: to serve the API
        to other machines, put it in networking.firewall.allowedTCPPorts.
      '';
    };
    binaryCache.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Add the binary cache of haskoin-store (containers/pod/nix-cache) to the
        machine's Nix: its address to nix.settings.substituters and its key to
        nix.settings.trusted-public-keys, so that a rebuild downloads the
        store and the nodes rather than compiles them. Off, the module
        leaves nix.settings alone. It takes effect from the rebuild after the
        one that turns it on, as any setting of Nix.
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
        # aarch64-linux is offered untested (docs/nixos.md)
        assertion = builtins.elem system systems;
        message = unsupported;
      }
    ] ++ lib.mapAttrsToList (net: _: {
      assertion = table ? ${net};
      message = "services.haskoin-store-pod.networks.${net}: no such network in containers/pod/networks";
    }) cfg.networks
    # the services of nixos-native.nix, when imported, would take the same
    # ports, data and names: one way for each network
    ++ lib.mapAttrsToList (net: _: {
      assertion = !(lib.attrByPath [ "services" "haskoin-store" "networks" ] { } config ? ${net});
      message = "services.haskoin-store-pod.networks.${net}: services.haskoin-store.networks.${net} runs the same"
        + " network natively; choose one";
    }) cfg.networks
    ++ lib.concatLists (lib.mapAttrsToList (net: n: map (file: {
      assertion = lib.hasPrefix "haskoin-${net}" file && !(lib.hasInfix ".." file);
      message = "services.haskoin-store-pod.networks.${net}.dropIns: ${file} is not a drop-in of the pod";
    }) (lib.attrNames n.dropIns)) cfg.networks);

    virtualisation.podman.enable = true;

    users.users.${user} = {
      inherit (cfg) uid;
      isSystemUser = true;
      group = user;
      description = "haskoin-store pods (services.haskoin-store-pod)";
    };
    users.groups.${user}.gid = cfg.uid;

    environment.etc = {
      "containers/systemd/haskoin-store".source = allUnits;
    } // lib.mapAttrs' (net: n: lib.nameValuePair "haskoin-store-pod/${net}" { text = generation net n; })
      cfg.networks;

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall
      (lib.mapAttrsToList (net: _: table.${net}.peers) (lib.filterAttrs (net: _: table.${net}.public) cfg.networks));

    systemd.services = lib.mkMerge (lib.mapAttrsToList (net: n:
      let
        name = "haskoin-${net}";
      in {
        # The image, loaded into the Podman of root under the tag that
        # names its build and under :latest, which the units name; then
        # the pod started, at boot or when the network is new. Reloaded,
        # never restarted, by a rebuild that changes the image or the
        # units, while the pod runs: it loads the new image, then restarts
        # the pod if what it runs differs. The pod's service is Quadlet's,
        # which NixOS's switch does not see: it requires this unit, so the
        # rebuild that removes the network stops this unit and the pod.
        "${name}-image" = {
          description = "haskoin-store: the image of the pod ${name}";
          wantedBy = [ "multi-user.target" ];
          reloadTriggers = [ (generation net n) ];
          reloadIfChanged = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = [
              "${lib.getExe load} load ${net} ${pods.${net}} ${pods.${net}.imageTag}"
              "${lib.getExe load} start ${net}"
            ];
            ExecReload = [
              "${lib.getExe load} load ${net} ${pods.${net}} ${pods.${net}.imageTag}"
              "${lib.getExe load} restart ${net}"
            ];
          };
        };
      }) cfg.networks);
  })
  ];
}
