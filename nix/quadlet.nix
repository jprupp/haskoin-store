# The Quadlet files of the pods, from nix/networks, in two sets that
# scripts/generate-quadlet writes and the repository keeps. The flake's
# check quadlet-generated fails when the files there differ from these.
#
# quadlet/NET/: the pod of the one-line installer (docs/pod.md). One set
# serves a user (rootless Podman) and root alike: pasta gives the pod the
# machine's IPv4 and IPv6, and every program of the image runs as its user
# 1001, which owns the folders where the volumes are mounted.
#
# packaging/quadlet/: the units of the distribution packages
# (docs/packages.md). One folder for each package, holding what the package
# puts in /usr/share/containers/systemd/:
#
#   haskoin-store-container/      the image, loaded from the package's
#                                 archive; @VERSION@ is the package's
#                                 version, written by packaging/build
#   NET/haskoin-store-NET/        the pod, the store and its two volumes
#   NET/haskoin-store-valkey-NET/ Valkey, and the store's drop-in for it
#   NET/haskoin-store-bitcoind-NET/  the node, its volume, and the drop-ins
#                                 of the store and the pod for it
#   NET/boot/                     the pod's start at boot: in the .deb of
#                                 haskoin-store-NET only
#
# The store's package alone names no node and no Valkey: the other two
# packages, or the administrator's drop-ins, wire them in. The packaged pod
# is on Podman's bridge (a pod of the machine cannot use pasta), and
# upgrades come from the package manager, not the registry. Every key is
# one that Podman 5.4 knows (Debian stable's).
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

  packagedHeader = ''
    # Written by scripts/generate-quadlet from nix/networks: do not edit.
    # haskoin-store's distribution packages, docs/packages.md.
  '';

  # regtest is a chain of this machine alone: its ports on 127.0.0.1
  public = n: port: if n.public then "${toString port}" else "127.0.0.1:${toString port}";
  conf = net: "/etc/haskoin/${net}/bitcoin.conf";
  datadir = "/home/haskoin/.bitcoin";

  # The lines of each container, below its ContainerName=; `images` is the
  # Image= line and what goes with it, `u` the names of the units.
  securing = ''
    ReadOnly=true
    NoNewPrivileges=true
    DropCapability=all
  '';
  containerHead = { images, pod }: images + ''
    Pod=${pod}.pod
  '' + securing;

  nodeBody = net: n: u:
    let cli = ''["bitcoin-cli-${n.chain}", "-conf=${conf net}", "-datadir=${datadir}", "getrpcinfo"]'';
    in ''
      Volume=${u.nodeVolume}.volume:${datadir}
      Volume=${u.sockets}.volume:/sockets
      Exec=bitcoind-${n.chain} -conf=${conf net} -datadir=${datadir}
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

  valkeyBody = u: ''
    Volume=${u.sockets}.volume:/sockets
    # on a socket of /sockets, nothing kept on disk; it tells systemd when it is ready
    Exec=valkey-server /etc/haskoin/valkey.conf
    Notify=true

    [Service]
    Restart=always
    RestartSec=5s
    # the first start may pull the image
    TimeoutStartSec=900
  '';

  # `wiring`: the node's volume and Valkey's socket, in the script's pod
  storeBody = net: u: wiring: ''
    Volume=${u.storeVolume}.volume:/home/haskoin/.haskoin-store
    Volume=${u.sockets}.volume:/sockets
  '' + wiring + ''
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

  volume = h: t: what: v: h + ''

    [Unit]
    Description=haskoin-store on ${t}: ${what}

    [Volume]
    VolumeName=${v}
  '';

  # The pod of the one-line installer, quadlet/NET/.
  filesOf = net: n:
    let
      name = "haskoin-${net}";
      t = title n;
      u = {
        nodeVolume = "${name}-node";
        storeVolume = "${name}-store";
        sockets = "${name}-sockets";
      };
      head = containerHead {
        images = ''
          Image=${image}
          AutoUpdate=registry
        '';
        pod = name;
      };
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
        PublishPort=${public n n.peers}:${toString n.peers}
        PublishPort=${public n n.api}:3000
        PublishPort=127.0.0.1:${toString n.rpc}:${toString n.rpcInside}

        [Install]
        WantedBy=default.target
      '';

      "${name}-node.container" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: ${n.node}

        [Container]
        ContainerName=${name}-node
      '' + head + nodeBody net n u;

      "${name}-valkey.container" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: Valkey

        [Container]
        ContainerName=${name}-valkey
      '' + head + valkeyBody u;

      "${name}-store.container" = header + ''

        [Unit]
        Description=haskoin-store on ${t}: the store
        # wanted, not required: a fleet may give the store an outside Valkey,
        # or another machine's node (docs/fleet.md); the store waits for both
        Wants=${name}-node.service ${name}-valkey.service
        After=${name}-node.service ${name}-valkey.service

        [Container]
        ContainerName=${name}-store
      '' + head + ''
        # the node's files and its cookie, read only
        Volume=${u.nodeVolume}.volume:${datadir}:ro
      '' + storeBody net u ''
        Environment=REDIS_URL=unix:/sockets/valkey.sock
      '';

      "${name}-node.volume" = volume header t "the node's data" u.nodeVolume;
      "${name}-store.volume" = volume header t "the store's database" u.storeVolume;
      "${name}-sockets.volume" = volume header t "the sockets of Valkey and ZeroMQ" u.sockets;
    };

  files = lib.mapAttrs filesOf settings.networks;

  # The units of the packages, packaging/quadlet/: a path under that folder
  # and its text. The names of units, containers and volumes are those of
  # the packages, and none is a name of the script's pod.
  packagedOf = net: n:
    let
      store = "haskoin-store-${net}";
      valkey = "haskoin-store-valkey-${net}";
      bitcoind = "haskoin-store-bitcoind-${net}";
      t = title n;
      u = {
        nodeVolume = bitcoind;
        storeVolume = store;
        sockets = "${store}-sockets";
      };
      h = packagedHeader;
      head = containerHead {
        images = ''
          Image=haskoin-store.image
        '';
        pod = store;
      };
      at = pkg: f: "${net}/${pkg}/${f}";
    in {
      ${at store "${store}.pod"} = h + ''

        [Unit]
        Description=haskoin-store on ${t}: the pod

        [Pod]
        PodName=${store}-pod
        # the store's HTTP API (3000 inside); the node's package adds its ports
        PublishPort=${public n n.api}:3000
      '';

      ${at store "${store}.container"} = h + ''

        [Unit]
        Description=haskoin-store on ${t}: the store

        [Container]
        ContainerName=${store}
      '' + head + storeBody net u "";

      ${at store "${store}.volume"} = volume h t "the store's database" u.storeVolume;
      ${at store "${u.sockets}.volume"} = volume h t "the sockets of Valkey and ZeroMQ" u.sockets;

      ${at "boot" "${store}.pod.d/10-boot.conf"} = h + ''
        # The pod starts at boot. An empty file of this name in
        # /etc/containers/systemd/${store}.pod.d/ turns that off.

        [Install]
        WantedBy=multi-user.target
      '';

      ${at valkey "${valkey}.container"} = h + ''

        [Unit]
        Description=haskoin-store on ${t}: Valkey

        [Container]
        ContainerName=${valkey}
      '' + head + valkeyBody u;

      ${at valkey "${store}.container.d/50-valkey.conf"} = h + ''
        # The store uses the pod's Valkey.

        [Unit]
        Wants=${valkey}.service
        After=${valkey}.service

        [Container]
        Environment=REDIS_URL=unix:/sockets/valkey.sock
      '';

      ${at bitcoind "${bitcoind}.container"} = h + ''

        [Unit]
        Description=haskoin-store on ${t}: ${n.node}

        [Container]
        ContainerName=${bitcoind}
      '' + head + nodeBody net n u;

      ${at bitcoind "${bitcoind}.volume"} = volume h t "the node's data" u.nodeVolume;

      ${at bitcoind "${store}.container.d/50-bitcoind.conf"} = h + ''
        # The store uses the pod's node: its files and its cookie, read only.

        [Unit]
        Wants=${bitcoind}.service
        After=${bitcoind}.service

        [Container]
        Volume=${u.nodeVolume}.volume:${datadir}:ro
      '';

      ${at bitcoind "${store}.pod.d/50-bitcoind.conf"} = h + ''
        # the node's peers, and its RPC on 127.0.0.1

        [Pod]
        PublishPort=${public n n.peers}:${toString n.peers}
        PublishPort=127.0.0.1:${toString n.rpc}:${toString n.rpcInside}
      '';
    };

  packaged = {
    "haskoin-store-container/haskoin-store.image" = packagedHeader + ''

      [Unit]
      Description=haskoin-store: the image of the packages

      [Image]
      Image=oci-archive:/usr/lib/haskoin-store/image.tar
      ImageTag=localhost/haskoin-store:@VERSION@

      [Service]
      # importing the archive at boot on a slow disk
      TimeoutStartSec=900
    '';
  } // lib.concatMapAttrs packagedOf settings.networks;

  # a folder of the files of an attribute set of paths and texts
  folderOf = drvName: paths: runCommand drvName { } (lib.concatStrings (lib.mapAttrsToList (p: text: ''
    mkdir -p "$(dirname $out/${p})"
    cp ${builtins.toFile (baseNameOf p) text} $out/${p}
  '') paths));
in
{
  inherit files packaged;
  # quadlet/NET/FILE for every network
  folder = folderOf "haskoin-quadlet"
    (lib.concatMapAttrs (net: fs: lib.mapAttrs' (f: lib.nameValuePair "${net}/${f}") fs) files);
  # packaging/quadlet/
  packagedFolder = folderOf "haskoin-store-packaged-quadlet" packaged;
}
