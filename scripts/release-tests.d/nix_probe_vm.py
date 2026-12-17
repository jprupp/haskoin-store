"""nix-probe-vm: does the machine's Nix, as Fedora ships it, run our services with SELinux enforcing and no rule of
ours? The probe of spec § 4 "SELinux and Nix on Fedora" (specs/2026-12-17-installer-simplify.md): its outcome says
whether scripts/install-native must add SELinux rules on Fedora, and which.

The machine is the latest Fedora cloud image (suite-bases), SELinux enforcing, with no `semanage` rule of ours (the
Fedora lines of docs/installing.md, step 1, are NOT typed: that is the point). The steps:

  1 Fedora's packages: dnf install -y nix nix-daemon; systemctl enable --now nix-daemon (the service, not the socket)
  2 flakes and the binary cache (step 2 of the Nix recipe of docs/installing.md, as nix-install-vm types it)
  3 as root: nix build --profile of the store, bitcoind and Valkey (the recipe's profiles, from the cache)
  4 the three units of today's recipe, unchanged, on btcreg (nix_install_vm.py's steps 4 to 8, which mirror the doc)
  5 101 blocks mined; /health says ok and its check "blocks" is at height 101
  6 `ausearch -m avc` since the boot is empty

When a step fails the run says which (the line "FAILED" and the summary name it), and prints the diagnostics: the
state of the services, the journal, the labels (ls -Z) of Nix's folders and of the files the units run, and every AVC
denial since the boot, with what `audit2allow` would add for it. The denials decide § 4's case; the check of step 6
prints them too when everything else passed. Nothing is fixed on the way: no restorecon, no semanage.
"""

import json
import shlex
import time

from checks import Checks, log
from nix_install_vm import (BITCOIN_CLI, HOURS, PORT, STEP2, STEP3, STEP3_COMMAND, STEP4, STEP5, STEP6, STEP7,
                            STEP8, STEP10, UNITS)
from vm import DISTROS, Machine

STEP1 = """sudo dnf install -y nix nix-daemon jq
sudo systemctl enable --now nix-daemon
"""

# the files the units run, and Nix's own, with their labels
LABELS = """ls -ldZ /nix /nix/store /nix/var /nix/var/nix /nix/var/nix/daemon-socket /nix/var/nix/profiles \\
  /nix/var/nix/profiles/haskoin-* 2>&1
for p in haskoin-store haskoin-bitcoind haskoin-valkey; do
  d=$(readlink -f /nix/var/nix/profiles/$p 2>/dev/null) || continue
  ls -ldZ "$d" "$d"/bin "$d"/bin/* 2>&1 | head -12
done
ls -ldZ /etc/haskoin-store /etc/haskoin-store/* /var/lib/haskoin-store /var/lib/haskoin-store/btcreg 2>&1
ls -lZ /etc/systemd/system/haskoin-btcreg* 2>&1
"""

AVC = "sudo ausearch -m avc -ts boot 2>&1"


class NixProbeVm:
    def __init__(self, repo, cache, keep, cpus, memory, ref):
        self.distro = DISTROS["fedora"]
        self.repo = repo
        self.keep = keep
        self.ref = ref
        run = cache / "runs" / f"nix-probe-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = Machine(self.distro, cache, run, cpus, memory)
        self.checks = Checks(f"nix-probe: {self.distro.name}, {ref}", self.diagnostics)

    def sh(self, script, **kw):
        return self.vm.sh("tester", script, **kw)

    def until(self, what, limit, test):
        deadline = time.monotonic() + limit
        while not test():
            if time.monotonic() > deadline:
                raise RuntimeError(f"after {limit} s: {what}")
            time.sleep(5)
        log(f"  {what}")

    def blocks(self):
        """The check "blocks" of /health: its ok and its height, or None."""
        text = self.sh(f"curl -s --max-time 10 localhost:{PORT}/health", echo=False, check=False)
        try:
            health = json.loads(text)
            data = next(c for c in health["checks"] if c["type"] == "blocks")["data"]
            return health.get("ok") is True and data.get("blocks")
        except (ValueError, KeyError, StopIteration, TypeError):
            return None

    # -- the steps

    def main(self):
        c = self.checks
        try:
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("SELinux enforcing, no local rule of ours", self.enforcing)
            c.run("1. dnf install nix nix-daemon; systemctl enable --now nix-daemon", self.install_nix)
            c.run("2. flakes and the binary cache", lambda: self.sh(STEP2))
            c.run("3. as root: nix build --profile: the store, bitcoind, Valkey", self.build)
            c.run("4. the user, bitcoin.conf, Valkey's settings, the three units", self.recipe)
            c.run("4. start the three services, now and at every boot", lambda: self.sh(STEP8))
            c.run("5. 101 blocks: /health ok at height 101", self.mine)
            c.run("6. ausearch -m avc: no denial", self.avc)
        finally:
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def machine(self):
        self.vm.make()
        self.vm.boot()
        self.sh("grep -E '^(NAME|VERSION_ID)=' /etc/os-release; command -v ausearch")

    def enforcing(self):
        self.sh('test "$(getenforce)" = Enforcing')
        # semanage may be absent from the cloud image, which is as good: no rule of ours
        local = self.sh("command -v semanage > /dev/null && sudo semanage fcontext -l -C || true", echo=False)
        if local.strip():
            raise RuntimeError(f"local file-context rules exist before the probe:\n{local}")

    def install_nix(self):
        self.sh(STEP1, timeout=HOURS)
        # "open a new terminal": each command here is a new login shell
        self.sh("nix --version; systemctl is-active nix-daemon")

    def build(self):
        for profile, package, limit in STEP3:
            self.sh(STEP3_COMMAND.format(profile=profile, package=package, ref=self.ref), timeout=limit)
        self.sh("ls -l /nix/var/nix/profiles/haskoin-*")

    def recipe(self):
        for step in (STEP4, STEP5, STEP6, STEP7):
            self.sh(step)

    def mine(self):
        self.until("the node answers", 300, lambda: self.vm.ok("tester", BITCOIN_CLI + " getblockchaininfo"))
        self.sh(STEP10)
        self.until("/health ok at height 101", 300, lambda: self.blocks() == 101)

    def avc(self):
        out = self.sh(AVC, check=False)
        if "type=AVC" in out or "denied" in out:
            raise RuntimeError("SELinux denials since the boot (listed above and in the diagnostics)")

    def diagnostics(self):
        """After the first failure: the state, the labels and every denial with what audit2allow would write."""
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics: which step failed is in the line FAILED above; the denials decide the case of § 4")
        run = lambda script: self.vm.sh("checker", script, check=False)  # noqa: E731
        run("getenforce; sudo systemctl status --no-pager nix-daemon.service nix-daemon.socket "
            + " ".join(f"{u}.service" for u in UNITS) + " 2>&1 | head -120")
        run("sudo journalctl --no-pager -n 60 -u nix-daemon 2>&1; "
            "sudo journalctl --no-pager -n 100 -u 'haskoin*' 2>&1")
        run("sudo bash -c " + shlex.quote(LABELS))
        log("\n== AVC denials since the boot")
        run(AVC + " | head -300")
        # audit2allow needs a package that the image may not have: said, then installed (after the failure only)
        log("\n== what audit2allow would add for them (installs policycoreutils-python-utils after the failure)")
        run("sudo dnf install -y policycoreutils-python-utils > /dev/null 2>&1; "
            "sudo ausearch -m avc -ts boot 2>/dev/null | audit2allow 2>&1 | head -200")
        log("\n== the same, in the file-context terms: the labels the denied files carry")
        run("sudo ausearch -m avc -ts boot 2>/dev/null | grep -o 'tcontext=[^ ]*\\|scontext=[^ ]*\\|comm=\"[^\"]*\"' "
            "| sort | uniq -c | sort -rn | head -40")
