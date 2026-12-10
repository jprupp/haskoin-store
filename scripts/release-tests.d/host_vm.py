"""host-vm: the installation on the host of docs/installing.md, on a fresh virtual machine
of Ubuntu 26.04 or Fedora 45, from nothing to a deleted machine.

What it proves, in order (docs/installing.md, "On the host: Ubuntu 26.04 or
Fedora 45", with its part "Two nodes on one host"):

  1. Every command block of that part that is marked for the system, read
     from docs/installing.md itself, typed by tester, an ordinary user with
     sudo, in the order of the page: the libraries of the build, Stack, the build
     of the store with Stack, Valkey, Bitcoin Core, the user, the
     configuration and the units of Bitcoin; then Bitcoin Cash Node and its
     units beside it.
  2. Both nodes, Valkey and both stores active; 101 blocks mined on each
     node; each store at its node's height, with /health ok.
  3. A reboot, with nobody logged in: every service back, and each store
     follows one block more.

The page's commands are for the main networks, and the test runs them
on regtest, as the page says to do for a test network: `regtest=1` first
in each bitcoin.conf and `[regtest]` in place of `[main]`, and the
networks named `btcreg` and `bchreg` where the page names `btc` and
`bch`. The source is this checkout's HEAD, copied into the machine with
git archive where the page clones it from GitHub. Nothing else of a
command is changed.

A block of the page is marked for the systems that it is for by the
line `<!-- host-vm: ubuntu -->`, `fedora` or `both` before it. A block
runs as one script in a login shell of tester, with `set -e`, in the
folder where the block before it ended, as in one terminal.
"""

import json
import re
import subprocess
import time

from checks import Checks, log
from vm import DISTROS, Machine

SECTION = "## On the host: Ubuntu 26.04 or Fedora 45"
MARK = re.compile(r"^<!-- host-vm: (ubuntu|fedora|both) -->\n```sh\n(.*?)^```", re.M | re.S)

# The two networks on regtest: their node's client, the store's port.
NETWORKS = {
    "btcreg": {"cli": "/opt/bitcoin-core/bin/bitcoin-cli", "api": 3000},
    "bchreg": {"cli": "/opt/bitcoin-cash-node/bin/bitcoin-cli", "api": 3001},
}
# A regtest address of nobody's: the blocks are mined to it, with the
# node's wallet off as the page has it.
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
# where tester's shell is between two blocks of the page
CWD = "~/.host-vm-cwd"


def readme_blocks(readme, distro):
    """The command blocks of the part of the host for this system, in their
    order: from the heading of the part to the next heading of its level."""
    start = readme.index(SECTION)
    end = readme.find("\n## ", start + len(SECTION))
    part = readme[start:end if end >= 0 else len(readme)]
    blocks = [body for system, body in MARK.findall(part) if system in (distro, "both")]
    if not blocks:
        raise RuntimeError(f"docs/installing.md marks no block for {distro}")
    return blocks


def on_regtest(block):
    """The page's block for a main network, made a block for regtest, as
    the page says for a test network."""
    # the clone: the checkout is copied in instead
    block = "\n".join(line for line in block.splitlines() if not line.startswith("git clone "))
    # each bitcoin.conf: the option of the network first, then its section
    block = re.sub(r"(bitcoin\.conf > /dev/null <<'EOF'\n)", r"\1regtest=1\n", block)
    block = block.replace("[main]", "[regtest]")
    for net in ("btc", "bch"):
        block = re.sub(rf"(/var/lib/haskoin/{net})/", rf"\1reg/", block)
        block = re.sub(rf"@{net}\b", f"@{net}reg", block)
        block = re.sub(rf"^NET={net}$", f"NET={net}reg", block, flags=re.M)
    return block + "\n"


class HostVm:
    def __init__(self, distro, repo, cache, keep, cpus, memory):
        if distro not in ("ubuntu", "fedora"):
            raise SystemExit("host-vm: the host install of docs/installing.md is for ubuntu and fedora")
        self.distro = DISTROS[distro]
        self.repo = repo
        self.keep = keep
        stamp = time.strftime("%Y%m%d-%H%M%S")
        self.run = cache / "runs" / f"host-vm-{distro}-{stamp}"
        self.vm = Machine(self.distro, cache, self.run, cpus, memory)
        self.blocks = [on_regtest(b) for b in readme_blocks((repo / "docs/installing.md").read_text(), distro)]
        self.checks = Checks(f"host-vm {distro}: {self.distro.name}", self.diagnostics)

    def main(self):
        c = self.checks
        try:
            c.run("source: git archive of HEAD", self.source)
            c.run("machine: image verified, disk, boot", self.machine)
            for n, block in enumerate(self.blocks, 1):
                first = next(line for line in block.splitlines() if line.strip())
                c.run(f"readme block {n}: {first[:60]}", self.type_block, block)
            c.run("services active", self.active)
            for net in NETWORKS:
                c.run(f"{net}: 101 blocks, the store follows, /health ok", self.mine_and_follow, net, 101)
            c.run("reboot, nobody logged in: back, and one block more followed", self.after_reboot)
        finally:
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    # -- preparing

    def source(self):
        src = self.run / "src"
        src.mkdir(parents=True)
        archive = subprocess.Popen(["git", "-C", str(self.repo), "archive", "HEAD"], stdout=subprocess.PIPE)
        subprocess.run(["tar", "-x", "-C", str(src)], stdin=archive.stdout, check=True)
        if archive.wait() != 0:
            raise RuntimeError("git archive failed")

    def machine(self):
        self.vm.make()
        self.vm.boot()
        # where the page's `git clone` would put it
        self.vm.copy_in("tester", self.run / "src", "haskoin-store")
        # the build of the store has no git folder: Stack does not need one
        self.vm.sh("tester", f"echo ~ > {CWD}", echo=False)

    # -- the page

    def type_block(self, block):
        script = f'cd "$(cat {CWD})"\nset -e\n{block}pwd > {CWD}\n'
        # the build of the store downloads GHC and builds every library
        self.vm.sh("tester", script, timeout=4 * 3600)

    # -- the checks

    def active(self):
        units = ["bitcoin-core@btcreg", "haskoin-store@btcreg", "bitcoin-cash-node@bchreg",
                 "haskoin-store@bchreg", "valkey-server" if self.distro.key == "ubuntu" else "valkey"]
        deadline = time.monotonic() + 300
        while True:
            states = self.vm.sh("checker", f"systemctl is-active {' '.join(units)} || true", echo=False).split()
            if states == ["active"] * len(units):
                log(f"  active: {' '.join(units)}")
                return
            if time.monotonic() > deadline:
                raise RuntimeError(f"not all active after 300 s: {dict(zip(units, states))}")
            time.sleep(2)

    def cli(self, net):
        return f"sudo -u haskoin {NETWORKS[net]['cli']} -datadir=/var/lib/haskoin/{net}/.bitcoin"

    def mine_and_follow(self, net, blocks):
        cli = self.cli(net)
        # the node's RPC answers once it has started
        self.vm.sh("checker", f"{cli} -rpcwait getblockcount", timeout=300)
        self.vm.sh("checker", f"{cli} generatetoaddress {blocks} {ADDRESS} > /dev/null")
        want = int(self.vm.sh("checker", f"{cli} getblockcount", echo=False).strip())
        if self.follows(net, cli) != want:
            raise RuntimeError(f"not at {want}")

    def follows(self, net, cli, limit=600):
        """The store at its node's height, and /health ok."""
        api = NETWORKS[net]["api"]
        deadline = time.monotonic() + limit
        while True:
            node = self.vm.sh("checker", f"{cli} getblockcount", echo=False, check=False).strip()
            best = self.vm.sh("checker", f"curl -s http://127.0.0.1:{api}/block/best?notx=true", echo=False,
                              check=False)
            health = self.vm.sh("checker", f"curl -s http://127.0.0.1:{api}/health", echo=False, check=False)
            try:
                height = json.loads(best)["height"]
                ok = json.loads(health)["ok"]
            except (ValueError, KeyError, TypeError):
                height, ok = None, False
            if node.isdigit() and height == int(node) and ok is True:
                log(f"  {net}: the store at the node's height {height}, /health ok")
                return height
            if time.monotonic() > deadline:
                raise RuntimeError(f"after {limit} s: node {node!r}, store {best[:200]!r}, health {health[:300]!r}")
            time.sleep(2)

    def after_reboot(self):
        self.vm.reboot()
        self.active()
        for net in NETWORKS:
            self.mine_and_follow(net, 1)

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", "sudo systemctl --no-pager status 'haskoin-store@*' 'bitcoin-*' 'valkey*' || true")
        self.vm.sh("checker", "sudo journalctl --no-pager -n 150 -u 'haskoin-store@*' -u 'bitcoin-*' || true")
