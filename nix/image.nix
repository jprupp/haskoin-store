# The one image of the Podman pods, ghcr.io/jprupp/haskoin-store, for
# every network (docs/pod.md): the store, Bitcoin Core, Bitcoin Cash Node,
# Valkey, the CA certificates, and the settings of every network that
# nix/settings.nix writes. The image has no entry point: each container of
# a pod picks its program and its network's file by its Exec= line
# (quadlet/NET/).
#
# Both nodes name their programs bitcoind and bitcoin-cli, so the image
# links them under the chain's name: bitcoind-btc and bitcoin-cli-btc for
# Bitcoin Core, bitcoind-bch and bitcoin-cli-bch for Bitcoin Cash Node.
#
# Every program runs as the user haskoin, uid and gid 1001, which owns the
# folders where the pod mounts its volumes: Podman gives a new volume the
# owner of the folder it is mounted on, so the same files serve a user and
# root with no user namespace and no :U.
#
# A stream: the result is a script that writes the image's archive to its
# output (`podman load`, `skopeo copy docker-archive:/dev/stdin ...`), so the
# archive is never kept in the Nix store. Each package of the closure is a
# layer of its own, which an update downloads only when it changed.
{ lib, dockerTools, runCommand, cacert, settings, haskoin-store, valkey, bitcoind, bitcoin-cash-node, revision }:

let
  uid = "1001";

  # the two programs of each node that the pods run, under the chain's name
  nodes = runCommand "haskoin-image-nodes" { } ''
    mkdir -p $out/bin
    ln -s ${bitcoind}/bin/bitcoind $out/bin/bitcoind-btc
    ln -s ${bitcoind}/bin/bitcoin-cli $out/bin/bitcoin-cli-btc
    ln -s ${bitcoin-cash-node}/bin/bitcoind $out/bin/bitcoind-bch
    ln -s ${bitcoin-cash-node}/bin/bitcoin-cli $out/bin/bitcoin-cli-bch
  '';

  # The node's file of each network, with ZeroMQ on the pod's volume of
  # sockets (Bitcoin Core writes unix:PATH, Bitcoin Cash Node ipc://PATH;
  # the store takes both), and Valkey's, on a socket there and no port.
  # The node's RPC keeps its defaults: the network's port, on the pod's
  # loopback, behind the cookie.
  zmqSocket = "/sockets/zmq.sock";
  nodeConf = n:
    let at = if n.chain == "btc" then "unix:${zmqSocket}" else "ipc://${zmqSocket}";
    in settings.nodeConfWith n (lib.listToAttrs (map (t: lib.nameValuePair "zmqpub${t}" at) n.topics));
  valkeyConf = settings.valkeyConfWith {
    port = 0;
    unixsocket = "/sockets/valkey.sock";
    # the store, its one client, runs as the same user
    unixsocketperm = 700;
  };
  copies = lib.concatStrings (lib.mapAttrsToList (net: n: ''
    mkdir -p etc/haskoin/${net}
    cp ${nodeConf n} etc/haskoin/${net}/bitcoin.conf
  '') settings.networks);
in
dockerTools.streamLayeredImage {
  name = "ghcr.io/jprupp/haskoin-store";
  tag = haskoin-store.version;
  contents = [ haskoin-store valkey nodes cacert ];
  # The last layer: the files of the networks, the user and its folders.
  # The node's data folder is the user's ~/.bitcoin, where the store and
  # bitcoin-cli look for it; the store's is ~/.haskoin-store; /sockets
  # holds the sockets of Valkey and ZeroMQ.
  fakeRootCommands = ''
    ${copies}
    cp ${valkeyConf} etc/haskoin/valkey.conf
    chmod -R a+rX,a-w etc/haskoin
    echo 'root:x:0:0::/:/bin/false' > etc/passwd
    echo 'haskoin:x:${uid}:${uid}::/home/haskoin:/bin/false' >> etc/passwd
    echo 'root:x:0:' > etc/group
    echo 'haskoin:x:${uid}:' >> etc/group
    mkdir -p home/haskoin/.bitcoin home/haskoin/.haskoin-store sockets
    chown -R ${uid}:${uid} home/haskoin sockets
    chmod 700 home/haskoin/.bitcoin home/haskoin/.haskoin-store sockets
  '';
  config = {
    User = "${uid}:${uid}";
    WorkingDir = "/home/haskoin";
    Env = [
      "PATH=/bin"
      "HOME=/home/haskoin"
      "LANG=C.UTF-8"
      "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
    ];
    # The store stops cleanly on an interrupt, which GHC turns into an
    # exception that unwinds the program; the nodes and Valkey do too.
    StopSignal = "SIGINT";
    Labels = {
      # ghcr.io links the published image to its repository by this
      "org.opencontainers.image.source" = "https://github.com/jprupp/haskoin-store";
      "org.opencontainers.image.revision" = revision;
      "org.opencontainers.image.version" = haskoin-store.version;
      "org.opencontainers.image.licenses" = "MIT";
      "org.opencontainers.image.title" = "haskoin-store";
    };
  };
}
