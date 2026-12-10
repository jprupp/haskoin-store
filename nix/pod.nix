# The image of each network's pod: the store, Valkey and the network's
# node, built by Nix, with the files that nix/settings.nix writes for that
# network. The pod's three containers run this one image, each its own
# program (containers/pod/units/): the image has no entry point.
#
# An image holds only what Nix built: no distribution, no shell, no
# package manager. Each package of its closure is a layer of its own, and
# a layer is known by its content, so the images of all the networks share
# their layers of packages, and Podman keeps each once: a network's own
# layer is the last, its small files. A second network costs its
# evaluation, that layer and a `podman load`, seconds.
#
# Each is a stream: the result is a script that writes the image's archive
# to its output, for `podman load`, so that the archive is never kept in
# the Nix store (containers/pod/install runs it).
{ lib, dockerTools, runCommand, settings, haskoin-store, valkey, nodes }:

let
  # The versions of the database that the release writes and opens
  # (containers/pod/database), as labels of every image: an upgrade from a
  # file reads them of the image that runs and of the new one, and refuses a
  # store that cannot open the database of the store before it.
  database = lib.listToAttrs (map
    (l: let f = lib.filter (w: w != "") (lib.splitString " " l); in lib.nameValuePair (builtins.elemAt f 0)
      (builtins.elemAt f 1))
    (lib.filter (l: l != "" && !(lib.hasPrefix "#" l))
      (lib.splitString "\n" (builtins.readFile ../containers/pod/database))));

  # Of each node, the two programs that the pod runs, bitcoind and
  # bitcoin-cli, and no other tool of its package.
  nodePrograms = lib.mapAttrs (chain: node: runCommand "pod-node-${chain}" { } ''
    mkdir -p $out/bin
    ln -s ${node}/bin/bitcoind ${node}/bin/bitcoin-cli $out/bin/
  '') nodes;

  image = n: dockerTools.streamLayeredImage {
    name = "localhost/haskoin-pod-${n.name}";
    # no tag given: Nix tags it with the hash of the image, and the
    # installer moves the tag that the units name once every image is in
    contents = [ haskoin-store valkey nodePrograms.${n.chain} ];
    # The last layer, the network's own. Its files, where the units name
    # them, copied rather than linked into the store: a layer is known by
    # what is under it too, so a layer of the network's below those of the
    # packages would make every layer above it the network's own.
    # The user of the node and of the store, 1001, as whom both run so
    # that the store reads the node's files (the node writes them readable
    # by their owner alone): real files, which Podman reads to find the
    # user's home. The two folders where the store looks with no setting,
    # and the node's data folder, are the user's, and so are the volumes
    # that Podman fills from them.
    fakeRootCommands = ''
      mkdir -p etc/haskoin home/haskoin/.bitcoin home/haskoin/.haskoin-store data
      cp ${settings.nodeConf n} etc/haskoin/bitcoin.conf
      cp ${settings.valkeyConf} etc/haskoin/valkey.conf
      chmod 444 etc/haskoin/*
      echo 'root:x:0:0::/:/bin/false' > etc/passwd
      echo 'haskoin:x:1001:1001::/home/haskoin:/bin/false' >> etc/passwd
      echo 'root:x:0:' > etc/group
      echo 'haskoin:x:1001:' >> etc/group
      chown -R 1001:1001 home/haskoin data
    '';
    config = {
      User = "1001:1001";
      WorkingDir = "/home/haskoin";
      # each program by its name: the contents are linked into /bin
      Env = [ "PATH=/bin" "HOME=/home/haskoin" "LANG=C.UTF-8" ] ++ settings.storeEnv n;
      # The store stops cleanly on an interrupt, which GHC turns into an
      # exception that unwinds the program; the node and Valkey stop
      # cleanly on it too.
      StopSignal = "SIGINT";
      # how the installer knows the images and what they hold
      Labels = {
        "org.haskoin.pod" = n.name;
        "org.haskoin.pod.version" = haskoin-store.version;
        "org.haskoin.pod.node" = "${n.node} ${nodes.${n.chain}.version}";
        "org.haskoin.pod.database.current" = database.current;
        "org.haskoin.pod.database.oldest" = database.oldest;
        # ghcr.io links the published image to its repository by this
        "org.opencontainers.image.source" = "https://github.com/jprupp/haskoin-store";
      };
    };
  };
in
lib.mapAttrs (_: image) settings.networks
