# The package of the official release of Bitcoin Core for Fedora
# (docs/packaging.md, "SELinux on Fedora"). Fedora has its own package,
# bitcoin-core-server, but its policy of SELinux (bitcoin-core-selinux)
# denies the node the map of its own LevelDB files and every port but five,
# so that Fedora's node cannot start again once its block index has a table
# file. This package takes its place: nothing is compiled, the programs are
# those of the project's archive, checked by packaging/build against the
# SHA-256 that containers/bitcoin-core/Containerfile pins. packaging/build
# gives the version and the release:
#
#   rpmbuild -bb --define 'pkg_version 32.1' --define 'pkg_release 1' haskoin-bitcoin-core.spec

Name:           haskoin-bitcoin-core
Version:        %{pkg_version}
Release:        %{pkg_release}%{?dist}
Summary:        Bitcoin Core, the official release, for haskoin-store
# Bitcoin Core is MIT; the libraries that its release links in statically,
# as the copyright file lists them
License:        MIT AND BSD-3-Clause AND MPL-2.0 AND BSL-1.0 AND LicenseRef-Fedora-Public-Domain
URL:            https://bitcoincore.org/
Source0:        bitcoin-%{version}-x86_64-linux-gnu.tar.gz
Source1:        haskoin-bitcoin-core.tar.gz
ExclusiveArch:  x86_64
BuildRequires:  systemd-rpm-macros

# Fedora's own Bitcoin Core: the same programs and unit. Its policy of
# SELinux labels /usr/bin/bitcoind, and would confine this node as it does
# Fedora's. And Bitcoin Cash Node, whose programs have the same names.
Conflicts:      bitcoin-core-server
Conflicts:      bitcoin-core-utils
Conflicts:      bitcoin-core-selinux
Conflicts:      haskoin-bitcoin-cash-node
%{?systemd_requires}

# the programs stay those of the archive, byte for byte: no stripping, no
# package of debugging symbols
%global debug_package %{nil}
%global __os_install_post %{nil}

%description
The full node of Bitcoin, as its project releases it for Linux: the
programs bitcoind and bitcoin-cli of the archive, unchanged, checked
against the SHA-256 that haskoin-store pins. It conflicts with Fedora's
own package of Bitcoin Core, whose policy of SELinux keeps the node from
starting again once it has a block index, and with Bitcoin Cash Node: a
machine runs one node of a package.

It holds the unit of systemd bitcoin.service, which runs the node as the
user bitcoin with its data in /var/lib/bitcoin and its settings in
/etc/bitcoin/bitcoin.conf, as Fedora's package lays them out; the settings
are those that haskoin-store needs. It enables and starts nothing.

Packaged by haskoin-store, not by the Bitcoin Core project.

%prep
%setup -q -n bitcoin-%{version}
%setup -q -T -D -a 1 -n bitcoin-%{version}

%install
install -D -m 0755 -t %{buildroot}%{_bindir} bin/bitcoind bin/bitcoin-cli
install -D -m 0644 -t %{buildroot}%{_mandir}/man1 share/man/man1/bitcoind.1 share/man/man1/bitcoin-cli.1
p=haskoin-bitcoin-core
install -D -m 0644 -t %{buildroot}%{_unitdir} $p/files/bitcoin.service
install -D -m 0644 -t %{buildroot}%{_sysconfdir}/bitcoin $p/files/bitcoin.conf
mkdir -p %{buildroot}%{_sharedstatedir}/bitcoin
# the same entries as the Debian package's, kept once, in its folder
install -D -m 0644 $p/debian/$p.sysusers %{buildroot}%{_sysusersdir}/$p.conf
install -D -m 0644 $p/debian/$p.tmpfiles %{buildroot}%{_tmpfilesdir}/$p.conf
cp $p/debian/copyright copyright

%post
%tmpfiles_create %{name}.conf

# At a removal (not an upgrade), the node stops: its unit and its program go
# with the package. Its data stays in /var/lib/bitcoin.
%preun
if [ "$1" -eq 0 ] && [ -d /run/systemd/system ]; then
  systemctl stop bitcoin.service || :
fi

%files
%license copyright
%{_bindir}/bitcoind
%{_bindir}/bitcoin-cli
%{_mandir}/man1/bitcoind.1*
%{_mandir}/man1/bitcoin-cli.1*
%{_unitdir}/bitcoin.service
%{_sysusersdir}/haskoin-bitcoin-core.conf
%{_tmpfilesdir}/haskoin-bitcoin-core.conf
%dir %{_sysconfdir}/bitcoin
%config(noreplace) %{_sysconfdir}/bitcoin/bitcoin.conf
# kept at a removal while it holds anything: the chain
%dir %attr(0750,bitcoin,bitcoin) %{_sharedstatedir}/bitcoin

%changelog
* %(date -u '+%a %b %d %Y') JP Rupp <jprupp@protonmail.ch> - %{version}-%{release}
- The official release %{version} of Bitcoin Core, repackaged.
