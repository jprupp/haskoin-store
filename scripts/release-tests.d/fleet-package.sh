#!/bin/sh
# Run as root in a machine of fleet-vm (fleet_vm.py): puts in place what the
# packages haskoin-store and, with node, haskoin-bitcoin-core install
# (packaging/), until they are published: the files of packaging/ that
# fleet_vm.py copies beside this script (the units, the settings of the node,
# the sysusers.d and tmpfiles.d files, which systemd applies as the packages'
# scripts do), the store, and the settings of the store of the network.
# docs/fleet.md starts from there.
#
#   fleet-package.sh NET node|store
#
# The store is the closure of the flake's build, unpacked into /nix/store
# (FILES/haskoin-store-closure.tar.gz, and the path of the store in
# FILES/haskoin-store-path): it runs on any Linux. With node, Bitcoin Core
# is the project's release, checked against the SHA-256 that the README
# pins, in /usr/bin as the package puts it; its settings are the package's,
# on regtest.
set -eu

net=$1
role=$2
files=$(dirname "$0")

tar -xzf "$files/haskoin-store-closure.tar.gz" -C /
ln -sf "$(cat "$files/haskoin-store-path")/bin/haskoin-store" /usr/bin/haskoin-store

# haskoin-store: its user, its folders, its unit, the settings of its store
install -D -m 0644 "$files/haskoin-store.sysusers" /usr/lib/sysusers.d/haskoin-store.conf
install -D -m 0644 "$files/haskoin-store.tmpfiles" /usr/lib/tmpfiles.d/haskoin-store.conf
install -D -m 0644 "$files/haskoin-store@.service" /usr/lib/systemd/system/haskoin-store@.service
systemd-sysusers haskoin-store.conf
systemd-tmpfiles --create haskoin-store.conf
# the network of the test, as "Another network" of docs/installing.md makes it
install -d -o bitcoin -g bitcoin -m 0750 "/var/lib/haskoin/$net" "/var/lib/haskoin/$net/.bitcoin"
ln -sfn /etc/bitcoin/bitcoin.conf "/var/lib/haskoin/$net/.bitcoin/bitcoin.conf"
install -d "/etc/haskoin-store/$net"
printf 'NET=%s\nPORT=3000\n' "$net" > "/etc/haskoin-store/$net/store.env"

if [ "$role" = node ]; then
  install -D -m 0644 "$files/haskoin-bitcoin-core.sysusers" /usr/lib/sysusers.d/haskoin-bitcoin-core.conf
  install -D -m 0644 "$files/haskoin-bitcoin-core.tmpfiles" /usr/lib/tmpfiles.d/haskoin-bitcoin-core.conf
  install -D -m 0644 "$files/bitcoin.service" /usr/lib/systemd/system/bitcoin.service
  systemd-sysusers haskoin-bitcoin-core.conf
  systemd-tmpfiles --create haskoin-bitcoin-core.conf
  # the package's settings, on regtest as the guide's blocks are made
  install -d /etc/bitcoin
  sed -e '/^datadir=/a regtest=1' -e 's/^\[main\]/[regtest]/' "$files/bitcoin.conf" > /etc/bitcoin/bitcoin.conf
  chmod 0644 /etc/bitcoin/bitcoin.conf
  cd /root
  f=bitcoin-32.1-x86_64-linux-gnu.tar.gz
  curl -fsSLO "https://bitcoincore.org/bin/bitcoin-core-32.1/$f"
  echo "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963  $f" | sha256sum -c
  mkdir /opt/bitcoin-core
  tar -xzf "$f" -C /opt/bitcoin-core --strip-components=1
  ln -s /opt/bitcoin-core/bin/bitcoind /opt/bitcoin-core/bin/bitcoin-cli /usr/bin/
fi
systemctl daemon-reload
