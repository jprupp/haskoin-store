# The package of the official release of Bitcoin Cash Node for Fedora
# (docs/packaging.md, "The nodes"). Nothing is compiled: the programs are
# those of the project's archive, checked by packaging/build against the
# SHA-256 that containers/bitcoin-cash-node/Containerfile pins, and
# installed as the project built them. packaging/build gives the version and
# the release:
#
#   rpmbuild -bb --define 'pkg_version 29.2.0' --define 'pkg_release 1' haskoin-bitcoin-cash-node.spec

Name:           haskoin-bitcoin-cash-node
Version:        %{pkg_version}
Release:        %{pkg_release}%{?dist}
Summary:        Bitcoin Cash Node, the official release, for haskoin-store
# Bitcoin Cash Node is MIT; the libraries that its build links in
# statically, as the copyright file lists them (two macros: a line of a
# tag cannot be continued)
%global licences_a MIT AND BSD-3-Clause AND BSL-1.0 AND OpenSSL AND Sleepycat
%global licences_b (LGPL-3.0-or-later OR GPL-2.0-or-later) AND LGPL-3.0-only WITH LGPL-3.0-linking-exception
License:        %{licences_a} AND %{licences_b}
URL:            https://bitcoincashnode.org/
Source0:        bitcoin-cash-node-%{version}-x86_64-linux-gnu.tar.gz
Source1:        haskoin-bitcoin-cash-node.tar.gz
ExclusiveArch:  x86_64
BuildRequires:  systemd-rpm-macros

# The programs have the names of Bitcoin Core's: a machine has one of the
# two nodes.
Conflicts:      bitcoin-core-server
Conflicts:      bitcoin-core-utils
# Fedora's policy of SELinux for Bitcoin Core labels /usr/bin/bitcoind,
# which would confine this node as it does Fedora's Bitcoin Core
Conflicts:      bitcoin-core-selinux
Conflicts:      haskoin-bitcoin-core
%{?systemd_requires}

# the programs stay those of the archive, byte for byte: no stripping, no
# package of debugging symbols
%global debug_package %{nil}
%global __os_install_post %{nil}

%description
The full node of Bitcoin Cash, as its project releases it for Linux: the
programs bitcoind and bitcoin-cli of the archive, unchanged. They have the
names of Bitcoin Core's programs, so the package conflicts with every
package of Bitcoin Core: a machine runs one of the two nodes.

It holds the unit of systemd bitcoin-cash-node.service, which runs the
node as the user bitcoin with its data in /var/lib/bitcoin-cash-node and
its settings in /etc/bitcoin-cash-node/bitcoin.conf: those that
haskoin-store needs, beside which haskoin-store@bch follows it. It enables
and starts nothing.

Packaged by haskoin-store, not by the project of Bitcoin Cash Node.

%prep
%setup -q -n bitcoin-cash-node-%{version}
%setup -q -T -D -a 1 -n bitcoin-cash-node-%{version}

%install
install -D -m 0755 -t %{buildroot}%{_bindir} bin/bitcoind bin/bitcoin-cli
install -D -m 0644 -t %{buildroot}%{_mandir}/man1 share/man/man1/bitcoind.1 share/man/man1/bitcoin-cli.1
p=haskoin-bitcoin-cash-node
install -D -m 0644 -t %{buildroot}%{_unitdir} $p/files/bitcoin-cash-node.service
install -D -m 0644 -t %{buildroot}%{_sysconfdir}/bitcoin-cash-node $p/files/bitcoin.conf
mkdir -p %{buildroot}%{_sharedstatedir}/bitcoin-cash-node
# the same entries as the Debian package's, kept once, in its folder
install -D -m 0644 $p/debian/$p.sysusers %{buildroot}%{_sysusersdir}/$p.conf
install -D -m 0644 $p/debian/$p.tmpfiles %{buildroot}%{_tmpfilesdir}/$p.conf
cp $p/debian/copyright copyright

%post
%tmpfiles_create %{name}.conf

# At a removal (not an upgrade), the node stops: its unit and its program go
# with the package. Its data stays in /var/lib/bitcoin-cash-node.
%preun
if [ "$1" -eq 0 ] && [ -d /run/systemd/system ]; then
  systemctl stop bitcoin-cash-node.service || :
fi

%files
%license copyright
%{_bindir}/bitcoind
%{_bindir}/bitcoin-cli
%{_mandir}/man1/bitcoind.1*
%{_mandir}/man1/bitcoin-cli.1*
%{_unitdir}/bitcoin-cash-node.service
%{_sysusersdir}/haskoin-bitcoin-cash-node.conf
%{_tmpfilesdir}/haskoin-bitcoin-cash-node.conf
%dir %{_sysconfdir}/bitcoin-cash-node
%config(noreplace) %{_sysconfdir}/bitcoin-cash-node/bitcoin.conf
# kept at a removal while it holds anything: the chain
%dir %attr(0750,bitcoin,bitcoin) %{_sharedstatedir}/bitcoin-cash-node

%changelog
* %(date -u '+%a %b %d %Y') JP Rupp <jprupp@protonmail.ch> - %{version}-%{release}
- The official release %{version} of Bitcoin Cash Node, repackaged.
