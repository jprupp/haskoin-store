#!/bin/sh
# Packages of a few bytes, under the names that packaging/build gives, for
# the tests that need packaging/repo to sign real files without the hour of
# a real build (tiny_packages of packages.py). Run inside a container:
#
#   tiny-packages.sh deb    in Debian: haskoin-store-pod-common for the pod
#                           pool, and haskoin-bitcoin-core for trixie
#   tiny-packages.sh rpm    in Fedora: haskoin-store-pod-common and
#                           haskoin-bitcoin-core for fedora45
#
# The version is VERSION; the packages go to /out/TARGET, as in the work
# folder of packaging/build. Two settings change what is inside a file and
# never its name, as a build of the same version that is not reproducible
# does: POD_NOTE (in haskoin-store-pod-common) and, when it is set, NODE_NOTE,
# which also adds the package haskoin-bitcoin-core, of the version 27.0. Two runs
# are not the same byte for byte, whatever the notes: the time of the build
# is in the files.
set -eu

POD_NOTE=${POD_NOTE:-}

# deb NAME VERSION ARCHITECTURE FOLDER [NOTE]
deb() {
  mkdir -p "/tmp/$1/DEBIAN" "/out/$4"
  {
    echo "Package: $1"
    echo "Version: $2"
    echo "Architecture: $3"
    echo "Maintainer: Test <test@invalid>"
    echo "Description: a package of a test, of a few bytes ${5:-}"
  } > "/tmp/$1/DEBIAN/control"
  dpkg-deb --root-owner-group --build "/tmp/$1" "/out/$4/$1_$2_$3.deb" > /dev/null
}

# rpm_package NAME VERSION NOTE
rpm_package() {
  dnf install -y -q rpm-build > /dev/null 2>&1 || { echo "dnf cannot install rpm-build" >&2; exit 1; }
  mkdir -p /out/fedora45 /tmp/rpms
  {
    echo "Name: $1"
    echo "Version: $2"
    echo "Release: 1.fc45"
    echo "Summary: a package of a test, of a few bytes $3"
    echo "License: MIT"
    echo "%description"
    echo "A package of a test, of a few bytes."
    echo "%install"
    echo "mkdir -p %{buildroot}/usr/share/haskoin-store-test"
    echo "echo test > %{buildroot}/usr/share/haskoin-store-test/README"
    echo "%files"
    echo "/usr/share/haskoin-store-test/README"
  } > "/tmp/$1.spec"
  rpmbuild -bb --quiet --define "_rpmdir /tmp/rpms" "/tmp/$1.spec"
  cp /tmp/rpms/x86_64/*.rpm /out/fedora45/
}

case $1 in
  deb)
    deb haskoin-store-pod-common "$VERSION-1" all pod-apt "$POD_NOTE"
    if [ -n "${NODE_NOTE+x}" ]; then
      deb haskoin-bitcoin-core "27.0-1~debian13" amd64 trixie "$NODE_NOTE"
    fi
    ;;
  rpm)
    rpm_package haskoin-store-pod-common "$VERSION" "$POD_NOTE"
    if [ -n "${NODE_NOTE+x}" ]; then
      rpm_package haskoin-bitcoin-core 27.0 "$NODE_NOTE"
    fi
    ;;
  *) echo "usage: $0 deb|rpm" >&2; exit 2 ;;
esac
