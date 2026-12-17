"""microos-vm: openSUSE MicroOS booted by Combustion (spec of the installer, section 6 and "Tests"). The
configuration of the first boot is microos/haskoin-btcreg.combustion, with the test's own lines before it (the
user tester, its SSH key and sudo; the system's own updates and reboots masked, so that the machine does not
reboot under the test), handed to QEMU as firmware configuration (opt/org.opensuse.combustion/script). The image
is MicroOS's own, with no container tools where one is published; the script installs Podman into the first
snapshot. The pod's image and the Quadlet files of the installer come from ghcr.io and GitHub as for a user (the
installer itself is served from this computer: the checkout's, which GitHub does not have yet).

  1 the Combustion script only: the pod runs and the store is healthy at 101 blocks, with no command typed
  2 scripts/install-pod as tester, defaults (system mode, the Quadlet path), btcreg: it installs no package (the
    snapshot and the installed packages are those of before), takes the files of Combustion as its own (Podman 6
    lists their folder as an application): unchanged, or replaced (and the pod restarted) when GitHub's files at
    the image's commit differ from the checkout's example; the test says which; it says that MicroOS updates
    itself; the pod is healthy after
  3 a reboot: the pod is back
  4 --remove: the units and the Quadlet files are gone, the volumes stay
  5 SELinux enforcing throughout; every denial found is printed, and one of ours fails the run
"""

import re
import subprocess
import time

from checks import Checks, log
from pod_vm import PodVm
from vm import DISTROS, Machine, die_with_parent, fetch_image, free_port

NET = "btcreg"
# an SELinux denial of ours: a container's process or file, Podman and its helpers, or our programs and files
OURS = re.compile(r"container_|spc_t|podman|conmon|netavark|aardvark|crun|quadlet|haskoin|bitcoin|valkey")
# what the test's part of the script does before the example's
FIRST_BOOT = """#!/bin/bash
# combustion: network
set -eu
# the test's own: whether the image had Podman, a user with its key and sudo, and no updates under the test
if command -v podman > /dev/null; then echo yes; else echo no; fi > /etc/release-tests-podman
command -v sudo > /dev/null || zypper --non-interactive install sudo
useradd -m -s /bin/bash tester
# /home is a subvolume that is not mounted yet: the key goes where sshd looks outside it, and the home folder
# is made at each boot
mkdir -p /etc/ssh/keys /etc/ssh/sshd_config.d /etc/tmpfiles.d
echo '{key}' > /etc/ssh/keys/tester
chmod 644 /etc/ssh/keys/tester
echo 'AuthorizedKeysFile /etc/ssh/keys/%u' > /etc/ssh/sshd_config.d/10-release-tests.conf
echo 'd /home/tester 0700 tester tester -' > /etc/tmpfiles.d/release-tests-home.conf
mkdir -p /etc/sudoers.d
echo 'tester ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/tester
chmod 440 /etc/sudoers.d/tester
systemctl enable sshd
systemctl mask transactional-update.timer rebootmgr.service
"""


class MicroosMachine(Machine):
    """A machine of MicroOS: one user, tester, with sudo; the configuration is Combustion's, at the first boot."""

    def __init__(self, cache, run, cpus, memory):
        super().__init__(DISTROS["microos"], cache, run, cpus, memory)
        self.script = run / "combustion-script"
        self.extra = []  # more QEMU options

    def make(self, script_of):
        image = fetch_image(self.distro, self.cache)
        self.run.mkdir(parents=True, exist_ok=True)
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "release-tests", "-f", str(self.key)],
                       check=True)
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", str(image),
                        str(self.run / "disk.qcow2"), "60G"], check=True)
        self.script.write_text(script_of(self.key.with_suffix(".pub").read_text().strip()))

    def ssh_cmd(self, user, command):
        return super().ssh_cmd("tester", command)

    def boot(self):
        self.port = free_port()
        cmd = [
            "qemu-system-x86_64", "-enable-kvm", "-cpu", "host", "-smp", str(self.cpus), "-m", f"{self.memory}G",
            "-drive", f"file={self.run / 'disk.qcow2'},if=virtio",
            "-fw_cfg", f"name=opt/org.opensuse.combustion/script,file={self.script}",
            "-nic", f"user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:{self.port}-:22",
            "-display", "none", "-serial", f"file:{self.run / 'console.log'}",
        ] + self.extra
        self.qemu = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, preexec_fn=die_with_parent)
        self.wait_ssh(limit=1200)


class MicroosVm(PodVm):
    def __init__(self, repo, cache, keep, cpus, memory):
        super().__init__("system", DISTROS["microos"], repo, cache, keep, cpus, memory, prefix="microos")
        self.run = cache / "runs" / f"microos-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = MicroosMachine(cache, self.run, cpus, memory)
        self.checks = Checks("microos-vm: openSUSE MicroOS", self.diagnostics)
        self.port = free_port()
        self.url = f"http://10.0.2.2:{self.port}"
        self.server = None
        self.said = ""

    def unit(self, what):
        return f"haskoin-{NET}-{what}.service"

    def running(self):
        return self.vm.ok("tester", self.systemctl(f"is-active --quiet {self.unit('pod')}"))

    # -- the boot

    def combustion(self, key):
        """The test's script: its own part, then the example's lines after its two header lines."""
        example = (self.repo / "microos" / f"haskoin-{NET}.combustion").read_text()
        *head, rest = example.split("\n", 2)
        if head != ["#!/bin/bash", "# combustion: network"]:
            raise RuntimeError(f"the example's first lines are not the script's header: {head}")
        return FIRST_BOOT.format(key=key) + rest

    def machine(self):
        self.vm.make(self.combustion)
        self.vm.boot()
        self.sh("grep -E '^(ID|VERSION_ID)=' /etc/os-release")
        # the root is read only, as an image-based system's
        self.sh("! touch /usr/release-tests 2> /dev/null")
        self.checks.note("the image had Podman before the script: " + self.sh("cat /etc/release-tests-podman",
                                                                              echo=False).strip())
        self.sh("podman --version")
        # the installer, served from here as the one-liner is from GitHub
        site = self.run / "site"
        site.mkdir()
        (site / "install-pod").write_bytes((self.repo / "scripts" / "install-pod").read_bytes())
        self.server = subprocess.Popen(["python3", "-m", "http.server", str(self.port), "--bind", "127.0.0.1",
                                        "-d", str(site)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                       preexec_fn=die_with_parent)

    def script(self, flags):
        out = self.sh(f"curl -fsS {self.url}/install-pod | bash -s -- --no-prompt {flags}", timeout=3600)
        self.said += out
        return out

    # -- the steps

    def state(self):
        """What a package install would change: the snapshot the root is of, and the installed packages."""
        return self.sh("findmnt -no SOURCE / ; rpm -qa | sort | sha256sum", echo=False)

    def step_combustion(self):
        self.until(f"{NET}: the pod runs, nobody typed anything", 1800, self.running)
        self.until(f"{NET}: node answers", 900, lambda: self.vm.ok("tester", self.podman(
            f"healthcheck run haskoin-{NET}-node")))
        self.mine(NET, 101)
        self.at(NET, 101)

    def step_installer(self):
        before = self.state()
        pod = self.sh(self.systemctl(f"show -p InvocationID --value {self.unit('pod')}"), echo=False).strip()
        out = self.script(f"--networks {NET}")
        if "openSUSE MicroOS updates itself" not in out:
            raise RuntimeError("the script did not say that the system is openSUSE MicroOS")
        # Podman 6 lists Combustion's folder as an application of that name, so the script takes its files as its
        # own: unchanged, or replaced when GitHub's at the image's commit differ from the checkout's example (an
        # image older than the checkout); "installing them again" only for another layout
        again = "installing them again" in out
        replaced = f"{NET}: its files changed: replacing them" in out
        if not (again or replaced) and f"{NET}: unchanged" not in out:
            raise RuntimeError("the script neither reinstalled the files, nor replaced them, nor said unchanged")
        self.checks.note(f"{NET}: the script took Combustion's files through its \"another layout\" branch" if again
                         else f"{NET}: the script took Combustion's files as its own and replaced them (GitHub's "
                         "files at the image's commit differ from the checkout's example)" if replaced
                         else f"{NET}: the script took Combustion's files as its own and changed nothing")
        if self.state() != before:
            raise RuntimeError("the script changed the snapshot or the packages of the machine")
        if re.search(r"\b(zypper|dnf|apt-get)\b", out):
            raise RuntimeError("the script names a package manager")
        if (again or replaced) and self.sh(self.systemctl(f"show -p InvocationID --value {self.unit('pod')}"),
                                           echo=False).strip() == pod:
            raise RuntimeError("the script installed the files again and did not restart the pod")
        self.at(NET, 101, 900)
        # a run again: nothing to do
        out = self.script(f"--networks {NET}")
        if f"{NET}: unchanged" not in out:
            raise RuntimeError("the run again did not say unchanged")

    def step_reboot(self):
        self.vm.reboot()
        self.until(f"{NET}: the pod is back", 900, self.running)
        self.at(NET, 101, 900)

    def step_remove(self):
        self.script(f"--remove --networks {NET}")
        state = self.sh(self.systemctl(f"show -p LoadState --value {self.unit('pod')}"), echo=False).strip()
        if state != "not-found":
            raise RuntimeError(f"the pod's unit is {state}")
        if self.sh(self.podman("quadlet list --format '{{.Path}}'") + " | grep / || true").strip():
            raise RuntimeError("Quadlet files left")
        if self.sh(self.podman("ps -q")).strip():
            raise RuntimeError("containers still run")
        volumes = self.sh(self.podman("volume ls -q"), echo=False).split()
        for part in ("node", "store"):
            if f"haskoin-{NET}-{part}" not in volumes:
                raise RuntimeError(f"volume haskoin-{NET}-{part} was deleted")

    def selinux(self):
        self.sh("test \"$(cat /sys/fs/selinux/enforce)\" = 1")
        out = self.sh("sudo journalctl --no-pager -g 'avc: +denied' || true", echo=False)
        found = [line for line in out.splitlines() if "denied" in line]
        for line in found[:20]:
            log("  denial: " + line[:300])
        ours = [line for line in found if OURS.search(line)]
        if ours:
            raise RuntimeError("SELinux denials of ours:\n" + "\n".join(ours[:10]))
        self.checks.note(f"SELinux enforcing; {len(found)} denial(s) in the journal, none of ours")

    def main(self):
        c = self.checks
        try:
            c.run("machine: image verified, Combustion, boot", self.machine)
            c.run("1: the script's pod runs, healthy at 101, nothing typed", self.step_combustion)
            c.run("2: the installer takes over: system mode, Quadlet path, nothing installed", self.step_installer)
            c.run("3: a reboot: the pod is back", self.step_reboot)
            c.run("4: --remove: the volumes stay", self.step_remove)
            c.run("5: SELinux enforcing, no denial of ours", self.selinux)
        finally:
            if self.server:
                self.server.terminate()
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("tester", "sudo podman ps -a; sudo journalctl --no-pager -n 120 -u 'haskoin-*' || true",
                   check=False)
