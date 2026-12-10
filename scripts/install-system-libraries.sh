#!/usr/bin/env bash
# Install what a build of haskoin-store with Stack needs from the system, as
# the distribution packages it: RocksDB, libsecp256k1 and zlib, with
# pkg-config to find them, and what the GHC that Stack downloads needs (a C
# compiler, GMP, libffi, ncurses). It knows Ubuntu and Debian (apt) and
# Fedora (dnf), and runs the package manager with sudo. "On the host"
# of docs/installing.md calls it; CI installs the same libraries through the shared
# workflow of jprupp/tools.
set -euo pipefail

. /etc/os-release
case " ${ID} ${ID_LIKE:-} " in
  *" ubuntu "* | *" debian "*)
    # a fresh system may have no package lists yet
    sudo apt-get update
    sudo apt-get install -y \
      build-essential curl git gnupg netbase xz-utils \
      libffi-dev libgmp-dev libncurses-dev libnuma-dev libtinfo-dev zlib1g-dev \
      librocksdb-dev libsecp256k1-dev pkg-config
    ;;
  *" fedora "*)
    sudo dnf install -y \
      gcc gcc-c++ make perl curl git gnupg2 xz tar \
      gmp-devel libffi-devel ncurses-devel numactl-devel zlib-devel \
      rocksdb-devel libsecp256k1-devel pkgconf-pkg-config
    ;;
  *)
    echo "install-system-libraries.sh: no list for ${ID}: install RocksDB, libsecp256k1, zlib," \
      "pkg-config and a C compiler from its packages" >&2
    exit 1
    ;;
esac
