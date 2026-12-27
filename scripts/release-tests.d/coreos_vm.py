"""coreos-vm: Fedora CoreOS (stable stream), booted by Ignition (spec of the distribution packages, section 10 and
"Tests"). The configuration of the boot is the Butane example of btcreg (coreos/haskoin-btcreg.bu), merged into
the test's own (an SSH key for the user core, Zincati masked so that the machine does not reboot under the test),
turned into Ignition by Butane (of the nixpkgs that the flake pins) and handed to QEMU as firmware configuration.
Nothing is installed by hand. The pod's image and the Quadlet files of the script come from ghcr.io and GitHub as for a
user (the script itself is served from this computer: the checkout's, which GitHub does not have yet).

  1 the example only: the pod runs and the store is healthy at 101 blocks, with no command typed
  2 the script as core, system mode, bchreg: image-based, no package manager, healthy at 101
  3 the script for btcreg, whose files Ignition wrote: takes them through its "another layout" branch, or as its
    own (Podman 6 lists a folder's files as an application of that name): unchanged, or replaced when they differ
    from GitHub's at the image's commit; the test says which, and the pod is healthy after; then --rpc-user works
  4 rpm-ostree status shows no layered package
  5 P2P and API over IPv4 (the bridge of a pod of the machine has no IPv6); podman auto-update --dry-run lists
    both pods' containers
  6 a reboot: both pods are back
  7 --remove for both: the units are gone, the volumes stay
  8 SELinux enforcing throughout, no denial
"""

import json
import re
import shlex
import subprocess
import time

from checks import Checks, log, workspace_flake
from package_bases import coreos_image
from pod_vm import PORTS, PodVm
from vm import Distro, Machine, die_with_parent, free_port

RPC_USER = "rpctest"
NETS = ("btcreg", "bchreg")
# an SELinux denial of ours: a container's process or file, Podman and its helpers, or our programs and files
OURS = re.compile(r"container_|spc_t|podman|conmon|netavark|aardvark|crun|quadlet|haskoin|bitcoin|valkey")


class CoreosMachine(Machine):
    """A machine of Fedora CoreOS: one user, core, with sudo; the configuration is Ignition's, at the first boot."""

    def __init__(self, cache, run, cpus, memory):
        super().__init__(Distro("coreos", "Fedora CoreOS", "", "", "sha256", False), cache, run, cpus, memory)
        self.ignition = run / "config.ign"
        self.version = None

    def make(self, ignition_of):
        image, self.version = coreos_image(self.cache)
        self.run.mkdir(parents=True, exist_ok=True)
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "release-tests", "-f", str(self.key)],
                       check=True)
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", str(image),
                        str(self.run / "disk.qcow2"), "60G"], check=True)
        ignition_of(self.key.with_suffix(".pub").read_text().strip(), self.ignition)

    def ssh_cmd(self, user, command):
        return super().ssh_cmd("core", command)

    def boot(self):
        self.port = free_port()
        cmd = [
            "qemu-system-x86_64", "-enable-kvm", "-cpu", "host", "-smp", str(self.cpus), "-m", f"{self.memory}G",
            "-drive", f"file={self.run / 'disk.qcow2'},if=virtio",
            "-fw_cfg", f"name=opt/com.coreos/config,file={self.ignition}",
            "-nic", f"user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:{self.port}-:22",
            "-display", "none", "-serial", f"file:{self.run / 'console.log'}",
        ]
        self.qemu = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, preexec_fn=die_with_parent)
        self.wait_ssh(limit=900)


class CoreosVm(PodVm):
    def __init__(self, repo, cache, keep, cpus, memory):
        super().__init__("system", "ubuntu", repo, cache, keep, cpus, memory, prefix="coreos")
        self.distro = Distro("coreos", "Fedora CoreOS", "", "", "sha256", False)
        self.run = cache / "runs" / f"coreos-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = CoreosMachine(cache, self.run, cpus, memory)
        self.checks = Checks("coreos-vm: Fedora CoreOS, stable stream", self.diagnostics)
        self.port = free_port()
        self.url = f"http://10.0.2.2:{self.port}"
        self.server = None
        self.said = ""

    def unit(self, net, what):
        return f"haskoin-{net}-{what}.service"

    def running(self, net):
        return self.vm.ok("tester", self.systemctl(f"is-active --quiet {self.unit(net, 'pod')}"))

    # -- the boot

    def butane(self, key, out):
        """Ignition of the test's configuration with the example merged in, written to out."""
        work = self.run / "butane"
        work.mkdir()
        example = self.repo / "coreos" / "haskoin-btcreg.bu"
        (work / "example.ign").write_bytes(self.butane_run(example.read_bytes(), work))
        test = ("variant: fcos\nversion: 1.6.0\nignition:\n  config:\n    merge:\n      - local: example.ign\n"
                f"passwd:\n  users:\n    - name: core\n      ssh_authorized_keys:\n        - {key}\n"
                "systemd:\n  units:\n    - name: zincati.service\n      enabled: false\n      mask: true\n")
        out.write_bytes(self.butane_run(test.encode(), work, files=work))

    def butane_run(self, text, work, files=None):
        # Butane of the nixpkgs that the flake pins, built apart: the messages of Nix on stderr are no
        # warnings of Butane
        if not getattr(self, "butane_bin", None):
            build = ["nix", "build", "--no-link", "--print-out-paths", "--inputs-from", workspace_flake(self.repo),
                     "nixpkgs#butane"]
            out = subprocess.run(build, check=True, capture_output=True, text=True)
            self.butane_bin = out.stdout.split()[-1] + "/bin/butane"
        cmd = [self.butane_bin, "--strict"] + (["--files-dir", str(files)] if files else [])
        r = subprocess.run(cmd, input=text, capture_output=True, cwd=work)
        if r.returncode != 0 or r.stderr.strip():
            raise RuntimeError(f"butane: {r.stderr.decode()}")
        return r.stdout

    def machine(self):
        self.vm.make(self.butane)
        self.vm.boot()
        log(f"  Fedora CoreOS {self.vm.version}")
        self.sh("grep -E '^(VARIANT_ID|VERSION_ID)=' /etc/os-release; podman --version; test -e /run/ostree-booted")
        # the script, served from here, as the one-liner is from GitHub
        site = self.run / "site"
        site.mkdir()
        (site / "install-pod").write_bytes((self.repo / "scripts" / "install-pod").read_bytes())
        self.server = subprocess.Popen(["python3", "-m", "http.server", str(self.port), "--bind", "127.0.0.1",
                                        "-d", str(site)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                       preexec_fn=die_with_parent)

    def script(self, flags):
        out = self.sh(f"curl -fsS {self.url}/install-pod | bash -s -- --no-prompt --mode system {flags}",
                      timeout=3600)
        self.said += out
        return out

    # -- the steps

    def mine(self, net, blocks):
        _, _, chain = PORTS[net]
        self.sh(self.podman(f"exec haskoin-{net}-node bitcoin-cli-{chain} -conf=/etc/haskoin/{net}/bitcoin.conf "
                            f"-datadir=/home/haskoin/.bitcoin generatetoaddress {blocks} "
                            "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"), echo=False)

    def step_example(self):
        self.until("btcreg: the pod runs, nobody typed anything", 1800, lambda: self.running("btcreg"))
        self.until("btcreg: node answers", 900, lambda: self.vm.ok("tester", self.podman(
            "healthcheck run haskoin-btcreg-node")))
        self.mine("btcreg", 101)
        self.at("btcreg", 101)

    def step_script_bchreg(self):
        out = self.script("--networks bchreg")
        if "Fedora CoreOS updates itself" not in out:
            raise RuntimeError("the script did not say that the system is Fedora CoreOS")
        if re.search(r"\b(dnf|apt|apt-get|rpm-ostree)\b", out):
            raise RuntimeError("the script names a package manager")
        self.until("bchreg: node answers", 900, lambda: self.vm.ok("tester", self.podman(
            "healthcheck run haskoin-bchreg-node")))
        self.mine("bchreg", 101)
        self.at("bchreg", 101)

    def step_script_btcreg(self):
        before = self.sh(self.systemctl(f"show -p InvocationID --value {self.unit('btcreg', 'pod')}"),
                         echo=False).strip()
        out = self.script("--networks btcreg")
        again = "installing them again" in out
        replaced = "btcreg: its files changed: replacing them" in out
        after = self.sh(self.systemctl(f"show -p InvocationID --value {self.unit('btcreg', 'pod')}"),
                        echo=False).strip()
        if (again or replaced) and after == before:
            raise RuntimeError("the script installed the files again and did not restart the pod")
        if not (again or replaced) and "btcreg: unchanged" not in out:
            raise RuntimeError("the script neither reinstalled the files, nor replaced them, nor said unchanged")
        self.checks.note("btcreg: the script took Ignition's files through its \"another layout\" branch" if again
                         else "btcreg: the script took Ignition's files as its own and replaced them (GitHub's files "
                         "at the image's commit differ from the checkout's example)" if replaced
                         else "btcreg: the script took Ignition's files as its own and changed nothing")
        self.until("btcreg: healthy after the script", 900, lambda: self.height(PORTS["btcreg"][1]) is not None)
        self.at("btcreg", 101, 900)
        out = self.script(f"--networks btcreg --rpc-user {RPC_USER}")
        self.until("btcreg: node answers after --rpc-user", 900, lambda: self.vm.ok("tester", self.podman(
            "healthcheck run haskoin-btcreg-node")))
        pw = self.sh("sudo cat /etc/haskoin-store/btcreg-node-rpc.secret", echo=False).strip()
        if pw in self.said:
            raise RuntimeError("the password is in the script's output")
        res = self.sh(f"curl -sf --max-time 20 --user {RPC_USER}:{pw} --data-binary "
                      "'{\"method\":\"getblockcount\"}' http://127.0.0.1:18443/", echo=False)
        if json.loads(res).get("result") != 101:
            raise RuntimeError(f"getblockcount answered {res}")
        self.at("btcreg", 101, 900)

    def step_ostree(self):
        out = self.sh("rpm-ostree status")
        if "LayeredPackages" in out or "layered" in out.lower() and "no layered" not in out.lower():
            raise RuntimeError("rpm-ostree status shows layered packages")

    def step_ports(self):
        # IPv4 only: a pod of the machine is on Podman's bridge network, which is IPv4 only (package_vm.py)
        for net in NETS:
            self.at(net, 101, 900)
            self.sh(f"timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/{PORTS[net][0]}'")
        self.checks.note("IPv4 only: a pod of the machine is on Podman's bridge, which is IPv4 only")
        out = self.sh(self.podman("auto-update --dry-run --format '{{.Unit}} {{.Container}}'"), timeout=600)
        for net in NETS:
            for part in ("node", "valkey", "store"):
                if f"haskoin-{net}-{part}" not in out:
                    raise RuntimeError(f"auto-update --dry-run does not list haskoin-{net}-{part}")

    def selinux(self):
        self.sh("test \"$(getenforce)\" = Enforcing")
        out = self.sh("sudo journalctl -b --no-pager -g 'avc: +denied' || true", echo=False)
        # Fedora CoreOS's own boot services (coreos-sshd-gen) cause denials of their own: only those that
        # touch our pods count, and every one of those does
        ours = [line for line in out.splitlines() if "denied" in line and OURS.search(line)]
        if ours:
            raise RuntimeError("SELinux denials:\n" + "\n".join(ours[:10]))

    def step_reboot(self):
        self.vm.reboot()
        for net in NETS:
            self.until(f"{net}: the pod is back", 900, lambda net=net: self.running(net))
            self.at(net, 101, 900)

    def step_remove(self):
        out = self.script("--remove --networks btcreg,bchreg")
        for net in NETS:
            state = self.sh(self.systemctl(f"show -p LoadState --value {self.unit(net, 'pod')}"),
                            echo=False).strip()
            if state != "not-found":
                raise RuntimeError(f"{net}: the pod's unit is {state}")
        volumes = self.sh(self.podman("volume ls -q"), echo=False).split()
        for net in NETS:
            for part in ("node", "store"):
                if f"haskoin-{net}-{part}" not in volumes:
                    raise RuntimeError(f"volume haskoin-{net}-{part} was deleted")

    def main(self):
        c = self.checks
        try:
            c.run("machine: image verified, Ignition, boot", self.machine)
            c.run("1: the example's pod runs, healthy at 101, nothing typed", self.step_example)
            c.run("2: the script, bchreg: image-based, no package manager", self.step_script_bchreg)
            c.run("3: the script on Ignition's files for btcreg; --rpc-user", self.step_script_btcreg)
            c.run("4: no layered package", self.step_ostree)
            c.run("5: ports over IPv4; auto-update lists both pods", self.step_ports)
            c.run("6: a reboot: both pods back", self.step_reboot)
            c.run("7: --remove for both: the volumes stay", self.step_remove)
            c.run("8: SELinux enforcing, no denial", self.selinux)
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
