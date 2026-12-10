# The images of the test suite's containers, built by Nix and published on
# ghcr.io (scripts/publish-images), where the tests pull them by digest:
# each holds a program and what it links to, and nothing else. They hold
# the same builds of the nodes as the pod's images (nix/pod.nix).
#
# Each package is a layer of its own, known by its content, so the images
# share their layers of common packages (glibc, OpenSSL...), and a machine
# downloads each once. Every file has the same date and the layers come in
# the same order, so a build gives the same image, bit for bit, anywhere.
#
#   bitcoin-core       bitcoind as the user 1001 in /data; busybox for the
#                      /bin/sh and mkdir with which the tests start it
#   bitcoin-cash-node  the same with Bitcoin Cash Node's bitcoind
#   valkey             valkey-server as the user 1001 in /var/lib/valkey
#   tools              the programs that a test runs in a container as
#                      root: openssl and curl (the test of HTTPS), and
#                      busybox's sleep, which keeps the container up
{ lib, dockerTools, busybox, curl, openssl, valkey, bitcoind, bitcoin-cash-node }:

let
  # An image of the packages given, run as `user` (uid:gid) from `home`,
  # which belongs to that user. /tmp is open to every user.
  image = { name, tag, contents, user ? "1001:1001", home, entrypoint, cmd ? [ ] }:
    dockerTools.buildLayeredImage {
      name = "ghcr.io/jprupp/haskoin-test-${name}";
      inherit tag contents;
      fakeRootCommands = ''
        mkdir -p .${home} tmp etc
        chmod 1777 tmp
        echo 'root:x:0:0::/:/bin/false' > etc/passwd
        echo 'haskoin:x:1001:1001::${home}:/bin/false' >> etc/passwd
        echo 'root:x:0:' > etc/group
        echo 'haskoin:x:1001:' >> etc/group
        chown ${user} .${home}
      '';
      config = {
        User = user;
        WorkingDir = home;
        Env = [ "PATH=/bin" "HOME=${home}" ];
        Entrypoint = entrypoint;
        Cmd = cmd;
        # The repository on GitHub, to which ghcr.io links the package.
        Labels = {
          "org.haskoin.test-image" = name;
          "org.opencontainers.image.source" = "https://github.com/jprupp/haskoin-store";
          "org.opencontainers.image.description" = "haskoin-store test image: ${name}";
        };
      };
    };

  node = name: package: image {
    inherit name;
    tag = package.version;
    contents = [ busybox package ];
    home = "/data";
    entrypoint = [ "bitcoind" ];
    cmd = [ "-datadir=/data" "-printtoconsole=1" ];
  };
in
{
  bitcoin-core = node "bitcoin-core" bitcoind;
  bitcoin-cash-node = node "bitcoin-cash-node" bitcoin-cash-node;
  valkey = image {
    name = "valkey";
    tag = valkey.version;
    contents = [ valkey ];
    home = "/var/lib/valkey";
    entrypoint = [ "valkey-server" ];
    cmd = [ "--dir" "/var/lib/valkey" ];
  };
  tools = image {
    name = "tools";
    tag = "1";
    contents = [ busybox (lib.getBin curl) (lib.getBin openssl) ];
    user = "0:0";
    home = "/root";
    entrypoint = [ "sleep" ];
    cmd = [ "infinity" ];
  };
}
