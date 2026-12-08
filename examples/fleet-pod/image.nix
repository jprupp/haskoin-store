# The image of the toy fleet (examples/fleet-pod/README.md): the store,
# Valkey, Bitcoin Core and nginx, built by Nix, with the files of each
# program written by Nix too. Every container of the example's pod runs
# this one image, each its own program (units/): the image has no entry
# point, as the image of the pod (nix/pod.nix), whose files it reuses.
#
#   the node      the pod's bitcoin.conf of the network (nix/settings.nix),
#                 not listening for peers: the example publishes no port
#                 of the node, so it only connects out
#   Valkey        the pod's valkey.conf, unchanged
#   the stores    the pod's environment (NET); each store's port is given
#                 by its unit
#   nginx         nginx.conf, below: the balancer in front of the stores
#
# A stream, as the pod's: the result is a script that writes the image's
# archive for `podman load`. The packages are the pod's, so their layers
# are the same, and Podman keeps each once.
{ lib, dockerTools, runCommand, writeText, settings, haskoin-store, valkey, bitcoind, nginx }:

let
  # The stores of the fleet, each at its port of the pod's loopback. The
  # units name the same ports (units/NAME-store.container, @PORT@, which
  # the installer fills in from this list: install reads it from the
  # image's label org.haskoin.fleet.ports).
  stores = [ 3001 3002 3003 ];
  # Where nginx listens in the pod, on every address of the pod: the one
  # port that the pod publishes, on the machine's 127.0.0.1.
  listen = 8080;

  nodePrograms = runCommand "fleet-node" { } ''
    mkdir -p $out/bin
    ln -s ${bitcoind}/bin/bitcoind ${bitcoind}/bin/bitcoin-cli $out/bin/
  '';

  # nginx in front of the stores (examples/fleet-pod/README.md, "The
  # balancer", says why each line is there). The image is read only:
  # Podman gives the container a /tmp of its own in memory, where the
  # nginx of nixpkgs keeps its temporary files by default, and the pid
  # file goes there too. The log goes to the container's output, which
  # the journal keeps; the unit gives -e stderr for the log of the start,
  # before this file is read.
  nginxConf = writeText "haskoin-fleet-nginx.conf" ''
    daemon off;
    worker_processes 2;
    pid /tmp/nginx.pid;
    error_log stderr notice;

    events {
      worker_connections 1024;
    }

    http {
      access_log /dev/stdout;

      upstream stores {
        # what nginx knows of the stores (which is next, which is passed
        # over), shared by its workers rather than kept by each
        zone stores 64k;
        # Round robin: each request to the next store. A request that a
        # store refuses to connect, does not answer in time, or answers
        # with 502, 503, 504 or 429 goes to the next store
        # (proxy_next_upstream below). Three such failures within 5
        # seconds (the Retry-After of a 503 of the store) and the store is
        # passed over for 5 seconds: one 429 of a busy store does not take
        # it out, a stopped store costs three refused connections.
    ${lib.concatMapStrings (p: "    server 127.0.0.1:${toString p} max_fails=3 fail_timeout=5s;\n") stores}
        # connections kept open to the stores, closed before Warp's idle
        # timeout of 30 seconds would close them (README, "Overload")
        keepalive 16;
        keepalive_timeout 20s;
      }

      # Connection: upgrade for a WebSocket, and nothing otherwise, so that
      # the connection to the store is kept for the next request
      map $http_upgrade $connection_upgrade {
        default upgrade;
        "" "";
      }

      server {
        listen ${toString listen};

        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_connect_timeout 2s;
        proxy_next_upstream error timeout http_502 http_503 http_504 http_429;
        # which store answered, and those tried before it
        add_header X-Haskoin-Store $upstream_addr always;

        location / {
          proxy_pass http://stores;
        }

        # The stream of events, as JSON lines or a WebSocket: passed on as
        # it comes, and kept open for a day of silence (the stream sends
        # nothing between events; a WebSocket is pinged every 30 s)
        location /events {
          proxy_pass http://stores;
          proxy_buffering off;
          proxy_read_timeout 1d;
          proxy_send_timeout 1d;
        }

        # One store alone, to look at it: /store/2/health. Never balanced:
        # a store that is down answers 502 here.
    ${lib.concatImapStrings (i: p: lib.concatStrings [
      "    location /store/${toString i}/ {\n"
      "      proxy_pass http://127.0.0.1:${toString p}/;\n"
      "      proxy_buffering off;\n"
      "      proxy_read_timeout 1d;\n"
      "    }\n"
    ]) stores}  }
    }
  '';

  # The file, checked by nginx itself when the image is built.
  checkedNginxConf = runCommand "haskoin-fleet-nginx.conf" { } ''
    ${nginx}/bin/nginx -t -e stderr -c ${nginxConf}
    cp ${nginxConf} $out
  '';

  image = n: dockerTools.streamLayeredImage {
    name = "localhost/haskoin-fleet-${n.name}";
    contents = [ haskoin-store valkey nodePrograms nginx ];
    # As in nix/pod.nix: the files copied into the last layer, the user
    # 1001 of the node and the stores, and its folders.
    fakeRootCommands = ''
      mkdir -p etc/haskoin home/haskoin/.bitcoin home/haskoin/.haskoin-store data
      cp ${settings.nodeConf (n // { listen = false; })} etc/haskoin/bitcoin.conf
      cp ${settings.valkeyConf} etc/haskoin/valkey.conf
      cp ${checkedNginxConf} etc/haskoin/nginx.conf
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
      Env = [ "PATH=/bin" "HOME=/home/haskoin" "LANG=C.UTF-8" ] ++ settings.storeEnv n;
      StopSignal = "SIGINT";
      Labels = {
        "org.haskoin.fleet" = n.name;
        "org.haskoin.fleet.version" = haskoin-store.version;
        "org.haskoin.fleet.ports" = lib.concatMapStringsSep " " toString stores;
        "org.haskoin.fleet.listen" = toString listen;
      };
    };
  };
in
# the networks of the example: testnet4, and regtest for its test
lib.mapAttrs (_: image) (lib.getAttrs [ "btctest4" "btcreg" ] settings.networks)
