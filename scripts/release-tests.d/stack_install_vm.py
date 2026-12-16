"""stack-install-vm: the recipe "From source (Stack or Cabal)" of docs/installing.md, typed as written in a fresh
virtual machine, as the machine's ordinary user with sudo, on the network btcreg (the doc's "Another network"
table and its btcreg bitcoin.conf, PORT=3004, HOST=127.0.0.1).

THE COMMANDS BELOW MIRROR docs/installing.md AND MUST CHANGE WITH IT. Steps 6 to 11 of the doc are steps 4 to 9 of
the Nix recipe with other paths, so they are taken from nix_install_vm.py and changed the way the doc says; each
change must find its text there (swap), or the run stops before the machine is made. What differs from the doc,
and why:

  - `btc` is replaced by `btcreg` everywhere (as in nix_install_vm.py), the settings and the unit are the doc's
    btcreg ones, and `v3.0.0` is replaced by --ref (master by default), so that before a release the build
    compiles: it takes hours (the timeout is 3 h) and the machine has 8 processors, 16 GB and an 80 GB disk;
  - `journalctl -f` is run as `journalctl --no-pager -n 20`, as a follow never ends.

Each step of the doc is one line of the summary; then, in order: 101 blocks and /health with "ok": true; a reboot
(the doc promises "now and at every boot"); the doc's removal. On Fedora, at the end, no SELinux denial since the
recipe's last step. The doc says nothing of SELinux for this recipe; a denial here is a fault of the doc.
"""

import json
import time

from checks import Checks, log
from nix_install_vm import (
    BITCOIN_CLI as NIX_BITCOIN_CLI,
    NET,
    PORT,
    STEP4 as NIX_STEP4,
    STEP5 as NIX_STEP5,
    STEP6 as NIX_STEP6,
    STEP7 as NIX_STEP7,
    STEP8 as NIX_STEP8,
    STEP9 as NIX_STEP9,
    STEP10 as NIX_STEP10,
    UNITS,
)
from vm import DISTROS, Machine

HOURS = 3600


def swap(text, old, new):
    """text with old replaced by new, which must be there: the doc's changes to the Nix recipe."""
    if old not in text:
        raise RuntimeError(f"nix_install_vm.py no longer has {old!r}: change stack_install_vm.py with the doc")
    return text.replace(old, new)


NIX_CLI = "/nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoin-cli"
CLI = "/usr/local/bin/bitcoin-cli"
DATADIR = f"/var/lib/haskoin-store/{NET}/.bitcoin"
BITCOIN_CLI = swap(NIX_BITCOIN_CLI, NIX_CLI, CLI)

STEP1 = {
    "ubuntu": """sudo apt-get update
sudo apt-get install -y build-essential curl git gnupg netbase xz-utils jq pkg-config \\
  libffi-dev libgmp-dev libncurses-dev libnuma-dev zlib1g-dev librocksdb-dev libsecp256k1-dev
""",
    "fedora": """sudo dnf install -y gcc gcc-c++ make perl git gnupg2 xz tar jq pkgconf-pkg-config \\
  gmp-devel libffi-devel ncurses-devel numactl-devel zlib-ng-compat-devel rocksdb-devel libsecp256k1-devel
""",
}
STEP1["ubuntu-latest"] = STEP1["ubuntu"]

STEP2 = "curl -sSfL https://get.haskellstack.org/ | sh\n"

STEP3 = """git clone --branch {ref} https://github.com/jprupp/haskoin-store.git
cd haskoin-store
stack install
sudo install -m 0755 ~/.local/bin/haskoin-store /usr/local/bin/haskoin-store
"""

STEP4 = """cd /tmp
curl -sSfLO https://bitcoincore.org/bin/bitcoin-core-32.1/bitcoin-32.1-x86_64-linux-gnu.tar.gz
curl -sSfLO https://bitcoincore.org/bin/bitcoin-core-32.1/SHA256SUMS
sha256sum --ignore-missing --check SHA256SUMS
tar -xzf bitcoin-32.1-x86_64-linux-gnu.tar.gz
sudo install -m 0755 bitcoin-32.1/bin/bitcoind bitcoin-32.1/bin/bitcoin-cli /usr/local/bin/
"""
# what sha256sum must say (the doc says so)
STEP4_OK = "bitcoin-32.1-x86_64-linux-gnu.tar.gz: OK"

STEP5 = {
    "ubuntu": """sudo apt-get install -y valkey-server
sudo systemctl disable --now valkey-server
""",
    "fedora": """sudo dnf install -y valkey policycoreutils-python-utils
sudo systemctl disable --now valkey
sudo semanage fcontext -a -t redis_var_run_t '/run/haskoin-[^/]+-valkey(/.*)?'
""",
}
STEP5["ubuntu-latest"] = STEP5["ubuntu"]

# steps 6, 7, 8 of the doc: steps 4, 5, 6 of the Nix recipe, as they are
STEP6 = NIX_STEP4
STEP7 = NIX_STEP5
STEP8 = NIX_STEP6

# step 9: step 7 of the Nix recipe with three other ExecStart lines
STEP9 = NIX_STEP7
for old, new in [
    (f"ExecStart=/nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoind -datadir={DATADIR}",
     f"ExecStart=/usr/local/bin/bitcoind -datadir={DATADIR}"),
    (f"ExecStart=/nix/var/nix/profiles/haskoin-valkey/bin/valkey-server /etc/haskoin-store/{NET}-valkey.conf",
     f"ExecStart=/usr/bin/valkey-server /etc/haskoin-store/{NET}-valkey.conf"),
    ("ExecStart=/nix/var/nix/profiles/haskoin-store/bin/haskoin-store",
     "ExecStart=/usr/local/bin/haskoin-store"),
]:
    STEP9 = swap(STEP9, old, new)

# step 10: step 8 as it is; step 11: step 9 with the other bitcoin-cli
STEP10 = NIX_STEP8
STEP11 = [swap(command, NIX_CLI, CLI) if NIX_CLI in command else command for command in NIX_STEP9]
# "Another network": generatetoaddress with the other bitcoin-cli
BLOCKS = swap(NIX_STEP10, NIX_CLI, CLI)

REMOVE = f"""sudo systemctl disable --now haskoin-{NET}-store haskoin-{NET}-valkey \\
  haskoin-{NET}-node haskoin-{NET}.target
sudo rm /etc/systemd/system/haskoin-{NET}-*.service /etc/systemd/system/haskoin-{NET}.target
sudo systemctl daemon-reload
sudo rm /usr/local/bin/haskoin-store /usr/local/bin/bitcoind /usr/local/bin/bitcoin-cli
"""


class StackInstallVm:
    def __init__(self, distro, repo, cache, keep, cpus, memory, ref):
        self.distro = DISTROS[distro]
        self.repo = repo
        self.keep = keep
        self.ref = ref
        run = cache / "runs" / f"stack-install-{distro}-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = Machine(self.distro, cache, run, cpus, memory)
        self.checks = Checks(f"stack-install {distro}: {self.distro.name}, {ref}", self.diagnostics)
        self.fedora = distro == "fedora"
        # when the recipe was done, for the SELinux check
        self.since = None

    def sh(self, script, **kw):
        return self.vm.sh("tester", script, **kw)

    def until(self, what, limit, test):
        deadline = time.monotonic() + limit
        while not test():
            if time.monotonic() > deadline:
                raise RuntimeError(f"after {limit} s: {what}")
            time.sleep(5)
        log(f"  {what}")

    def healthy(self):
        """Whether /health answers with "ok": true."""
        return self.vm.ok("tester", f"curl -s --max-time 10 localhost:{PORT}/health | "
                                    "jq -e '.ok == true' > /dev/null")

    # -- the steps

    def main(self):
        c = self.checks
        key = self.distro.key
        try:
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("1. the system packages", lambda: self.sh(STEP1[key], timeout=HOURS))
            c.run("2. Stack", lambda: self.sh(STEP2, timeout=HOURS))
            c.run("3. the store: stack install (compiles GHC's libraries; hours)", self.build)
            c.run("4. Bitcoin Core 32.1, checked against SHA256SUMS", self.bitcoin_core)
            c.run("5. Valkey from the distribution, its own service off", lambda: self.sh(STEP5[key], timeout=HOURS))
            c.run("6. the user and its folders", lambda: self.sh(STEP6))
            c.run("7. bitcoin.conf of btcreg", lambda: self.sh(STEP7))
            c.run("8. Valkey's settings", lambda: self.sh(STEP8))
            c.run("9. the systemd units", lambda: self.sh(STEP9))
            c.run("10. start them, now and at every boot", self.start)
            c.run("11. check that it runs", self.check)
            c.run("101 blocks: /health says ok", self.blocks)
            c.run("reboot: the services are back, /health ok", self.reboot)
            c.run("remove: no unit, the programs gone, the data kept", self.remove)
            if self.fedora:
                c.run("SELinux enforcing, no denial", self.selinux)
        finally:
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def machine(self):
        self.vm.make()
        self.vm.boot()

    def build(self):
        self.sh(STEP3.format(ref=self.ref), timeout=3 * HOURS)
        self.sh("ls -l /usr/local/bin/haskoin-store /usr/local/bin/stack")

    def bitcoin_core(self):
        out = self.sh(STEP4, timeout=HOURS)
        if STEP4_OK not in out:
            raise RuntimeError(f"sha256sum did not say {STEP4_OK!r}, as the doc promises")
        self.sh("bitcoind --version | head -1")

    def start(self):
        self.sh(STEP10)
        self.since = self.sh("date +%H:%M:%S", echo=False).strip()

    def check(self):
        self.until("the node answers", 300, lambda: self.vm.ok("tester", BITCOIN_CLI + " getblockchaininfo"))
        for command in STEP11:
            self.sh(command, check=command != STEP11[0])

    def blocks(self):
        self.sh(BLOCKS)
        self.until("/health says ok", 300, self.healthy)
        health = json.loads(self.sh(f"curl -s localhost:{PORT}/health", echo=False))
        if health.get("ok") is not True:
            raise RuntimeError(f"/health: {health}")

    def reboot(self):
        self.vm.reboot()
        self.sh(f"systemctl is-enabled haskoin-{NET}.target " + " ".join(f"{u}.service" for u in UNITS))
        self.until("the three services are active", 300,
                   lambda: self.vm.ok("tester", "systemctl is-active " + " ".join(f"{u}.service" for u in UNITS)))
        self.until("/health says ok again", 300, self.healthy)

    def remove(self):
        self.sh(REMOVE, timeout=1800)
        left = self.sh("systemctl list-units --all --no-legend 'haskoin*'; "
                       "systemctl list-unit-files --no-legend 'haskoin*'; "
                       "ls /etc/systemd/system | grep haskoin || true; "
                       "ls /usr/local/bin/haskoin-store /usr/local/bin/bitcoind /usr/local/bin/bitcoin-cli "
                       "2>/dev/null || true").strip()
        if left:
            raise RuntimeError(f"left after the removal:\n{left}")
        self.sh(f"sudo test -d /var/lib/haskoin-store/{NET}")

    def selinux(self):
        self.sh('test "$(getenforce)" = Enforcing')
        out = self.sh(f"sudo ausearch -m avc -ts {self.since} 2>&1 || true")
        if "denied" in out:
            raise RuntimeError("SELinux denials")

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", "sudo systemctl status --no-pager 'haskoin*' || true; "
                              "sudo journalctl --no-pager -n 100 -u 'haskoin*' || true; "
                              "sudo ausearch -m avc -ts recent 2>&1 | tail -n 30 || true", check=False)
