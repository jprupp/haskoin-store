# shellcheck shell=bash
# Sourced by build-deb and build-rpm, inside the build containers: what the
# packages are and what they hold, the same for both families, so that a .deb
# and an .rpm of one package hold the same files (docs/packages.md).
# Needs SRC, the source of the commit; TAG, the image's tag.

# the networks of packaging/networks, one per line
networks() { awk '!/^#/ && NF { print $1 }' "$SRC/packaging/networks"; }
# net_field NET N: the Nth word of the network's line
net_field() { awk -v n="$1" -v f="$2" '$1 == n { print $f }' "$SRC/packaging/networks"; }

# packages: the 19 packages
packages() {
  local n
  echo haskoin-store-container
  for n in $(networks); do
    echo "haskoin-store-$n"
    echo "haskoin-store-valkey-$n"
    echo "haskoin-store-bitcoind-$n"
  done
}
# kind PKG: container, store, valkey or bitcoind; net PKG: its network
kind() { case $1 in
  haskoin-store-container) echo container ;;
  haskoin-store-valkey-*) echo valkey ;;
  haskoin-store-bitcoind-*) echo bitcoind ;;
  *) echo store ;;
esac; }
net() { case $(kind "$1") in
  container) echo ;;
  valkey) echo "${1#haskoin-store-valkey-}" ;;
  bitcoind) echo "${1#haskoin-store-bitcoind-}" ;;
  store) echo "${1#haskoin-store-}" ;;
esac; }

# title NET: "Bitcoin Cash testnet4"; node NET: the program of its node
title() {
  local t flag
  case $(net_field "$1" 2) in btc) t=Bitcoin ;; bch) t="Bitcoin Cash" ;; esac
  flag=$(net_field "$1" 3)
  if [ "$flag" != - ]; then t="$t ${flag#-}"; fi
  echo "$t"
}
node() { case $(net_field "$1" 2) in btc) echo "Bitcoin Core" ;; bch) echo "Bitcoin Cash Node" ;; esac; }
api() { net_field "$1" 7; }
where() { if [ "$(net_field "$1" 8)" = no ]; then echo " of 127.0.0.1"; fi; }

# arch PKG: x86_64 for the image package, all the others noarch
is_arch_specific() { [ "$(kind "$1")" = container ]; }

# requires PKG: the packages of ours that it depends on (at one version);
# recommends PKG: those it recommends
requires() { case $(kind "$1") in
  store) echo haskoin-store-container ;;
  valkey | bitcoind) echo "haskoin-store-$(net "$1")" ;;
esac; }
recommends() { if [ "$(kind "$1")" = store ]; then
  echo "haskoin-store-valkey-$(net "$1")"
  echo "haskoin-store-bitcoind-$(net "$1")"
fi; }

summary() {
  local n
  n=$(net "$1")
  case $(kind "$1") in
    container) echo "haskoin-store: the image and its refresh script" ;;
    store) echo "haskoin-store, the pod of $(title "$n")" ;;
    valkey) echo "haskoin-store: Valkey of the $(title "$n") pod" ;;
    bitcoind) echo "haskoin-store: $(node "$n") of the $(title "$n") pod" ;;
  esac
}

# description PKG: plain text, paragraphs separated by a blank line
description() {
  local n
  n=$(net "$1")
  case $(kind "$1") in
    container) cat << 'EOF2'
The image of haskoin-store, a block-chain index server, as one archive file
that a Quadlet image unit loads, and the script that applies a run of the
package manager to the pods (starts, restarts, removes old images).

Removing this package is harmless: it removes the pods' packages too and keeps
their data. PURGING IT, or purging Podman, PURGES THE PACKAGES OF EVERY
NETWORK and so deletes every network's data: the store's databases and the
chains. To drop the image only, remove it instead of purging it.
EOF2
      ;;
    store) cat << EOF2
haskoin-store, a block-chain index server, on $(title "$n"): the pod and the
store's container, as Quadlet units of the Podman of root, run by systemd.
Its API answers on port $(api "$n")$(where "$n"). Valkey and the node come
in the two recommended packages haskoin-store-valkey-$n and
haskoin-store-bitcoind-$n, or the administrator's drop-ins name others.

Removing the package keeps its data; purging it deletes the store's database.
EOF2
      ;;
    valkey) cat << EOF2
Valkey for the haskoin-store pod of $(title "$n"): its container and the
drop-in that connects the store to it. Valkey keeps its data in memory.
EOF2
      ;;
    bitcoind) cat << EOF2
$(node "$n") for the haskoin-store pod of $(title "$n"): its container, its
volume and the drop-ins that connect the store to it. Purging the package
deletes the chain.
EOF2
      ;;
  esac
}

# stage PKG ROOT FAMILY: the files of the package, taken from the commit's
# source and the image, laid out as they install
stage() {
  local pkg=$1 root=$2 family=$3 net q=$SRC/packaging/quadlet shared=usr/share/containers/systemd
  net=$(net "$pkg")
  mkdir -p "$root/$shared"
  case $(kind "$pkg") in
    container)
      mkdir -p "$root/usr/lib/haskoin-store"
      cp "$IMAGE" "$root/usr/lib/haskoin-store/image.tar"
      install -m 755 "$SRC/packaging/refresh" "$root/usr/lib/haskoin-store/refresh"
      sed "s|@VERSION@|$TAG|" "$q/haskoin-store-container/haskoin-store.image" > "$root/$shared/haskoin-store.image"
      ;;
    *)
      cp -R "$q/$net/$pkg/." "$root/$shared/"
      if [ "$(kind "$pkg")" = store ] && [ "$family" = deb ]; then
        cp -R "$q/$net/boot/." "$root/$shared/"
      fi
      ;;
  esac
  find "$root" -type d -exec chmod 755 {} +
  find "$root" -type f ! -perm -u+x -exec chmod 644 {} +
  chmod 644 "$root/usr/lib/haskoin-store/image.tar" 2> /dev/null || true
}
