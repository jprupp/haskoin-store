"""outside-vm fedora: the setup recipe of "An outside Valkey or node" (spec installer-simplify, § 5), typed as written
on the machine of the package path (Fedora 45, SELinux enforcing, system mode): a Bitcoin node and one Valkey, each
its own systemd unit; the stores of btcreg and bchreg on that one Valkey, btcreg's on the outside node as well, both
told by `scripts/install-pod --outside`. The packages and the script are this checkout's, from the signed repository
of this computer (package_vm.py builds and serves it).

The steps, in order, each a step of the recipe:

  address    which address host.containers.internal gives in a pod of the machine (Podman's bridge) and in one of a
             user (pasta), and which services each reaches; it is printed in one line, "ADDRESS:", and is the last
             note of the summary: the documents depend on it (the "one address rule")
  valkey     1  the distribution's Valkey, a password, volatile-lru, no save, no appendonly, listening
  node       2  Bitcoin Core's release archive (native/versions) in /usr/local/bin, data in /srv/haskoin/btcreg,
                its own unit; rpcauth, rpcbind, rpcallowip, zmqpub...; `fastprune=1` is the test's one addition: the
                node starts a new block file every 64 KiB, so that files made after the store started are made
  blocks     3  the folder for the container: the three setfacl lines of shared-files.md for uid 1001, the
                semanage rule and restorecon
  firewall   4  what the machine's firewall needs to let the pod in, and nothing else
  file       5  /etc/haskoin-store/NET.env, mode 600, with host.containers.internal
  install    6  scripts/install-pod --networks "btcreg bchreg" --outside; btcreg healthy at 101 on the outside node,
                bchreg on its own node; both stores' keys in the one Valkey
  new files  the node writes 600 more blocks, in a new file, after the store started: the store follows (the
             default entries of the ACL), and the new file is readable and labelled for the container
  back       --no-outside for btcreg: the store stops and the script prints the commands, which are run; healthy
             on the pod's own node and Valkey
  remove     --remove: no package, the volumes kept
  SELinux    enforcing, no denial since the boot

Not run here: `--mode user --outside` on the Quadlet path. The Quadlet files and the image come from GitHub's raw
files and ghcr.io at a commit (scripts/install-pod), so a branch that is not pushed has none: said in the summary.
"""

import re
import shlex

from checks import log
from package_vm import PackageVm

IMAGE = "registry.fedoraproject.org/fedora-minimal:45"
FOLDER = "/srv/haskoin/btcreg"
BLOCKS = f"{FOLDER}/regtest/blocks"
RPC_USER = "rpctest"
RPC_PORT = 18443
ZMQ_PORT = 28332
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
UID = 1001
# one listener per kind of address, to see which a pod reaches: 7001 loopback, 7002 the machine's, 7003 every address
PROBE_LISTENERS = r"""cat > ~/listen.py <<'PY'
import socket, sys, threading, time
for addr, port in (("127.0.0.1", 7001), (sys.argv[1], 7002), ("0.0.0.0", 7003)):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((addr, port))
    s.listen(5)
    threading.Thread(target=lambda s=s: [s.accept()[0].close() for _ in iter(int, 1)], daemon=True).start()
time.sleep(600)
PY
nohup python3 ~/listen.py "$1" > ~/listen.log 2>&1 &
sleep 1; cat ~/listen.log"""
PROBE = ("getent hosts host.containers.internal | cut -d ' ' -f 1; "
         "for p in 7001 7002 7003; do timeout 3 bash -c \"exec 3<>/dev/tcp/host.containers.internal/$p\" "
         "2> /dev/null && echo open $p || echo closed $p; done")
WHAT = {"7001": "its loopback", "7002": "the machine's own address", "7003": "every address (0.0.0.0)"}


def node_archive(repo):
    """Bitcoin Core's archive of native/versions: {field: value}."""
    fields = {}
    for line in (repo / "native" / "versions").read_text().splitlines():
        words = line.split()
        if len(words) == 3 and words[0] == "btc":
            fields[words[1]] = words[2]
    return fields


class OutsideVm(PackageVm):
    def __init__(self, repo, cache, keep, cpus, memory):
        super().__init__("fedora45", repo, cache, keep, cpus, memory)
        self.archive = node_archive(repo)
        self.measured = ""

    def secret(self, name):
        return f"$(sudo cat /root/{name}.secret)"

    def cli(self, args):
        return (f"/usr/local/bin/bitcoin-cli -regtest -datadir={FOLDER} -conf={FOLDER}/bitcoin.conf "
                f"-rpcuser={RPC_USER} -rpcpassword={self.secret('node-rpc')} {args}")

    # -- the steps

    def address(self):
        """Measures host.containers.internal in a pod of the machine and in one of a user, and says it."""
        self.sh("sudo dnf install -y podman passt firewalld valkey acl policycoreutils-python-utils jq",
                timeout=1800)
        # firewalld before the first container: netavark then talks to it
        self.sh("sudo systemctl enable --now firewalld")
        self.sh(f"sudo podman pull -q {IMAGE}; podman pull -q {IMAGE}", timeout=1800)
        machine = self.sh("ip -4 -o route get 1.1.1.1 | sed -n 's/.* src \\([0-9.]*\\).*/\\1/p'", echo=False).strip()
        self.sh(f"bash -c {shlex.quote(PROBE_LISTENERS)} _ {machine}")
        gateway = self.sh(self.podman("network inspect podman -f '{{(index .Subnets 0).Gateway}}'"),
                          echo=False).strip()
        found = {}
        for mode, cmd in (("system mode (Podman's bridge)", "sudo podman"), ("user mode (pasta)", "podman")):
            out = self.sh(f"{cmd} run --rm {IMAGE} bash -c {shlex.quote(PROBE)}").splitlines()
            addr = next(line.strip() for line in out if re.fullmatch(r"\d+\.\d+\.\d+\.\d+", line.strip()))
            reached = [WHAT[line.split()[1]] for line in out if re.fullmatch(r"open 700[123]", line.strip())]
            found[mode] = (addr, reached)
        lines = [f"{mode}: host.containers.internal is {addr}, which reaches a service listening on "
                 + (" and on ".join(reached) or "nothing") for mode, (addr, reached) in found.items()]
        system = found["system mode (Podman's bridge)"][0]
        if system != gateway:
            self.checks.note(f"in system mode host.containers.internal is {system}, not the bridge's "
                             f"gateway {gateway}")
        self.gateway = gateway
        self.measured = (f"ADDRESS: host.containers.internal = {system} in a pod of the machine (the bridge's "
                         f"gateway; the machine's own address is {machine}); " + "; ".join(lines))
        log("\n" + self.measured + "\n")
        self.sh("pkill -f 'listen.p[y]' || true", check=False, echo=False)
        # the bridge is made when a container starts and is gone when the last stops: nothing can listen on it first
        gone = self.sh("ip -4 -br addr | grep -c podman0 || true", echo=False).strip()
        self.bridge_up = gone != "0"
        log(f"  the bridge's address exists with no container running: {self.bridge_up}")

    def start_valkey(self):
        self.sh("openssl rand -hex 32 | sudo tee /root/valkey.secret > /dev/null && "
                "sudo chmod 600 /root/valkey.secret")
        self.sh("sudo systemctl disable --now valkey; sudo install -d -m 0755 /etc/haskoin-store && "
                "sudo install -m 0640 -g valkey /dev/null /etc/haskoin-store/valkey.conf && "
                "sudo tee /etc/haskoin-store/valkey.conf > /dev/null <<EOF\n"
                "bind 0.0.0.0\n"
                f"requirepass {self.secret('valkey')}\n"
                "maxmemory 2gb\nmaxmemory-policy volatile-lru\n"
                "save \"\"\nappendonly no\nsupervised systemd\n"
                "dir /var/lib/haskoin-store/valkey\nlogfile /var/log/haskoin-store/valkey.log\nEOF\n"
                "sudo tee /etc/systemd/system/haskoin-store-valkey.service > /dev/null <<EOF\n"
                "[Unit]\nDescription=haskoin-store: Valkey\n[Service]\nType=notify\nUser=valkey\n"
                "ExecStart=/usr/bin/valkey-server /etc/haskoin-store/valkey.conf\n"
                "StateDirectory=haskoin-store/valkey\nStateDirectoryMode=0700\nLogsDirectory=haskoin-store\n"
                "Restart=on-failure\n[Install]\nWantedBy=multi-user.target\nEOF\n"
                "sudo systemctl daemon-reload && sudo systemctl enable --now haskoin-store-valkey")
        self.sh(f"sudo valkey-cli -a \"$(sudo cat /root/valkey.secret)\" --no-auth-warning ping | grep -q PONG && "
                "sudo ss -ltn | grep ':6379 '")

    def node(self):
        a = self.archive
        base = f"{a['from']}/{a['archive']}"
        self.sh(f"cd /tmp && curl -fsSLO {base} && echo '{a['sha256']}  {a['archive']}' | sha256sum -c - && "
                f"tar -xzf {a['archive']} && sudo install -m 0755 {a['bin']}/bitcoind {a['bin']}/bitcoin-cli "
                "/usr/local/bin/", timeout=1800)
        self.sh("sudo useradd --system --user-group --home-dir /srv/haskoin --shell /usr/sbin/nologin bitcoin && "
                f"sudo install -d -m 0750 -o bitcoin -g bitcoin {FOLDER} && "
                "openssl rand -hex 32 | sudo tee /root/node-rpc.secret > /dev/null && "
                "sudo chmod 600 /root/node-rpc.secret")
        # the lines of fleet.md, for the pod's address (0.0.0.0, since the bridge has none yet) and its subnet
        machine = self.sh("ip -4 -o route get 1.1.1.1 | sed -n 's/.* src \\([0-9.]*\\).*/\\1/p'", echo=False).strip()
        self.sh(f"pw={self.secret('node-rpc')}\nsalt=$(openssl rand -hex 16)\n"
                "hash=$(printf %s \"$pw\" | openssl dgst -sha256 -hmac \"$salt\" -r | cut -d ' ' -f 1)\n"
                f"sudo tee {FOLDER}/bitcoin.conf > /dev/null <<EOF\n"
                "regtest=1\nserver=1\ndisablewallet=1\nlisten=0\nlistenonion=0\nnatpmp=0\nfastprune=1\n[regtest]\n"
                f"rpcbind=0.0.0.0\nrpcallowip=127.0.0.1\nrpcallowip=10.88.0.0/16\n"
                f"rpcauth={RPC_USER}:$salt\\$$hash\n"
                f"zmqpubhashblock=tcp://{machine}:{ZMQ_PORT}\nzmqpubsequence=tcp://{machine}:{ZMQ_PORT}\nEOF\n"
                f"sudo chown bitcoin:bitcoin {FOLDER}/bitcoin.conf && sudo chmod 640 {FOLDER}/bitcoin.conf")
        self.sh("sudo tee /etc/systemd/system/bitcoin-btcreg.service > /dev/null <<'EOF'\n"
                "[Unit]\nDescription=Bitcoin Core on regtest, for the store\nAfter=network-online.target\n"
                "[Service]\nUser=bitcoin\nGroup=bitcoin\n"
                f"ExecStart=/usr/local/bin/bitcoind -conf={FOLDER}/bitcoin.conf -datadir={FOLDER}\n"
                "Restart=on-failure\n[Install]\nWantedBy=multi-user.target\nEOF\n"
                "sudo systemctl daemon-reload && sudo systemctl enable --now bitcoin-btcreg")
        self.until("the node answers", 300, lambda: self.vm.ok("tester", "sudo " + self.cli("getblockcount")))
        self.sh("sudo " + self.cli(f"generatetoaddress 101 {ADDRESS}"), echo=False)

    def blocks_folder(self):
        """The one block of commands of the recipe, as root."""
        self.sh(f"sudo ls -l {BLOCKS}")
        self.sh(f"sudo bash -c {shlex.quote(self.blocks_commands())}")
        self.sh(f"sudo getfacl -p {BLOCKS} {BLOCKS}/blk00000.dat | grep -v '^#'; sudo ls -dZ {BLOCKS}")

    def blocks_commands(self):
        return "\n".join([
            "set -e",
            f"setfacl -m u:{UID}:--x /srv/haskoin {FOLDER} {FOLDER}/regtest",
            f"setfacl -m u:{UID}:r-x,d:u::rwx,d:g::---,d:u:{UID}:r-x,d:m::r-x,d:o::--- {BLOCKS}",
            f"find {BLOCKS} -maxdepth 1 -type f \\( -name 'blk*.dat' -o -name 'rev*.dat' -o -name xor.dat \\) "
            f"-print0 | xargs -0 setfacl -m u:{UID}:r--",
            f"setfacl -m u:{UID}:r-x {BLOCKS}/index",
            f"semanage fcontext -a -t container_ro_file_t '{BLOCKS}(/.*)?'",
            f"restorecon -R {BLOCKS}",
        ])

    def open_ports(self, *ports):
        """Fedora: the bridge is in a zone of its own while a container runs; says which, and what is open."""
        self.sh(f"sudo podman run -d --name zone {IMAGE} sleep 60 > /dev/null; sleep 2; "
                "sudo firewall-cmd --get-zone-of-interface=podman0; sudo firewall-cmd --get-active-zones; "
                "sudo firewall-cmd --get-zones; sudo podman rm -f zone > /dev/null")
        zones = self.sh("sudo firewall-cmd --get-zones", echo=False).split()
        if "podman" in zones:
            self.sh("sudo firewall-cmd --permanent --zone=podman --add-port=" + " --add-port=".join(
                f"{p}/tcp" for p in ports) + " && sudo firewall-cmd --reload")
        else:
            # Fedora 45's firewalld has no zone called podman (the bridge is in none): the pod's subnet only
            for p in ports:
                self.sh("sudo firewall-cmd --permanent --zone=public --add-rich-rule="
                        f"'rule family=ipv4 source address=10.88.0.0/16 port port={p} protocol=tcp accept'")
            self.sh("sudo firewall-cmd --reload")
            self.checks.note("Fedora 45's firewalld has no zone called podman: the ports are opened by a rich rule "
                             "of the public zone for the pod's subnet 10.88.0.0/16")
        # the public zone must not have them: the local network stays out
        public = self.sh("sudo firewall-cmd --zone=public --list-all", echo=False)
        if any(f"{p}/tcp" in public for p in ports):
            raise RuntimeError(f"the public zone has {public}")

    def files(self):
        host = "host.containers.internal"
        self.sh("sudo install -d -m 0755 /etc/haskoin-store && sudo bash -c " + shlex.quote(
            f"umask 077; printf 'REDIS_URL=redis://:%s@{host}:6379\\nNODE_RPC=http://{RPC_USER}:%s@{host}:{RPC_PORT}/"
            f"\\nNODE_BLOCKS={BLOCKS}\\n' \"$(cat /root/valkey.secret)\" \"$(cat /root/node-rpc.secret)\" "
            "> /etc/haskoin-store/btcreg.env; "
            f"printf 'REDIS_URL=redis://:%s@{host}:6379\\n' \"$(cat /root/valkey.secret)\" "
            "> /etc/haskoin-store/bchreg.env"))
        self.sh("sudo stat -c '%a %U %n' /etc/haskoin-store/*.env")

    def install_outside(self):
        self.script("--networks 'btcreg bchreg' --outside")
        for net in ("btcreg", "bchreg"):
            self.until(f"{net}: the pod runs", 900, lambda net=net: self.running(net))
        self.until("btcreg: its node (the outside one) answers", 600,
                   lambda: self.vm.ok("tester", "sudo " + self.cli("getblockcount")))
        self.until("bchreg: the pod's own node answers", 900, lambda: self.vm.ok(
            "tester", self.podman(f"healthcheck run {self.pkg('node', 'bchreg')}")))
        self.mine("bchreg", 101)
        self.at("bchreg", 101, 900)
        self.at("btcreg", 101, 900)
        for net in ("btcreg", "bchreg"):
            keys = self.sh(f"sudo valkey-cli -a \"$(sudo cat /root/valkey.secret)\" --no-auth-warning "
                           f"--scan --pattern 'hs3:{net}:*' | head -n 1", echo=False).strip()
            if not keys:
                raise RuntimeError(f"the Valkey of the machine has no key of {net}")
        for part, net in (("valkey", "btcreg"), ("node", "btcreg"), ("valkey", "bchreg")):
            if self.installed(self.pkg(part, net)):
                raise RuntimeError(f"{self.pkg(part, net)} is installed: the outside services were not used")
        if not self.installed(self.pkg("node", "bchreg")):
            raise RuntimeError("bchreg has no node of its own")

    def new_files(self):
        """The node starts a new block file after the store began: the store follows, the file is readable."""
        self.sh("sudo " + self.cli(f"generatetoaddress 600 {ADDRESS}"), echo=False, timeout=900)
        self.at("btcreg", 701, 900)
        files = self.sh(f"sudo ls {BLOCKS}", echo=False).split()
        if "blk00001.dat" not in files:
            raise RuntimeError(f"the node made no second block file (fastprune): {files}")
        self.sh(f"sudo getfacl -p {BLOCKS}/blk00001.dat | grep -v '^#'; sudo ls -Z {BLOCKS}/blk00001.dat")
        if not self.vm.ok("tester", f"sudo setpriv --reuid {UID} --regid {UID} --clear-groups "
                                    f"test -r {BLOCKS}/blk00001.dat"):
            raise RuntimeError("uid 1001 cannot read the file that the node made after the ACL")
        if self.vm.ok("tester", self.podman(f"exec {self.pkg('store', 'btcreg')} touch {BLOCKS}/dp-write")):
            raise RuntimeError("the store wrote to the node's block folder")

    def back(self):
        # the pod's own node publishes the same RPC port on the machine's loopback, as installing.md says
        self.sh("sudo systemctl disable --now bitcoin-btcreg")
        out = self.script("--networks btcreg --no-outside")
        found = re.search(r"^\s*(sudo podman volume rm \S+ && .+)$", out, re.M)
        if not found:
            raise RuntimeError("the script printed no command to delete the database")
        self.sh(found.group(1), timeout=900)
        for part in ("valkey", "node"):
            self.until(f"{self.pkg(part, 'btcreg')} is installed again", 900,
                       lambda part=part: self.installed(self.pkg(part, "btcreg")))
        self.until("btcreg: the pod runs, on its own node", 900, lambda: self.running("btcreg"))
        self.until("btcreg: its own node answers", 900, lambda: self.vm.ok(
            "tester", self.podman(f"healthcheck run {self.pkg('node', 'btcreg')}")))
        self.mine("btcreg", 101)
        self.at("btcreg", 101, 900)
        self.sh("sudo rm /etc/haskoin-store/btcreg.env")

    def remove_both(self):
        out = self.script("--remove --networks 'btcreg bchreg'")
        for net in ("btcreg", "bchreg"):
            if net not in out:
                raise RuntimeError(f"the script did not name {net} on removal")
            for part in ("store", "node", "valkey"):
                if self.installed(self.pkg(part, net)):
                    raise RuntimeError(f"{self.pkg(part, net)} is still installed")
            for name in sum(self.volumes(net).values(), []):
                if not self.have_volume(name):
                    raise RuntimeError(f"volume {name} was deleted by --remove")

    # -- the run

    def main(self):
        c = self.checks
        steps = [
            ("host: the packages and the signed repository, served on 127.0.0.1", self.build),
            ("machine: image verified, disk, boot", self.machine),
            ("address: host.containers.internal in a pod of the machine and of a user", self.address),
            ("1. Valkey, with a password, on every address", self.start_valkey),
            ("2. the node: release archive, its own unit, 101 blocks", self.node),
            ("3. the blocks folder: ACLs and the SELinux label, for uid 1001", self.blocks_folder),
            ("4. the firewall: what the pod needs", lambda: self.open_ports(6379, RPC_PORT, ZMQ_PORT)),
            ("5. the outside files, mode 600", self.files),
            ("6. install-pod --outside: btcreg on both, bchreg on the Valkey", self.install_outside),
            ("the node's new block file after the store started", self.new_files),
            ("--no-outside: the store stops, the commands printed run, healthy on the pod's own", self.back),
            ("--remove: no package, the volumes kept", self.remove_both),
            ("SELinux enforcing, no denial since the boot", self.selinux),
        ]
        try:
            for name, fn in steps:
                c.run(name, fn)
        finally:
            if self.server:
                self.server.terminate()
            self.vm.destroy(self.keep)
        c.note("not run: --mode user --outside on the Quadlet path (the files and the image come from GitHub and "
               "ghcr.io at a pushed commit)")
        if self.measured:
            c.note(self.measured)
        log(c.summary())
        return 1 if c.failed else 0

    def diagnostics(self):
        super().diagnostics()
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        self.vm.sh("tester", "sudo systemctl status --no-pager haskoin-store-valkey bitcoin-btcreg || true; "
                             "sudo journalctl --no-pager -n 40 -u bitcoin-btcreg || true; "
                             "sudo journalctl --no-pager -n 60 -u haskoin-store-btcreg || true; "
                             "sudo journalctl --no-pager -n 60 -u haskoin-store-bchreg || true; "
                             "sudo ausearch -m avc -ts boot 2>&1 | tail -30; sudo ss -ltn", check=False)
