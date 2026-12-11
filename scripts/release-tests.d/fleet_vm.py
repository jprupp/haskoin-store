"""fleet-vm: docs/fleet.md, case 2, in two fresh virtual machines of Ubuntu
26.04: one node shared by two stores of one fleet, one of them on another
machine, which reads the node's block files over NFS 4.2.

The machines, joined by a link of their own (Machine.link) on which they
have the addresses of the guide, apart from QEMU's network:

  node   192.0.2.10   Bitcoin Core, Valkey, the NFS server, store A
  store  192.0.2.21   store B, which reaches the node only over the link

In order:

  1. The store's build: the closure of the flake's haskoin-store, built in
     the container of Nix of the pod (the volume haskoin-nix), to stand in
     for the static store of Nix (fleet-package.sh puts it in place with
     the unit files of examples/fleet-units; Bitcoin Core is the project's
     release).
  2. The machines, the link, and the files of the guide's start on both.
  3. Every block of docs/fleet.md marked `<!-- fleet-vm: node -->`,
     `store` or `both`, in the order of the guide, each typed on its
     machine as one script with set -e; the secrets that the guide says
     to copy go from node to store, unseen, before each block of store.
     Then store A on the node's machine, as the README has it.
  4. 101 blocks: both stores healthy at the node's height, with the same
     best block, and a fleet of two (each sees the other's keeper).
  5. Blocks one at a time, the node's block files small (fastprune), so
     that files grow and a new one appears, about 250 blocks
     (fleet-probe.py, on the node's machine): store B takes each, within
     a second of the node, and the worst delays of both are noted.
  6. The node restarted: both stores follow the next block.
  7. On store's machine the mount is read only, and its user bitcoin has
     no other way to the node's files.

The guide is for Bitcoin's main network; the test runs it on regtest, as
host-vm does the README: `regtest=1` first in bitcoin.conf, `[regtest]`
for `[main]`, `btcreg` for `btc` in paths and units, and the RPC's port
18443 for 8332. It adds `fastprune=1` to the node's bitcoin.conf (block
files of 64 KiB). Nothing else of a block is changed.
"""

import json
import os
import re
import subprocess
import time
from pathlib import Path

from checks import Checks, log
from vm import DISTROS, Machine

GUIDE = "docs/fleet.md"
MARK = re.compile(r"^<!-- fleet-vm: (node|store|both) -->\n```sh\n(.*?)^```", re.M | re.S)
NET = "btcreg"
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
LINK = {"node": ("52:54:00:00:02:0a", "192.0.2.10"), "store": ("52:54:00:00:02:15", "192.0.2.21")}
# what the guide says to copy from the node's machine to each store's
SECRETS = ["/etc/haskoin-store/valkey.secret", "/etc/haskoin-store/node-rpc.secret"]
CLI = "sudo -u bitcoin bitcoin-cli -conf=/etc/bitcoin/bitcoin.conf"
# the unit files of examples/fleet-units and of the package
# haskoin-bitcoin-core, which fleet-package.sh puts in place
PACKAGE_FILES = [
    "examples/fleet-units/haskoin-store@.service",
    "examples/fleet-units/haskoin-store.sysusers",
    "examples/fleet-units/haskoin-store.tmpfiles",
    "packaging/nodes/haskoin-bitcoin-core/files/bitcoin.service",
    "packaging/nodes/haskoin-bitcoin-core/files/bitcoin.conf",
    "packaging/nodes/haskoin-bitcoin-core/debian/haskoin-bitcoin-core.sysusers",
    "packaging/nodes/haskoin-bitcoin-core/debian/haskoin-bitcoin-core.tmpfiles",
]
# the flake's store, built in the pod's container of Nix
NIX_IMAGE_LINE = "nix_image="


def guide_blocks(text):
    """The marked blocks of the guide, in order, made blocks for regtest."""
    blocks = [(where, on_regtest(body)) for where, body in MARK.findall(text)]
    if not blocks:
        raise RuntimeError(f"{GUIDE} marks no block for fleet-vm")
    return blocks


def on_regtest(block):
    block = re.sub(r"(bitcoin\.conf > /dev/null <<EOF\n)", r"\1regtest=1\nfastprune=1\n", block)
    block = block.replace("[main]", "[regtest]")
    block = re.sub(r"/btc([/@ .]|-blocks|$)", rf"/{NET}\1", block, flags=re.M)
    block = re.sub(r"@btc\b", f"@{NET}", block)
    block = block.replace(":8332", ":18443")
    # a test network's blocks are in a folder of its own
    block = block.replace("/var/lib/bitcoin/blocks", "/var/lib/bitcoin/regtest/blocks")
    return block + "\n"


class FleetVm:
    def __init__(self, repo, cache, keep, cpus, memory):
        self.repo = repo
        self.keep = keep
        stamp = time.strftime("%Y%m%d-%H%M%S")
        self.run = cache / "runs" / f"fleet-vm-{stamp}"
        ubuntu = DISTROS["ubuntu"]
        self.node = Machine(ubuntu, cache, self.run / "node", cpus, memory)
        self.store = Machine(ubuntu, cache, self.run / "store", cpus, memory)
        # short paths: a Unix socket's must fit in 108 bytes
        self.node.link(LINK["node"][0], self.run / "n.sock", self.run / "s.sock")
        self.store.link(LINK["store"][0], self.run / "s.sock", self.run / "n.sock")
        self.blocks = guide_blocks((repo / GUIDE).read_text())
        self.checks = Checks("fleet-vm: two machines of Ubuntu 26.04, one node, two stores", self.diagnostics)

    def machines(self):
        return {"node": self.node, "store": self.store}

    def main(self):
        c = self.checks
        try:
            c.run("the store's build: the flake's closure", self.closure)
            c.run("machines: two, booted, joined by a link", self.boot)
            c.run("the packages' stand-in on both; the node started", self.packages)
            for n, (where, block) in enumerate(self.blocks, 1):
                first = next(line for line in block.splitlines() if line.strip())
                c.run(f"guide block {n} on {where}: {first[:50]}", self.type_block, where, block)
            c.run("store A on the node's machine", self.store_a)
            c.run("101 blocks: both stores at the node's height, one fleet", self.first_blocks)
            c.run("the balancer: both stores serve; store B stopped, all answered", self.balancer)
            c.run("blocks one at a time: files grow and appear, store B takes each", self.one_at_a_time)
            c.run("the node restarted: both follow", self.node_restart)
            c.run("store B: the mount is read only, the node's files no other way", self.read_only)
        finally:
            if c.failed and os.environ.get("FLEET_VM_HOLD"):
                self.hold()
            for m in self.machines().values():
                m.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def hold(self):
        """After a failure, with FLEET_VM_HOLD set: the machines stay up for a
        person to look, until the file HOLD-END appears in the run's folder."""
        for name, m in self.machines().items():
            log(f"held: ssh -i {m.key} -p {m.port} checker@127.0.0.1   ({name})")
        log(f"held until {self.run / 'HOLD-END'} exists")
        while not (self.run / "HOLD-END").exists():
            time.sleep(5)

    # -- preparing

    def closure(self):
        files = self.run / "files"
        files.mkdir(parents=True)
        image = next(line.split("=", 1)[1] for line in (self.repo / "containers/pod/common.sh").read_text()
                     .splitlines() if line.startswith(NIX_IMAGE_LINE))
        src = self.run / "src"
        src.mkdir()
        archive = subprocess.Popen(["git", "-C", str(self.repo), "archive", "HEAD"], stdout=subprocess.PIPE)
        subprocess.run(["tar", "-x", "-C", str(src)], stdin=archive.stdout, check=True)
        if archive.wait() != 0:
            raise RuntimeError("git archive failed")
        script = ("set -e; p=$(nix build --no-write-lock-file --no-link --print-out-paths path:/src#haskoin-store); "
                  "echo $p > /files/haskoin-store-path; "
                  "tar -czf /files/haskoin-store-closure.tar.gz $(nix path-info -r $p)")
        subprocess.run(["podman", "run", "--rm", "--volume", "haskoin-nix:/nix",
                        "--security-opt", "seccomp=unconfined", "--security-opt", "label=disable",
                        "--security-opt", "systempaths=unconfined", "--cap-add", "SYS_ADMIN",
                        "--volume", f"{src}:/src:ro", "--volume", f"{files}:/files",
                        "--env", "NIX_CONFIG=experimental-features = nix-command flakes\nsandbox = true\n"
                        "max-jobs = 2\ncores = 8",
                        image, "sh", "-c", script], check=True)
        for name in ("fleet-package.sh", "fleet-probe.py"):
            (files / name).write_bytes((self.repo / "scripts/release-tests.d" / name).read_bytes())
        # the unit files, for fleet-package.sh
        for name in PACKAGE_FILES:
            (files / Path(name).name).write_bytes((self.repo / name).read_bytes())

    def boot(self):
        for m in self.machines().values():
            m.make()
        for name, m in self.machines().items():
            m.boot()
            mac, address = LINK[name]
            netplan = (f"network:\\n  version: 2\\n  ethernets:\\n    link0:\\n      match:\\n"
                       f"        macaddress: \"{mac}\"\\n      set-name: link0\\n"
                       f"      addresses: [{address}/24]\\n")
            m.sh("checker", f"printf '{netplan}' | sudo tee /etc/netplan/60-link.yaml > /dev/null && "
                 "sudo chmod 600 /etc/netplan/60-link.yaml && sudo netplan apply")
        self.node.sh("checker", "ping -c 1 -W 5 192.0.2.21")

    def packages(self):
        for name, m in self.machines().items():
            m.copy_in("checker", self.run / "files", "files")
            m.sh("checker", f"sudo sh files/fleet-package.sh {NET} {name}", timeout=900)
        self.node.sh("checker", f"sudo systemctl enable --now bitcoin.service && {CLI} -rpcwait getblockcount",
                     timeout=300)

    # -- the guide

    def copy_secrets(self):
        for path in SECRETS:
            if not self.node.ok("checker", f"sudo test -f {path}"):
                continue
            # through a pipe, never on a command line or in the log
            read = subprocess.Popen(self.node.ssh_cmd("checker", f"sudo cat {path}"), stdout=subprocess.PIPE)
            subprocess.run(self.store.ssh_cmd("checker", f"sudo install -D -m 600 /dev/stdin {path}"),
                           stdin=read.stdout, check=True)
            if read.wait() != 0:
                raise RuntimeError(f"could not read {path} on node")

    def type_block(self, where, block):
        targets = ["node", "store"] if where == "both" else [where]
        for name in targets:
            if name == "store":
                self.copy_secrets()
            self.machines()[name].sh("checker", f"set -e\ncd\n{block}", timeout=900)

    def store_a(self):
        self.node.sh("checker", f"sudo systemctl enable --now haskoin-store@{NET}")

    # -- the checks

    def height_of(self, m):
        out = m.sh("checker", "curl -s http://127.0.0.1:3000/block/best?notx=true", echo=False, check=False)
        try:
            return json.loads(out)["height"], json.loads(out)["hash"]
        except (ValueError, KeyError, TypeError):
            return None, None

    def healthy(self, m):
        out = m.sh("checker", "curl -s http://127.0.0.1:3000/health", echo=False, check=False)
        try:
            return json.loads(out)
        except ValueError:
            return None

    def mine(self, n):
        self.node.sh("checker", f"{CLI} generatetoaddress {n} {ADDRESS} > /dev/null", echo=False)
        return int(self.node.sh("checker", f"{CLI} getblockcount", echo=False).strip())

    def both_at(self, height, limit):
        deadline = time.monotonic() + limit
        while True:
            seen = {n: (self.height_of(m), (self.healthy(m) or {}).get("ok")) for n, m in
                    (("A", self.node), ("B", self.store))}
            if all(h == height and ok is True for (h, _), ok in seen.values()):
                if seen["A"][0][1] != seen["B"][0][1]:
                    raise RuntimeError(f"two best blocks at {height}: {seen}")
                return
            if time.monotonic() > deadline:
                raise RuntimeError(f"not both at {height}, healthy, within {limit} s: {seen}")
            time.sleep(1)

    def first_blocks(self):
        height = self.mine(101)
        self.both_at(height, 600)
        keepers = []
        for m in (self.node, self.store):
            fleet = next(c for c in self.healthy(m)["checks"] if c["type"] == "fleet")
            keepers.append(fleet["data"]["keeper"])
        if sorted(keepers) != [False, True]:
            raise RuntimeError(f"not one fleet with one keeper: keeper of A, B = {keepers}")
        log(f"  both at {height}; keeper of A, B: {keepers}")

    def through_nginx(self, n):
        """The status and the store that answered (the last address of the
        guide's header X-Haskoin-Store) of n requests through its nginx."""
        script = (f"for i in $(seq {n}); do curl -s -o /dev/null "
                  "-w '%{http_code} %header{x-haskoin-store}\\n' http://127.0.0.1/block/best; done")
        out = self.node.sh("checker", script, echo=False)
        return [(line.split(" ", 1) + [""])[:2] for line in out.splitlines() if line.strip()]

    def balancer(self):
        answers = self.through_nginx(20)
        stores = {who.split(",")[-1].strip() for _, who in answers}
        if {code for code, _ in answers} != {"200"} or not {"192.0.2.10:3000", "192.0.2.21:3000"} <= stores:
            raise RuntimeError(f"through nginx: {answers}")
        self.store.sh("checker", f"sudo systemctl stop haskoin-store@{NET}")
        try:
            answers = self.through_nginx(30)
            if {code for code, _ in answers} != {"200"}:
                raise RuntimeError(f"through nginx with store B stopped: {answers}")
            log(f"  store B stopped: 30 answers of 200, from {sorted({w for _, w in answers})}")
        finally:
            self.store.sh("checker", f"sudo systemctl start haskoin-store@{NET}")
        height = int(self.node.sh("checker", f"{CLI} getblockcount", echo=False).strip())
        self.both_at(height, 300)

    def one_at_a_time(self):
        out = self.node.sh("checker", f"sudo python3 files/fleet-probe.py {NET} {ADDRESS}", echo=False,
                           timeout=1800)
        probe = json.loads(out.strip().splitlines()[-1])
        log(f"  probe: {probe}")
        if probe["missed"]:
            raise RuntimeError(f"a store did not take a block within a minute: {probe['missed']}")
        if not probe["new_files"]:
            raise RuntimeError(f"no new block file appeared in {probe['blocks']} blocks")
        if probe["worst"]["B"] > 1:
            raise RuntimeError(f"store B took {probe['worst']['B']} s for a block, more than a second")
        self.checks.note(f"store B after a block: at most {probe['worst']['B']} s (store A {probe['worst']['A']} s), "
                         f"over {probe['blocks']} blocks one at a time and the new file {probe['new_files']}")

    def node_restart(self):
        self.node.sh("checker", f"sudo systemctl restart bitcoin.service && {CLI} -rpcwait getblockcount",
                     timeout=900)
        height = self.mine(1)
        self.both_at(height, 300)
        log(f"  both at {height} after the restart")

    def read_only(self):
        mount = self.store.sh("checker", f"findmnt -n -o FSTYPE,OPTIONS /srv/haskoin/{NET}-blocks", echo=False)
        log(f"  the mount: {mount.strip()}")
        if self.store.ok("checker", f"sudo touch /srv/haskoin/{NET}-blocks/x"):
            raise RuntimeError("root wrote into the node's folder")
        if self.store.ok("checker", "test -e /var/lib/bitcoin"):
            raise RuntimeError("the store's machine has a node's data folder")

    def diagnostics(self):
        for name, m in self.machines().items():
            if m.qemu is None or m.qemu.poll() is not None:
                continue
            log(f"\n== diagnostics of {name}")
            m.sh("checker", "sudo systemctl --no-pager status 'haskoin-store@*' bitcoin.service valkey-server "
                 "nfs-server || true")
            m.sh("checker", "sudo journalctl --no-pager -n 120 -u 'haskoin-store@*' -u bitcoin.service || true")
