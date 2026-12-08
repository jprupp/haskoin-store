"""pod-user and pod-system: the Podman pod for real, in a fresh virtual
machine of Fedora 45, Debian 13 or Ubuntu 26.04, from nothing to a deleted
machine.

What it proves, in order (README, "Running in a Podman pod"):

  1. With Podman installed from the distribution, as the README asks and
     nothing more, scripts/pod-test passes as tester, an ordinary user
     with sudo: for one user (pod-user), or for the machine (pod-system,
     --system). Its first install builds the image with Nix in a container,
     from an empty Nix store. pod-test installs the pods of regtest of both
     chains, mines on them, checks the nodes, the ports, the stop and start,
     an install again and an upgrade, and keeps the pods (--keep).
  2. A reboot, with nobody logged in: each pod is back by itself, checked
     by checker before tester logs in (for one user, a login would start
     tester's systemd itself; for the machine, the pods are units of the
     machine's systemd, haskoin-btcreg and haskoin-bchreg); then pod-test
     --after-reboot, which finds each store healthy at the height of
     before, on Fedora with SELinux enforcing and no denial since the boot,
     uninstalls, and checks that nothing is left.

The source is this checkout's HEAD, copied into the machine with git
archive, then made a repository of its own with no commit: pod-test and the
installer take the files that git tracks. What tester needs, the README
says: sub-ids (useradd gave them; else the README's usermod), for its own
rootless Podman, in which the installer builds the image even for the
machine (pod-system), then loads it into root's; for one user, lingering
too (sudo loginctl enable-linger, as on Fedora over ssh).
"""

import subprocess
import time

from checks import Checks, log
from vm import DISTROS, Machine

# Podman and pasta from the distribution, git for the copy of the source
# (and curl, which pod-test uses); uidmap holds newuidmap on Debian and
# Ubuntu, where podman only recommends it
PACKAGES = {
    "fedora": "sudo dnf install podman passt git curl",
    "debian": "sudo apt-get install podman passt uidmap git curl",
    "ubuntu": "sudo apt-get install podman passt uidmap git curl",
}


class PodVm:
    def __init__(self, distro, system, repo, cache, keep, cpus, memory, max_jobs=2):
        self.distro = DISTROS[distro]
        self.system = system
        self.repo = repo
        self.keep = keep
        mode = "system" if system else "user"
        stamp = time.strftime("%Y%m%d-%H%M%S")
        self.run = cache / "runs" / f"pod-{mode}-{distro}-{stamp}"
        self.vm = Machine(self.distro, cache, self.run, cpus, memory)
        self.test = "scripts/pod-test" + (" --system" if system else "")
        self.max_jobs = max_jobs
        self.checks = Checks(f"pod-{mode} {distro}: {self.distro.name}", self.diagnostics)

    def main(self):
        c = self.checks
        try:
            c.run("source: git archive of HEAD", self.source)
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("Podman from the distribution", self.podman)
            c.run("tester: sub-ids" + ("" if self.system else " and lingering"), self.for_one_user)
            c.run(f"{self.test} --keep: the first install builds from nothing", self.pod_test, "--keep")
            c.run("reboot, nobody logged in: the pods are back by themselves", self.after_reboot)
            c.run(f"{self.test} --after-reboot: healthy, then uninstalled, nothing left",
                  self.pod_test, "--after-reboot")
        finally:
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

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
        self.vm.copy_in("tester", self.run / "src", "haskoin-store")

    def podman(self):
        self.vm.sh("tester", PACKAGES[self.distro.key], timeout=1800)
        # On Debian, Podman brings dbus-user-session, whose bus of the user
        # starts with the user's systemd: tester's started before it was
        # installed, and a person would log in again. Without the bus,
        # rootless Podman falls back to cgroupfs, and podman exec fails.
        self.vm.sh("tester", "systemctl --user start dbus.socket || true")
        self.vm.sh("tester", "podman --version && cd haskoin-store && git init -q && git add -A")

    def for_one_user(self):
        out = self.vm.sh("tester", 'grep "^$USER:" /etc/subuid /etc/subgid || true')
        if out.count(":") < 4:
            self.vm.sh("tester", "sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "
                       "$USER && podman system migrate")
        if not self.system:
            self.vm.sh("tester", "sudo loginctl enable-linger $USER")

    def pod_test(self, option):
        # the first install compiles everything: most of an hour
        nix = f" --nix-option max-jobs {self.max_jobs}" if option == "--keep" else ""
        self.vm.sh("tester", f"cd haskoin-store && {self.test} {option}{nix}", timeout=3 * 3600)

    def after_reboot(self):
        self.vm.reboot()
        if self.system:
            units = "haskoin-btcreg haskoin-bchreg"
            check = f"systemctl is-active {units}"
        else:
            # tester's own systemd, without logging tester in: lingering
            # started it, and its runtime folder is there only then
            units = "haskoin-btcreg-pod haskoin-bchreg-pod"
            check = ("sudo -u tester XDG_RUNTIME_DIR=/run/user/$(id -u tester) "
                     f"systemctl --user is-active {units}")
        deadline = time.monotonic() + 600
        while True:
            states = self.vm.sh("checker", f"{check} || true", echo=False).split()
            if states == ["active", "active"]:
                log(f"  active after the reboot: {units}")
                return
            if time.monotonic() > deadline:
                raise RuntimeError(f"after 600 s: {units}: {states}")
            time.sleep(2)

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", "sudo journalctl --no-pager -n 150 || true")
