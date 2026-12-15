# The settings of the programs of a pod, as data: for each network of the
# pods' table (nix/networks), the configuration file of its
# node, that of its Valkey and the environment of its store. Each file is
# rendered by a formatter of nixpkgs, never written by hand, so that a
# value is said once and reaches every file that needs it. nix/image.nix
# puts them in the pod image; the units of the pod give a program
# nothing but the path of its file and its data folder.
#
# The table is read from nix/networks, which the pod files
# reads too for the ports that the pod publishes: one table for both, so
# that the port on which a node listens for peers is the port that its
# pod publishes.
#
# The node has on what the store needs of it and what a plain full node
# of the network has, and nothing else (README, "What the pod's node has
# on, and off"). Off is said even where it is the node's default, so that
# a new default of a new node changes nothing.
{ lib, formats }:

let
  # The rows of the table, by the store's name of the network: chain,
  # flag and the node's peer port are what the files need; the ports of
  # the machine are the pod's, which the pod files reads from the table
  # and the services of the machine (nix/nixos-native.nix) from here.
  rows = lib.filter (l: l != "" && !(lib.hasPrefix "#" l))
    (lib.splitString "\n" (builtins.readFile ./networks));
  row = l:
    let
      f = lib.filter (w: w != "") (lib.splitString " " l);
      at = builtins.elemAt f;
      flag = at 2;
    in lib.nameValuePair (at 0) {
      name = at 0;
      chain = at 1;
      # the option that chooses the network in bitcoin.conf, or null on main
      choose = if flag == "-" then null else lib.removePrefix "-" flag;
      peers = lib.toInt (at 3);
      rpc = lib.toInt (at 4);
      rpcInside = lib.toInt (at 5);
      api = lib.toInt (at 6);
      public = at 7 == "yes";
    };
  networks = lib.listToAttrs (map row rows);

  # What differs between the two nodes, whatever the network. Each option
  # as bitcoind -help -help-debug of the pinned versions of the nodes names
  # it: an option that a node does not know stops it.
  chains = {
    btc = {
      node = "Bitcoin Core";
      # the topics that the store reads (README, "The node")
      topics = [ "hashblock" "sequence" ];
      # what a store needs that is not the node's default
      needs = { };
      # the section of bitcoin.conf of a network, by its option
      sections = { testnet4 = "testnet4"; regtest = "regtest"; };
      # off: the mapping of the port on the router (NAT-PMP and PCP), which
      # would open a port of the owner's network without asking; Tor's
      # onion service (and with it the probe of Tor's control port every
      # few seconds), I2P and CJDNS, which a pod has none of; the REST
      # interface; the indexes that the store does not read; Bloom filters
      # and block filters served to peers, which light wallets use
      off = {
        natpmp = false;
        listenonion = false;
        i2pacceptincoming = false;
        cjdnsreachable = false;
        rest = false;
        txindex = false;
        blockfilterindex = false;
        txospenderindex = false;
        peerbloomfilters = false;
        peerblockfilters = false;
      };
    };
    bch = {
      node = "Bitcoin Cash Node";
      topics = [ "hashblock" "hashtx" "hashds" ];
      # its proofs of double spends, whose message the store reads
      needs = { doublespendproof = true; };
      # Bitcoin Cash Node names testnet4's section [test4]
      sections = { testnet4 = "test4"; regtest = "regtest"; };
      # it has no I2P, CJDNS, block filters or index of spenders, and has
      # UPnP (compiled out of the flake's build, but the option is known)
      off = {
        natpmp = false;
        upnp = false;
        listenonion = false;
        rest = false;
        txindex = false;
        peerbloomfilters = false;
      };
    };
  };

  # Both nodes read a boolean as a number: "true" would be read as 0, off.
  nodeValue = v:
    if v == true then "1"
    else if v == false then "0"
    else lib.generators.mkValueStringDefault { } v;
  nodeFormat = formats.iniWithGlobalSection {
    mkKeyValue = lib.generators.mkKeyValueDefault { mkValueString = nodeValue; } "=";
  };

  # The node's bitcoin.conf: the option that chooses the network in the
  # default section, and every other option in the network's section,
  # where both nodes read them (Bitcoin Core refuses port and the like
  # outside it on any network but main). The RPC is left to its defaults:
  # the network's port, on the pod's loopback alone, behind the cookie,
  # where the store and bitcoin-cli find it.
  nodeSettings = n:
    let
      c = chains.${n.chain};
      section = if n.choose == null then "main" else c.sections.${n.choose};
      # ZeroMQ on the pod's loopback, at a port that no network of either
      # node uses; the store asks the node for its addresses
      zmq = lib.listToAttrs (map (t: lib.nameValuePair "zmqpub${t}" "tcp://127.0.0.1:28330") c.topics);
    in {
      globalSection = lib.optionalAttrs (n.choose != null) { ${n.choose} = true; };
      sections.${section} = {
        server = true;
        # peers, at the port that the pod publishes, which the node tells
        # its peers; a node that publishes none gives
        # listen = false with the network
        listen = n.listen or true;
        port = n.peers;
        # the store's bootstrap checks its coins against this index
        coinstatsindex = true;
        # the store needs no wallet
        disablewallet = true;
        # the log to the container's output, which the journal keeps
        printtoconsole = true;
      } // zmq // c.needs // c.off;
    };

  # Valkey's valkey.conf: on the pod's loopback, at the port where the
  # store looks with no setting, and nothing kept on disk. What the store
  # keeps in Valkey is rebuilt from the node and the store when Valkey
  # starts empty, while a snapshot of an older state could make the store
  # answer from behind what it already showed (README, "Where the data
  # is"). Valkey tells systemd when it is ready.
  valkeyFormat = formats.keyValue {
    mkKeyValue = lib.generators.mkKeyValueDefault {
      mkValueString = v:
        if v == true then "yes"
        else if v == false then "no"
        else lib.generators.mkValueStringDefault { } v;
    } " ";
  };
  valkeySettings = {
    bind = "127.0.0.1";
    port = 6379;
    protected-mode = true;
    supervised = "systemd";
    daemonize = false;
    appendonly = false;
    # an empty list of snapshot points: no snapshot ever
    save = ''""'';
    # the log to standard output, which the journal keeps
    logfile = ''""'';
    # the image is read only; Valkey writes nothing here
    dir = "/tmp";
    # The memory of the data, and what goes when it is full: only the
    # entries of the store's xpub cache, which alone have an expiry. The
    # shared mempool has none, so it is never evicted. The store refuses a
    # Valkey that has neither line. The pod's drop-in and the NixOS option
    # valkey.maxmemory change the size (docs/pod.md, docs/nixos.md).
    maxmemory = "2gb";
    maxmemory-policy = "volatile-lru";
  };

  # The store's environment, the image's: its network. It finds the node
  # and Valkey where it looks on any machine (README, "Running"): the
  # node's data folder is mounted at its ~/.bitcoin, and Valkey answers on
  # port 6379 of the pod.
  storeSettings = n: { NET = n.name; };
in
{
  networks = lib.mapAttrs (_: n: n // { inherit (chains.${n.chain}) node topics; }) networks;

  # The files of a network, each a file of the Nix store, and the store's
  # environment as a list of NAME=value, as an image's configuration has it.
  nodeConf = n: nodeFormat.generate "haskoin-${n.name}-bitcoin.conf" (nodeSettings n);
  valkeyConf = valkeyFormat.generate "haskoin-valkey.conf" valkeySettings;

  # The same files with options changed or added, for the services of
  # the machine that nix/nixos-native.nix describes, where several networks
  # share one machine and its ports: `extra` goes into the network's
  # section of bitcoin.conf, over what is there, and into valkey.conf.
  nodeConfWith = n: extra: nodeFormat.generate "haskoin-${n.name}-bitcoin.conf"
    (let s = nodeSettings n; in s // { sections = lib.mapAttrs (_: v: v // extra) s.sections; });
  valkeyConfWith = extra: valkeyFormat.generate "haskoin-valkey.conf" (valkeySettings // extra);
  storeEnv = n: lib.mapAttrsToList (k: v: "${k}=${v}") (storeSettings n);
}
