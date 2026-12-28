"""native-vm: scripts/install-native, run as docs/installing.md says (curl, sudo bash -s -- FLAGS), in a fresh virtual
machine, on the network btcreg, with SELinux enforcing where the distribution has it. It replaces nix-install-vm,
which typed the nine hand-written steps of the Nix recipe (spec installer-simplify, § 3 and "Tests").

    native-vm fedora|ubuntu|debian --nix      the programs from the binary cache, built by Nix
    native-vm fedora|ubuntu|debian --store    a haskoin-store that Stack built in a container of the same distribution,
                                              the node's release archive, and the distribution's Valkey (--binary PATH
                                              skips the build)

In order: the installer; (--nix) the store and the node came from the binary cache; 101 blocks on btcreg with the
command that the installer prints, and /health with "ok": true at height 101; a reboot, the three services back;
the installer again, which must say "btcreg: unchanged" and change nothing; --remove, which leaves no unit, no
profile or program and keeps the data; on Fedora, no SELinux denial from the first start to the end.

The branch is not on GitHub, so this computer serves the files that the installer fetches, from `git archive HEAD`:

  - raw/local/ holds native/ and scripts/install-native, and the installer runs with --version local;
  - src.tar.gz (--nix) is the source of the workspace's flake with this checkout in it. Two lines of the
    downloaded installer are changed with sed, and the run stops if either finds nothing to change:
      raw=https://raw.githubusercontent.com/jprupp/haskoin-store    ->  raw=http://10.0.2.2:PORT/raw
      "$flake#                                                       ->  "tarball+http://10.0.2.2:PORT/src.tar.gz#
  Everything else, the node's archive from bitcoincore.org and the packages of the distribution, comes from where
  the installer takes it. The source of the flake is this commit's, so the binary cache has the store only when
  src/ is that of a commit whose build was published; otherwise it compiles (--allow-compile says that is fine:
  hours, 3 h at most).
"""

import json
import re
import shlex
import subprocess
import tempfile
import time
from pathlib import Path

from checks import Checks, log, workspace, workspace_flake
from package_bases import distro_of
from vm import DISTROS, CommandFailed, Machine, die_with_parent, free_port

NET = "btcreg"
PORT = 3004
HOURS = 3600
GUEST = "10.0.2.2"
RAW = "https://raw.githubusercontent.com/jprupp/haskoin-store"
FLAKE = '"$flake#'
UNITS = [f"haskoin-{NET}-{part}" for part in ("store", "valkey", "node")]
# what the binary cache signs with (native/nix-cache), and the profiles of the programs it must hold
CACHE_KEY_NAME = "packages.haskoin.com-1"
CACHE_URL = "https://packages.haskoin.com/nix"
FROM_CACHE = ["haskoin-store", "haskoin-bitcoind"]
AVC = "sudo ausearch -m avc -ts {since} 2>&1 || true"
# where the binary of --store is built: the releases of the machines
BUILD_IMAGES = {
    "fedora": "docker.io/library/fedora:45",
    "ubuntu": "docker.io/library/ubuntu:26.04",
    "debian": "docker.io/library/debian:trixie",
}
# the libraries of a Stack-built haskoin-store that the distribution provides at run time
STORE_LIBS = {
    "fedora": "libsecp256k1 gmp",
    "ubuntu": "libsecp256k1-dev libgmp10",
    "debian": "libsecp256k1-dev libgmp10",
}


def target(name):
    """The Distro of fedora, ubuntu (the LTS) or debian (13, trixie)."""
    if name == "debian":
        return distro_of("trixie")
    return DISTROS[name]


def build_binary(repo, name, out, cache, cpus, memory):
    """haskoin-store built by Stack in a container of the distribution NAME, in the folder OUT: a binary runs only with
    a C library as new as the one it was linked with, and with the same libsecp256k1. The container has the checkout
    under an overlay, so that it writes nothing there; its GHC is the one of GHCup here. The snapshot stays in CACHE.
    The container has no more processors and memory (GB) than the machine that comes after it."""
    root = workspace(repo)
    stack_root = cache / f"stack-{name}"
    stack_root.mkdir(parents=True, exist_ok=True)
    out.mkdir(parents=True, exist_ok=True)
    ghcup = Path.home() / ".ghcup"
    log(f"\n== stack build of {repo} on {name} (an hour or more when the snapshot is not built)")
    script = Path(__file__).resolve().parent / "in-container" / "build-store"
    subprocess.run(["podman", "run", "--rm", "--init", "--security-opt", "label=disable",
                    f"--cpus={cpus}", f"--memory={memory}g",
                    "-v", f"{root}:/src:O", "-v", f"{ghcup}:{ghcup}:ro", "-v", f"{stack_root}:/stack-root",
                    "-v", f"{out}:/out", "-v", f"{script}:/build-store:ro", "-e", f"GHCUP={ghcup}",
                    BUILD_IMAGES[name], "bash", "/build-store", str(cpus)], check=True)
    return out / "haskoin-store"


class NativeVm:
    def __init__(self, distro, how, repo, cache, keep, cpus, memory, binary=None, allow_compile=False):
        self.name = distro
        self.distro = target(distro)
        self.how = how
        self.repo = Path(repo)
        self.keep = keep
        self.cache = Path(cache)
        self.cpus = cpus
        self.memory = memory
        self.binary = Path(binary) if binary else None
        self.allow_compile = allow_compile
        run = cache / "runs" / f"native-{distro}-{how}-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = Machine(self.distro, cache, run, cpus, memory)
        self.work = Path(tempfile.mkdtemp(prefix="native-vm-"))
        self.port = free_port()
        self.url = f"http://{GUEST}:{self.port}"
        self.server = None
        self.checks = Checks(f"native-vm {distro} --{how}: {self.distro.name}", self.diagnostics)
        self.fedora = distro == "fedora"
        self.cli = None
        # when the installer first ran, for the SELinux check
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

    def installer(self, flags):
        """The doc's line: the installer from the server, run by root, with the two changes of the header."""
        flake = FLAKE.replace("$", "\\$")
        seds = (f"-e 's|raw={RAW}|raw={self.url}/raw|' "
                f"-e 's|{flake}|\"tarball+{self.url}/src.tar.gz#|'")
        return (f"curl -fsSL {self.url}/raw/local/scripts/install-native | sed {seds} "
                f"| sudo bash -s -- --networks {NET} {flags}")

    def healthy(self):
        """The check "blocks" of /health: ok, and its height, or None."""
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
            c.run("host: the files of this commit, served", self.serve)
            if self.how == "store" and self.binary is None:
                c.run("host: haskoin-store built with Stack", self.stack)
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("tools of the machine", self.prepare)
            c.run(f"install-native --{self.how}", self.install)
            if self.how == "nix":
                c.run("the store and the node came from the binary cache, not compiled", self.downloaded)
            c.run("101 blocks, with the command it prints: /health ok at height 101", self.blocks)
            c.run("reboot: the services are back, /health ok", self.reboot)
            c.run("install-native again: unchanged, /health ok", self.again)
            c.run("install-native --remove: no unit, no program, the data kept", self.remove)
            if self.fedora:
                c.run("SELinux enforcing, no denial", self.selinux)
        finally:
            self.vm.destroy(self.keep)
            if self.server:
                self.server.terminate()
        log(c.summary())
        return 1 if c.failed else 0

    def serve(self):
        site = self.work / "site"
        raw = site / "raw" / "local"
        raw.mkdir(parents=True)
        archive = subprocess.Popen(["git", "-C", str(self.repo), "archive", "HEAD", "native",
                                    "scripts/install-native"], stdout=subprocess.PIPE)
        subprocess.run(["tar", "-C", str(raw), "-x"], stdin=archive.stdout, check=True)
        if archive.wait():
            raise RuntimeError("git archive failed")
        if self.how == "nix":
            # prefetch, not metadata: a newer Nix names the path of the source there without copying it to the store
            fetched = subprocess.run(["nix", "flake", "prefetch", "--json", workspace_flake(self.repo)], check=True,
                                     stdout=subprocess.PIPE, text=True)
            source = Path(json.loads(fetched.stdout)["storePath"])
            subprocess.run(["tar", "-C", str(source.parent), "--mode=u+w", "-czf", str(site / "src.tar.gz"),
                            source.name], check=True)
        text = (raw / "scripts" / "install-native").read_text()
        for old in (f"raw={RAW}", FLAKE):
            if old not in text:
                raise RuntimeError(f"install-native no longer has {old!r}: change native_vm.py with the script")
        self.server = subprocess.Popen(["python3", "-m", "http.server", str(self.port), "--bind", "127.0.0.1",
                                        "-d", str(site)], stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL, preexec_fn=die_with_parent)
        log(f"  serving {self.repo} HEAD at {self.url}")

    def stack(self):
        self.binary = build_binary(self.repo, self.name, self.work / "bin", self.cache, self.cpus, self.memory)

    def machine(self):
        self.vm.make()
        self.vm.boot()
        # the changes of the header must find their text in the file that the machine fetches
        got = self.sh(f"curl -fsSL {self.url}/raw/local/scripts/install-native "
                      f"| grep -c 'raw={RAW}\\|{FLAKE}'", echo=False)
        if int(got) < 2:
            raise RuntimeError("the machine cannot fetch the installer from this computer")

    def prepare(self):
        """The tools that the doc assumes (curl, jq); for --store, the libraries of the binary."""
        if self.name == "fedora":
            self.sh("sudo dnf install -y jq curl", timeout=1800)
        else:
            self.sh("sudo apt-get update -q && sudo apt-get install -y curl jq", timeout=1800)
        if self.how != "store":
            return
        install = "sudo dnf install -y" if self.fedora else "sudo apt-get install -y"
        self.sh(f"{install} {STORE_LIBS[self.name]}", timeout=1800)
        self.vm.copy_in("tester", self.binary.parent, "/tmp/store-bin")
        missing = self.sh("ldd /tmp/store-bin/haskoin-store | grep 'not found' || true", echo=False).strip()
        if missing:
            raise RuntimeError(f"libraries that the binary needs and the machine lacks:\n{missing}")

    def install(self):
        flags = "--nix" if self.how == "nix" else "--store /tmp/store-bin/haskoin-store"
        self.since = self.sh("date +%H:%M:%S", echo=False).strip()
        try:
            out = self.sh(self.installer(f"--version local {flags}"), timeout=3 * HOURS)
        except CommandFailed:
            self.sh("sudo systemctl status --no-pager 'haskoin*' || true", check=False)
            raise
        # "sudo -u haskoin-store CLI -datadir=... \ generatetoaddress 101 ADDRESS": the installer's own words
        found = re.search(r"(sudo -u haskoin-store (\S+) -datadir=\S+ \\\n\s*generatetoaddress 101 \S+)", out)
        if not found:
            raise RuntimeError("the installer printed no regtest command")
        self.mine = found.group(1).replace("\\\n", " ")
        self.cli = found.group(2)
        log(f"  its regtest command: {self.mine}")
        if f"haskoin-{NET}.target" not in out:
            raise RuntimeError("the installer's summary does not name the target")

    def downloaded(self):
        """Whether the store and the node came signed from the binary cache, not built here."""
        compiled = []
        for profile in FROM_CACHE:
            # "PATH<tab>[ultimate] SIGNATURE...": ultimate marks a path built on this machine
            line = self.sh(f"sudo nix --extra-experimental-features nix-command path-info --sigs "
                           f"\"$(readlink -f /nix/var/nix/profiles/{profile})\"").strip()
            path, _, sigs = line.partition("\t")
            words = sigs.split()
            if "ultimate" in words or not any(w.startswith(CACHE_KEY_NAME + ":") for w in words):
                compiled.append(f"{profile} ({path})")
        if not compiled:
            return
        text = "compiled, not downloaded from the binary cache: " + ", ".join(compiled)
        if not self.vm.ok("tester", f"curl -fsS --max-time 30 -o /dev/null {CACHE_URL}/nix-cache-info"):
            self.checks.note(text + f" ({CACHE_URL} cannot be reached)")
        elif self.allow_compile:
            self.checks.note(text + " (--allow-compile)")
        else:
            raise RuntimeError(text)

    def blocks(self):
        self.until("the node answers", 300, lambda: self.vm.ok("tester", f"sudo -u haskoin-store {self.cli} "
                   f"-datadir=/var/lib/haskoin-store/{NET}/.bitcoin getblockchaininfo"))
        self.sh(self.mine)
        self.until("/health says ok at height 101", 300, lambda: self.healthy() == 101)

    def reboot(self):
        self.vm.reboot()
        names = " ".join(f"{u}.service" for u in UNITS)
        self.sh(f"systemctl is-enabled haskoin-{NET}.target {names}")
        self.until("the three services are active", 300, lambda: self.vm.ok("tester", f"systemctl is-active {names}"))
        self.until("/health says ok again at height 101", 300, lambda: self.healthy() == 101)

    def again(self):
        # no --nix or --store: "on a run again it updates as before"
        before = self.sh("systemctl show -p InvocationID " + " ".join(f"{u}.service" for u in UNITS), echo=False)
        out = self.sh(self.installer("--version local"), timeout=HOURS)
        if f"{NET}: unchanged" not in out:
            raise RuntimeError("the second run did not say that the network is unchanged")
        after = self.sh("systemctl show -p InvocationID " + " ".join(f"{u}.service" for u in UNITS), echo=False)
        if before != after:
            raise RuntimeError(f"the second run restarted a service:\n{before}\n{after}")
        if self.healthy() != 101:
            raise RuntimeError("/health is not ok at height 101")

    def remove(self):
        self.sh(self.installer("--remove"), timeout=HOURS)
        left = self.sh("systemctl list-units --all --no-legend 'haskoin*'; "
                       "systemctl list-unit-files --no-legend 'haskoin*'; "
                       "ls /etc/systemd/system | grep haskoin || true; "
                       "ls -d /nix/var/nix/profiles/haskoin* /usr/local/bin/bitcoin* 2>/dev/null || true").strip()
        if left:
            raise RuntimeError(f"left after the removal:\n{left}")
        self.sh(f"sudo test -d /var/lib/haskoin-store/{NET}")

    def selinux(self):
        self.sh('test "$(getenforce)" = Enforcing')
        out = self.sh(AVC.format(since=self.since))
        if "denied" in out:
            raise RuntimeError("SELinux denials")

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        run = lambda script: self.vm.sh("checker", script, check=False)  # noqa: E731
        run("sudo systemctl status --no-pager 'haskoin*' nix-daemon || true; "
            "sudo journalctl --no-pager -n 100 -u 'haskoin*' || true; "
            "sudo journalctl --no-pager -n 30 -u nix-daemon || true")
        if self.fedora:
            run("ls -ldZ /nix/store /usr/local/bin/* 2>&1 | head; sudo ausearch -m avc -ts boot 2>&1 | tail -40")
        run("echo " + shlex.quote("last of the installer's directory listing") + "; ls -l /nix/var/nix/profiles 2>&1")
