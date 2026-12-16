# The Quadlet files of the pods, one folder for each network of
# nix/networks: the text that scripts/generate-quadlet writes into
# quadlet/NET/, which the repository keeps. The flake's check
# quadlet-generated fails when the files there differ from these.
#
# One set serves a user (rootless Podman) and root alike (docs/pod.md):
# pasta gives the pod the machine's IPv4 and IPv6, and every program of the
# image runs as its user 1001, which owns the folders where the volumes
# are mounted.
{ lib, runCommand, settings }:

let
  image = "ghcr.io/jprupp/haskoin-store:3";

  title = n:
    let chain = if n.chain == "btc" then "Bitcoin" else "Bitcoin Cash";
    in if n.choose == null then chain else "${chain} ${n.choose}";

  header = ''
    # Written by scripts/generate-quadlet from nix/networks: do not edit.
    # haskoin-store's pod, docs/pod.md.
  '';

  filesOf = net: n:
    let
      name = "haskoin-${net}";
      t = title n;
      # regtest is a chain of this machine alone: its ports on 127.0.0.1
      public = port: if n.public then "${toString port}" else "127.0.0.1:${toString port}";
      conf = "/etc/haskoin/${net}/bitcoin.conf";
      datadir = "/home/haskoin/.bitcoin";
      cli = ''["bitcoin-cli-${n.chain}", "-conf=${conf}", "-datadir=${datadir}", "getrpcinfo"]'';
      # what every container has
      common = ''
        Image=${image}
        AutoUpdate=registry
        Pod=${name}.pod
        ReadOnly=true
        NoNewPrivileges=true
        DropCapability=all
      '';
    in {
      "${name}.pod" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: the pod

        [Pod]
        PodName=${name}
        # The machine's IPv4 and IPv6. A connection to a port published on
        # 127.0.0.1 arrives on the pod's loopback, where the node's RPC listens.
        Network=pasta:--host-lo-to-ns-lo
        # the node's peers, the store's HTTP API (3000 inside), the node's RPC
        PublishPort=${public n.peers}:${toString n.peers}
        PublishPort=${public n.api}:3000
        PublishPort=127.0.0.1:${toString n.rpc}:${toString n.rpcInside}

        [Install]
        WantedBy=default.target
      '';

      "${name}-node.container" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: ${n.node}

        [Container]
        ContainerName=${name}-node
      '' + common + ''
        Volume=${name}-node.volume:${datadir}
        Volume=${name}-sockets.volume:/sockets
        Exec=bitcoind-${n.chain} -conf=${conf} -datadir=${datadir}
        # ready when its RPC answers; the store starts after that
        HealthStartupCmd=${cli}
        HealthStartupInterval=2s
        HealthCmd=${cli}
        HealthInterval=5m
        Notify=healthy
        # the node writes its caches when it stops: as long as Bitcoin Core's own unit gives it
        StopTimeout=600

        [Service]
        Restart=always
        RestartSec=5s
        # loading the index of the blocks takes minutes on a large chain
        TimeoutStartSec=infinity
        TimeoutStopSec=630
      '';

      "${name}-valkey.container" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: Valkey

        [Container]
        ContainerName=${name}-valkey
      '' + common + ''
        Volume=${name}-sockets.volume:/sockets
        # on a socket of /sockets, nothing kept on disk; it tells systemd when it is ready
        Exec=valkey-server /etc/haskoin/valkey.conf
        Notify=true

        [Service]
        Restart=always
        RestartSec=5s
        # the first start may pull the image
        TimeoutStartSec=900
      '';

      "${name}-store.container" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: the store
        # wanted, not required: a fleet may give the store an outside Valkey,
        # or another machine's node (docs/fleet.md); the store waits for both
        Wants=${name}-node.service ${name}-valkey.service
        After=${name}-node.service ${name}-valkey.service

        [Container]
        ContainerName=${name}-store
      '' + common + ''
        # the node's files and its cookie, read only
        Volume=${name}-node.volume:${datadir}:ro
        Volume=${name}-store.volume:/home/haskoin/.haskoin-store
        Volume=${name}-sockets.volume:/sockets
        Environment=REDIS_URL=unix:/sockets/valkey.sock
        # an update that changes the database's layout builds it again from
        # the node's files, instead of being rolled back (docs/pod.md)
        Environment=REPLACE_OLD_DATABASE=true
        Exec=haskoin-store --net ${net}
        # ready once it has accepted its database, before any migration
        Notify=true

        [Service]
        Restart=always
        RestartSec=5s
        # 78: it refused its database, which only its operator can settle
        RestartPreventExitStatus=78
        # the first start may pull the image
        TimeoutStartSec=900
      '';

      "${name}-node.volume" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: the node's data

        [Volume]
        VolumeName=${name}-node
      '';

      "${name}-store.volume" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: the store's database

        [Volume]
        VolumeName=${name}-store
      '';

      "${name}-sockets.volume" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: the sockets of Valkey and ZeroMQ

        [Volume]
        VolumeName=${name}-sockets
      '';
    };

  files = lib.mapAttrs filesOf settings.networks;
in
{
  inherit files;
  # quadlet/NET/FILE for every network
  folder = runCommand "haskoin-quadlet" { } (lib.concatStrings (lib.mapAttrsToList (net: fs: ''
    mkdir -p $out/${net}
  '' + lib.concatStrings (lib.mapAttrsToList (f: text: ''
    cp ${builtins.toFile f text} $out/${net}/${f}
  '') fs)) files));
}
