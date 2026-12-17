# The test nixos-native of scripts/release-tests (docs/testing.md): the
# NixOS module of the flake (nix/nixos-native.nix), the store, its node and
# Valkey as services of the machine with no pod, in a virtual machine of
# NixOS 26.11, made and driven by NixOS's own test framework from the
# machine's Nix, built and run by nixos_vm.py.
#
# The machine has regtest of Bitcoin, from one line of its configuration.
# The test proves, in order (nixos-native.py):
#
#   1. The three services and their target run as haskoin-store; 101
#      blocks mined make the store healthy (/health) and a block more
#      reaches it (/block/best). The API, the node's RPC and its peers'
#      port are on 127.0.0.1 alone, Valkey and ZeroMQ on Unix sockets.
#   2. After a reboot all is back by itself, at the same height.
#   3. Layout 2: a Redis elsewhere (a Valkey of nixpkgs on a port, the
#      specialisation redis): no Valkey of the module runs, and the store
#      is healthy at the same height, its keys in the other Valkey.
#   4. Layout 3: the store alone (the specialisation alone), following a
#      node that the module does not run, by its RPC URL, its ZeroMQ on a
#      port and its blocks folder, with the Redis of 3: healthy at that
#      node's height.
#   5. The module's lines removed (the specialisation removed) and a
#      switch: everything stops, and the data stays.
#   6. Listed without enable, a network starts nothing (by evaluation).
{ flake }:

let
  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
  bitcoind = flake.packages.x86_64-linux.bitcoind;
  # the node of layout 3, which the module does not run: another data
  # folder, other ports, ZeroMQ on a port, a user and a password
  external = pkgs.writeText "external-bitcoin.conf" ''
    regtest=1
    [regtest]
    server=1
    listen=0
    rpcport=18600
    rpcuser=haskoin
    rpcpassword=test-only
    coinstatsindex=1
    disablewallet=1
    zmqpubhashblock=tcp://127.0.0.1:28600
    zmqpubsequence=tcp://127.0.0.1:28600
  '';
  # 6. (at evaluation) a network that is listed without enable has no units
  listed = (flake.inputs.nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [ flake.nixosModules.default {
      services.haskoin-store.networks.btcreg = { };
      boot.loader.grub.enable = false;
      fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
      system.stateVersion = "26.11";
    } ];
  }).config.systemd.services;
  guard =
    if !(listed ? haskoin-btcreg-store) then true
    else throw "nixos-native: a network without enable starts services";
in
assert guard;
pkgs.testers.runNixOSTest {
  name = "haskoin-store-nixos-native";

  nodes.machine = { lib, ... }: {
    imports = [ flake.nixosModules.default ];

    # the one line of a user's configuration
    services.haskoin-store.networks.btcreg.enable = true;

    virtualisation.memorySize = 4096;
    virtualisation.cores = 4;
    virtualisation.diskSize = 4096;
    environment.systemPackages = [ pkgs.curl pkgs.jq pkgs.valkey bitcoind ];

    specialisation.redis.configuration = {
      services.redis.package = pkgs.valkey;
      services.redis.servers.elsewhere = {
        enable = true;
        port = 6379;
        bind = "127.0.0.1";
        # what the store asks of a Redis it shares: a bound, and eviction of
        # the keys that expire only
        settings = {
          maxmemory = "256mb";
          maxmemory-policy = "volatile-lru";
        };
      };
      # the module orders the store after its own Valkey only; one that
      # starts before this Redis exits and is restarted, and a switch that
      # sees it exit fails
      systemd.services.haskoin-btcreg-store.after = [ "redis-elsewhere.service" ];
      services.haskoin-store.networks.btcreg.redis = "redis://127.0.0.1:6379";
    };
    specialisation.alone.configuration = {
      services.redis.package = pkgs.valkey;
      services.redis.servers.elsewhere = {
        enable = true;
        port = 6379;
        bind = "127.0.0.1";
        # what the store asks of a Redis it shares: a bound, and eviction of
        # the keys that expire only
        settings = {
          maxmemory = "256mb";
          maxmemory-policy = "volatile-lru";
        };
      };
      # the module orders the store after its own Valkey only; one that
      # starts before this Redis exits and is restarted, and a switch that
      # sees it exit fails
      systemd.services.haskoin-btcreg-store.after = [ "redis-elsewhere.service" ];
      # as user haskoin-store, so that the store reads its block files,
      # which the node makes readable by their owner alone
      systemd.services.external-node = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          User = "haskoin-store";
          StateDirectory = "external-node";
          ExecStart = "${bitcoind}/bin/bitcoind -conf=${external} -datadir=/var/lib/external-node";
        };
      };
      services.haskoin-store.networks.btcreg = {
        enable = true;
        redis = "redis://127.0.0.1:6379";
        node.rpc = "http://haskoin:test-only@127.0.0.1:18600/";
        node.blocks = "/var/lib/external-node/regtest/blocks";
      };
    };
    specialisation.removed.configuration = {
      services.haskoin-store.networks = lib.mkForce { };
    };
  };

  testScript = ''
    EXTERNAL_CONF = "${external}"
  '' + builtins.readFile ./nixos-native.py;
}
