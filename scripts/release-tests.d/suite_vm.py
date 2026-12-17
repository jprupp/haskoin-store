"""suite-vm: the whole test suite of the store, with Stack, on a fresh virtual
machine of the latest Fedora, the latest Ubuntu LTS or the latest regular
Ubuntu (the table suite-bases, which follows the distributions), against
the C libraries that the distribution packages (RocksDB, libsecp256k1,
zlib, GMP) and its Podman.

It proves that the repository still builds and passes with `stack.yaml`, as
a developer who uses Stack on those systems has it: a build that compiles
is not enough, since the suite runs the store against real nodes and a real
Valkey, in rootless Podman. A release passes it on all three before it goes
ahead (scripts/release-tests all).

In order:

  1. The source, git archive of HEAD, copied in and made a git repository
     with no commit and every file added (haskell-dev wants its files tracked).
  2. The system packages of the build (step 1 of the Stack recipe of
     docs/installing.md, STEP1 of stack_install_vm.py), and Podman from the
     distribution, as tester, an ordinary user with sudo.
  3. The pinned Stack (STACK_VERSION and STACK_SHA256 below: downloaded
     from the project and checked), and haskell-dev of jprupp/tools, from
     the PATH of the host.
  4. `haskell-dev test --stack --release`: the release build of the suite, every
     test run, in processes beside each other as on a developer's machine.

It ends with the machine's disk deleted, unless --keep.
"""

import shutil
import subprocess
import time

from checks import Checks, log
from stack_install_vm import STEP1
from vm import DISTROS, Machine

# The pinned Stack, the one place that names it: the release of the project
# and the SHA-256 of its archive, checked after the download. To move it,
# change both and run `scripts/release-tests suite-vm ubuntu`.
STACK_VERSION = "3.11.1"
STACK_SHA256 = "1fda71e657cd8d355625cc66b61b352699279dfee2664c014a392163bd19a952"

PODMAN_APT = "sudo apt-get install -y podman passt uidmap dbus-user-session acl"
PODMAN_DNF = "sudo dnf install -y podman acl"


class SuiteVm:
    def __init__(self, distro, repo, cache, keep, cpus, memory, stack=None):
        self.name = distro
        self.distro = DISTROS[distro]
        self.repo = repo
        self.keep = keep
        self.stack = stack
        stamp = time.strftime("%Y%m%d-%H%M%S")
        self.run = cache / "runs" / f"suite-vm-{distro}-{stamp}"
        self.vm = Machine(self.distro, cache, self.run, cpus, memory)
        self.checks = Checks(f"suite-vm {distro}: {self.distro.name}")

    def main(self):
        c = self.checks
        try:
            c.run("source: git archive of HEAD, pinned Stack, haskell-dev", self.source)
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("libraries of the build and Podman", self.libraries)
            c.run("haskell-dev test --release", self.suite)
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
        tools = self.run / "tools"
        tools.mkdir()
        dev = shutil.which("haskell-dev")
        if dev is None:
            raise RuntimeError("haskell-dev (jprupp/tools) is not on the PATH")
        shutil.copy(dev, tools / "haskell-dev")
        name = f"stack-{STACK_VERSION}-linux-x86_64.tar.gz"
        archive_path = self.run / name
        subprocess.run(["curl", "-fsSL", "--retry", "5", "-o", str(archive_path),
                        f"https://github.com/commercialhaskell/stack/releases/download/v{STACK_VERSION}/{name}"],
                       check=True)
        got = subprocess.run(["sha256sum", str(archive_path)], check=True, capture_output=True,
                             text=True).stdout.split()[0]
        if got != STACK_SHA256:
            raise RuntimeError(f"{name}: SHA-256 {got}, pinned {STACK_SHA256}")
        subprocess.run(["tar", "-xzf", str(archive_path), "-C", str(tools), "--strip-components=1",
                        f"stack-{STACK_VERSION}-linux-x86_64/stack"], check=True)
        archive_path.unlink()

    def machine(self):
        self.vm.make()
        self.vm.boot()
        self.vm.copy_in("tester", self.run / "src", "haskoin-store")
        self.vm.copy_in("tester", self.run / "tools", ".local/bin")

    def libraries(self):
        self.vm.sh("tester", STEP1[self.name], timeout=1800)
        self.vm.sh("tester", PODMAN_APT if self.distro.apt else PODMAN_DNF, timeout=1800)
        # Rootless Podman asks tester's own systemd for each container's
        # scope, over tester's D-Bus. The user manager of tester started at
        # the first ssh login, before dbus-user-session was installed, and
        # has no bus: Podman then fails with "sd-bus call: Interactive
        # authentication required". Lingering keeps one manager, started
        # again here with the bus, as a desktop login would have it.
        self.vm.sh("tester", "sudo loginctl enable-linger $USER && sudo systemctl restart user@$(id -u).service")
        self.vm.sh("tester", "podman info --format '{{.Version.Version}} {{.Host.NetworkBackend}}'")
        # one container really run, as the suite's are
        self.vm.sh("tester", "podman run --rm docker.io/library/debian:trixie true", timeout=600)
        # what the build is linked against
        if self.distro.apt:
            self.vm.sh("tester", "dpkg-query -W librocksdb-dev libsecp256k1-dev zlib1g-dev libgmp-dev")
        else:
            self.vm.sh("tester", "rpm -q rocksdb-devel libsecp256k1-devel zlib-ng-compat-devel gmp-devel || true")

    def suite(self):
        script = "cd haskoin-store && git init -q && git add -A && stack --version && haskell-dev test --stack --release"
        self.vm.sh("tester", script, timeout=4 * 3600)
