# The package of haskoin-store for Fedora (docs/packaging.md). Stack builds
# the program, with the network (packaging/stack-build): the Haskell
# libraries are compiled into it, the C libraries are Fedora's, and rpm
# finds what it needs of them by itself. packaging/build gives the version
# and the release:
#
#   rpmbuild -bb --define 'pkg_version 3.0.0' --define 'pkg_release 1' haskoin-store.spec

Name:           haskoin-store
Version:        %{pkg_version}
Release:        %{pkg_release}%{?dist}
Summary:        Index of Bitcoin and Bitcoin Cash, with a REST API
License:        MIT
URL:            https://github.com/jprupp/haskoin-store
Source0:        haskoin-store-%{version}.tar.gz
ExclusiveArch:  x86_64

# what Stack and the GHC that it downloads need, and the C libraries
BuildRequires:  gcc gcc-c++ make perl curl git xz tar
BuildRequires:  gmp-devel libffi-devel ncurses-devel numactl-devel zlib-devel
BuildRequires:  rocksdb-devel libsecp256k1-devel libzstd-devel pkgconf-pkg-config
BuildRequires:  systemd-rpm-macros

# Services that the store uses and that the administrator may provide
# otherwise: weak dependencies, which dnf installs by default and which
# --setopt=install_weak_deps=False leaves out.
Recommends:     (valkey or redis)
Recommends:     haskoin-bitcoin-core
Suggests:       haskoin-bitcoin-cash-node
%{?systemd_requires}

# GHC writes no debugging information: no package of debugging symbols
%global debug_package %{nil}

%description
Haskoin Store follows a full node on the same machine, Bitcoin Core or
Bitcoin Cash Node, which validates everything. It reads the blocks in the
node's files, keeps the node's mempool by its RPC and ZeroMQ, indexes the
chain in RocksDB and the mempool in Valkey or Redis, and serves a REST API
with the balances, transactions and unspent outputs of addresses and
extended public keys, and events over WebSockets.

This package holds the program, the unit of systemd of the store of each
network (haskoin-store@btc, haskoin-store@bch), and its settings in
/etc/haskoin-store. It enables and starts nothing. The node, Bitcoin Core
(haskoin-bitcoin-core) or Bitcoin Cash Node, and Valkey are recommended,
not required: the administrator may provide them otherwise.

Before the release of 3.0.0, the packages of this repository are
pre-releases, built from the development branch.

%prep
%autosetup

%build
packaging/stack-build stack-out

%install
install -D -m 0755 stack-out/haskoin-store %{buildroot}%{_bindir}/haskoin-store
install -D -m 0644 -t %{buildroot}%{_unitdir} packaging/files/haskoin-store@.service
install -D -m 0644 packaging/files/haskoin-store.sysusers %{buildroot}%{_sysusersdir}/haskoin-store.conf
install -D -m 0644 packaging/files/haskoin-store.tmpfiles %{buildroot}%{_tmpfilesdir}/haskoin-store.conf
install -D -m 0644 -t %{buildroot}%{_sysconfdir}/haskoin-store/btc packaging/files/etc/btc/store.env
install -D -m 0644 -t %{buildroot}%{_sysconfdir}/haskoin-store/bch packaging/files/etc/bch/store.env
mkdir -p %{buildroot}%{_sharedstatedir}/haskoin

%post
%tmpfiles_create %{name}.conf

# At a removal (not an upgrade), the stores stop: their unit and program go
# with the package. Their data stays.
%preun
if [ "$1" -eq 0 ] && [ -d /run/systemd/system ]; then
  systemctl stop 'haskoin-store@*.service' || :
fi

# After an upgrade, the stores that run are restarted on the new program, as
# the README's upgrade does. The node is not: it is another package's. An
# install starts nothing.
%postun
if [ "$1" -ge 1 ] && [ -d /run/systemd/system ]; then
  systemctl daemon-reload || :
  systemctl try-restart 'haskoin-store@*.service' || :
fi

%files
%license LICENSE stack-out/haskell-licenses.txt
%doc README.md CHANGELOG.md
%{_bindir}/haskoin-store
%{_unitdir}/haskoin-store@.service
%{_sysusersdir}/haskoin-store.conf
%{_tmpfilesdir}/haskoin-store.conf
%dir %{_sysconfdir}/haskoin-store
%dir %{_sysconfdir}/haskoin-store/btc
%dir %{_sysconfdir}/haskoin-store/bch
%config(noreplace) %{_sysconfdir}/haskoin-store/btc/store.env
%config(noreplace) %{_sysconfdir}/haskoin-store/bch/store.env
# kept at a removal while it holds anything: the databases
%dir %attr(0750,bitcoin,bitcoin) %{_sharedstatedir}/haskoin

%changelog
* %(date -u '+%a %b %d %Y') JP Rupp <jprupp@protonmail.ch> - %{version}-%{release}
- Built from the commit of the version; CHANGELOG.md says what changed.
