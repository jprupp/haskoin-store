"""A fresh virtual machine of a Linux distribution, for the tests of
scripts/release-tests: its cloud image, verified against the checksum that
the distribution publishes, a disk of its own on top of it, two users made
by cloud-init, and QEMU with KVM to run it, reached by ssh on a port of
127.0.0.1.

The two users:

  tester  an ordinary user with sudo, who types what the README says
  checker who checks, as root through sudo, without logging tester in: after
          a reboot, tester's services must be up with nobody of theirs
          logged in (not "admin": Ubuntu has a group of that name, and
          cloud-init then makes no such user)

Only the images are kept between runs, in CACHE/images. Everything else of a
run (the disk, the key, the seed of cloud-init, the console's log) is in a
folder of its own under CACHE/runs, deleted at the end unless kept.

What is set beyond the cloud image, so that the README's commands run with
no one at the keyboard, and nothing else:

  - the package managers answer yes by themselves (APT::Get::Assume-Yes,
    dnf's assumeyes), and apt waits for a lock that a job of the image
    holds instead of failing;
  - on Debian and Ubuntu cloud-init reads the package lists once
    (apt-get update), which a cloud image ships empty and any machine in
    use has.
"""

import hashlib
import os
import shlex
import shutil
import socket
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path


@dataclass
class Distro:
    key: str
    name: str
    url: str
    sums: str
    # the hash function of the published checksums
    algo: str
    # whether cloud-init reads apt's package lists at the first boot
    apt: bool


DISTROS = {
    # The release this project is developed on; the Generic image boots on BIOS.
    "fedora": Distro(
        "fedora",
        "Fedora 45",
        "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/"
        "Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2",
        "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/"
        "Fedora-Cloud-45-1.4-x86_64-CHECKSUM",
        "sha256",
        False,
    ),
    # Debian stable; "latest" is the newest point release, so a cached image
    # is checked against the published checksum at every run, and fetched
    # again when Debian has a newer one.
    "debian": Distro(
        "debian",
        "Debian 13 (trixie)",
        "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2",
        "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS",
        "sha512",
        True,
    ),
    "ubuntu": Distro(
        "ubuntu",
        "Ubuntu 26.04 LTS",
        "https://cloud-images.ubuntu.com/releases/resolute/release/ubuntu-26.04-server-cloudimg-amd64.img",
        "https://cloud-images.ubuntu.com/releases/resolute/release/SHA256SUMS",
        "sha256",
        True,
    ),
    # The other targets of the packages, for the pod packages' short test
    # (pod_package_vm.py): Debian's testing and unstable, whose images are
    # built each day, so a cached one is fetched again when Debian has a
    # newer one, and Ubuntu's interim release.
    "forky": Distro(
        "forky",
        "Debian 14 (forky, testing)",
        "https://cloud.debian.org/images/cloud/forky/daily/latest/debian-14-genericcloud-amd64-daily.qcow2",
        "https://cloud.debian.org/images/cloud/forky/daily/latest/SHA512SUMS",
        "sha512",
        True,
    ),
    "sid": Distro(
        "sid",
        "Debian unstable (sid)",
        "https://cloud.debian.org/images/cloud/sid/daily/latest/debian-sid-genericcloud-amd64-daily.qcow2",
        "https://cloud.debian.org/images/cloud/sid/daily/latest/SHA512SUMS",
        "sha512",
        True,
    ),
    "stonking": Distro(
        "stonking",
        "Ubuntu 26.10",
        "https://cloud-images.ubuntu.com/stonking/current/stonking-server-cloudimg-amd64.img",
        "https://cloud-images.ubuntu.com/stonking/current/SHA256SUMS",
        "sha256",
        True,
    ),
    # A release that the packages are not built for, but whose Podman runs
    # the pod (5.4 or later): the direct way of containers/pod/setup.
    "fedora44": Distro(
        "fedora44",
        "Fedora 44",
        "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/x86_64/images/"
        "Fedora-Cloud-Base-Generic-44-1.7.x86_64.qcow2",
        "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/x86_64/images/"
        "Fedora-Cloud-44-1.7-x86_64-CHECKSUM",
        "sha256",
        False,
    ),
}


def log(message):
    print(message, flush=True)


def file_hash(path, algo):
    h = hashlib.new(algo)
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def published_hash(distro):
    """The checksum of the image in the distribution's list: the line that
    names the file, whatever its format (Fedora's "SHA256 (FILE) = HEX",
    Debian's "HEX  FILE", Ubuntu's "HEX *FILE")."""
    text = subprocess.run(
        ["curl", "-sSfL", distro.sums], check=True, capture_output=True, text=True
    ).stdout
    name = distro.url.rsplit("/", 1)[1]
    width = hashlib.new(distro.algo).digest_size * 2
    for line in text.splitlines():
        words = line.replace("(", " ").replace(")", " ").replace("*", " ").split()
        if name in words:
            for w in words:
                if len(w) == width and all(c in "0123456789abcdef" for c in w):
                    return w
    raise RuntimeError(f"{distro.sums} names no checksum of {name}")


def fetch_image(distro, cache):
    """The cloud image, verified: a cached one is used only while it matches
    the published checksum."""
    images = cache / "images"
    images.mkdir(parents=True, exist_ok=True)
    path = images / distro.url.rsplit("/", 1)[1]
    want = published_hash(distro)
    if path.exists() and file_hash(path, distro.algo) == want:
        log(f"image {path.name}: cached, {distro.algo} as published")
        return path
    log(f"downloading {distro.url}")
    part = path.with_suffix(path.suffix + ".part")
    # a broken transfer goes on where it stopped
    subprocess.run(["curl", "-sSfL", "--retry", "5", "--retry-all-errors", "-C", "-",
                    "-o", str(part), distro.url], check=True)
    got = file_hash(part, distro.algo)
    if got != want:
        part.unlink()
        raise RuntimeError(f"{path.name}: {distro.algo} {got}, published {want}")
    part.rename(path)
    log(f"image {path.name}: {distro.algo} as published")
    return path


def die_with_parent():
    """In the child, before QEMU starts: the kernel sends it SIGTERM when
    this script ends (prctl PR_SET_PDEATHSIG), even by SIGKILL."""
    import ctypes
    import signal
    ctypes.CDLL(None, use_errno=True).prctl(1, signal.SIGTERM)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Machine:
    """One virtual machine, from a fresh disk to its deletion."""

    def __init__(self, distro, cache, run, cpus, memory):
        self.distro = distro
        self.cache = cache
        self.run = run
        self.cpus = cpus
        self.memory = memory
        self.qemu = None
        self.port = None
        self.key = run / "id_test"
        # QEMU's options of the links to other machines (link)
        self.links = []

    # -- making it

    def make(self):
        image = fetch_image(self.distro, self.cache)
        self.run.mkdir(parents=True, exist_ok=True)
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "release-tests",
                        "-f", str(self.key)], check=True)
        # the disk: the image stays as it is, writes go to an overlay that
        # cloud-init grows to the full size at the first boot
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2",
                        "-b", str(image), str(self.run / "disk.qcow2"), "80G"], check=True)
        self.write_seed()

    def write_seed(self):
        key = (self.key.with_suffix(".pub")).read_text().strip()
        user = lambda name: [
            f"  - name: {name}",
            "    shell: /bin/bash",
            "    sudo: ALL=(ALL) NOPASSWD:ALL",
            "    ssh_authorized_keys:",
            f"      - {key}",
        ]
        lines = ["#cloud-config", "users:"] + user("tester") + user("checker")
        lines += ["ssh_pwauth: false", "write_files:"]
        if self.distro.apt:
            lines += [
                "  - path: /etc/apt/apt.conf.d/90release-tests",
                "    content: |",
                '      APT::Get::Assume-Yes "true";',
                '      DPkg::Lock::Timeout "600";',
                "package_update: true",
            ]
        else:
            # dnf.conf has only its [main] section: the line joins it
            lines += [
                "  - path: /etc/dnf/dnf.conf",
                "    append: true",
                "    content: |",
                "      assumeyes=True",
            ]
        seed = self.run / "cloud-init"
        seed.mkdir()
        (seed / "user-data").write_text("\n".join(lines) + "\n")
        (seed / "meta-data").write_text(
            f"instance-id: release-tests-{self.distro.key}\nlocal-hostname: haskoin-{self.distro.key}\n"
        )
        subprocess.run(["genisoimage", "-quiet", "-output", str(self.run / "cloud-init.iso"),
                        "-volid", "cidata", "-joliet", "-rock",
                        str(seed / "user-data"), str(seed / "meta-data")], check=True)

    def link(self, mac, local, remote):
        """A second network card, joined to that of another machine: what
        one sends to its Unix socket local arrives at the other's, remote,
        with no switch, no address given and no root on the host. The card
        has the address mac; the system of the machine sets it up."""
        n = len(self.links)
        self.links += [
            "-netdev", f"dgram,id=link{n},local.type=unix,local.path={local},remote.type=unix,remote.path={remote}",
            "-device", f"virtio-net-pci,netdev=link{n},mac={mac}",
        ]

    # -- running it

    def boot(self):
        """Starts QEMU, and returns once checker gets in and cloud-init is done."""
        self.port = free_port()
        cmd = [
            "qemu-system-x86_64", "-enable-kvm", "-cpu", "host",
            "-smp", str(self.cpus), "-m", f"{self.memory}G",
            "-drive", f"file={self.run / 'disk.qcow2'},if=virtio",
            "-drive", f"file={self.run / 'cloud-init.iso'},if=virtio,media=cdrom,readonly=on",
            # ssh only, and only on the host's loopback
            "-nic", f"user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:{self.port}-:22",
            "-display", "none",
            "-serial", f"file:{self.run / 'console.log'}",
        ] + self.links
        # QEMU ends with this script, however it ends
        self.qemu = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, preexec_fn=die_with_parent)
        self.wait_ssh(limit=600)
        self.sh("checker", "cloud-init status --wait > /dev/null || true", echo=False)

    def wait_ssh(self, limit, other_than=None):
        """Waits until checker gets in, on a boot other than other_than if given."""
        deadline = time.monotonic() + limit
        while time.monotonic() < deadline:
            if self.qemu.poll() is not None:
                raise RuntimeError(f"QEMU stopped (status {self.qemu.returncode})")
            r = subprocess.run(self.ssh_cmd("checker", "cat /proc/sys/kernel/random/boot_id"),
                               capture_output=True, text=True)
            if r.returncode == 0 and r.stdout.strip() != other_than:
                return r.stdout.strip()
            time.sleep(2)
        raise RuntimeError(f"no ssh after {limit} s")

    def reboot(self):
        """Reboots and returns once checker gets in again; tester stays out."""
        before = self.sh("checker", "cat /proc/sys/kernel/random/boot_id", echo=False).strip()
        subprocess.run(self.ssh_cmd("checker", "sudo systemctl reboot"), capture_output=True)
        self.wait_ssh(limit=600, other_than=before)

    def ssh_cmd(self, user, command):
        return [
            "ssh", "-i", str(self.key), "-p", str(self.port),
            "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=30",
            "-o", "BatchMode=yes",
            f"{user}@127.0.0.1", command,
        ]

    def sh(self, user, script, check=True, echo=True, timeout=None):
        """Runs script in a login shell of user (bash -l, as a terminal
        would), prints its output as it comes if echo, and returns it."""
        command = "bash -l -c " + shlex.quote(script)
        if echo:
            log(f"  {user}$ {script}")
        p = subprocess.Popen(self.ssh_cmd(user, command), stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, text=True,
                             errors="replace")
        # a command over its time is killed, whether it prints or not
        # (a daemon thread, so that a script stopped meanwhile does not wait
        # for it to end)
        timer = threading.Timer(timeout, p.kill) if timeout else None
        out = []
        try:
            if timer:
                timer.daemon = True
                timer.start()
            for line in p.stdout:
                out.append(line)
                if echo:
                    log("  | " + line.rstrip("\n"))
            p.wait()
        finally:
            if timer:
                timer.cancel()
            if p.poll() is None:
                p.kill()
        if timer and p.returncode == -9:
            raise RuntimeError(f"over {timeout} s: {script}")
        text = "".join(out)
        if check and p.returncode != 0:
            raise CommandFailed(script, p.returncode, text)
        return text

    def ok(self, user, script):
        """Whether script succeeds, quietly."""
        r = subprocess.run(self.ssh_cmd(user, "bash -l -c " + shlex.quote(script)),
                           capture_output=True, text=True)
        return r.returncode == 0

    def copy_in(self, user, local_dir, remote_dir):
        """Copies a folder of the host into the machine, with tar over ssh."""
        tar = subprocess.Popen(["tar", "-C", str(local_dir), "-c", "."], stdout=subprocess.PIPE)
        subprocess.run(self.ssh_cmd(user, f"mkdir -p {remote_dir} && tar -C {remote_dir} -x"),
                       stdin=tar.stdout, check=True)
        tar.wait()

    # -- ending it

    def stop(self):
        if self.qemu is None or self.qemu.poll() is not None:
            return
        r = subprocess.run(self.ssh_cmd("checker", "sudo systemctl poweroff"), capture_output=True)
        try:
            # a machine that did not hear is killed at once
            self.qemu.wait(timeout=120 if r.returncode in (0, 255) else 1)
        except subprocess.TimeoutExpired:
            self.qemu.kill()
            self.qemu.wait()

    def destroy(self, keep):
        self.stop()
        if keep:
            log(f"kept: {self.run} (disk.qcow2 over the image of {self.cache / 'images'})")
        else:
            shutil.rmtree(self.run, ignore_errors=True)


class CommandFailed(Exception):
    def __init__(self, script, status, output):
        tail = "\n".join(output.splitlines()[-20:])
        super().__init__(f"exit {status}: {script}\n{tail}")
        self.output = output
