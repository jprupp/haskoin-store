"""nix-services-vm: nix/services, the store, its node and Valkey as services
of the machine from a Nix profile (docs/installing.md, "With Nix"), in a
fresh virtual machine of Ubuntu 26.04 or Fedora 45, from nothing to a
deleted machine.

What it proves, in order:

  1. Nix, installed by tester as docs/installing.md says: on Ubuntu the
     multi-user installer of nixos.org, with its daemon (--yes, since no
     one is at the keyboard); on Fedora, whose SELinux the installer
     refuses, Fedora's own packages nix and nix-daemon.
  2. `sudo nix/services install bchreg`, typed by tester in a copy of the
     checkout, builds nothing big: the store, the nodes and Valkey are
     downloaded. They come from a binary cache of the host, made for the
     run (the closure of the flake's haskoin-services, built by the host's
     Nix from the same files, signed with a key of the run), which the
     machine's /etc/nix/nix.conf names, as a user adds a cache of his own.
     The release's cache of containers/pod/nix-cache stays on, as the
     script has it: it does not hold this commit's store, and is asked in
     vain. Every line "building '...drv'" of the output is read: none may
     name GHC, the store, a node, RocksDB or Valkey. The install's time is
     printed.
  3. The node, Valkey and the store active under haskoin-bchreg.target, as
     the user haskoin-store; 101 blocks mined with the node's client; the
     store at the node's height with /health ok.
  4. A reboot, with nobody logged in: all three back, and the store follows
     one block more.
  5. `sudo nix/services upgrade` (the same checkout): the profile set
     again, the store restarted, healthy at the same height.
  6. The store alone, beside the first network: btcreg installed with
     --redis-url and --node-rpc/--node-blocks, against a Bitcoin node and
     a Valkey that the test runs from the profile's programs as transient
     units of the machine (as the user haskoin-store, so that the store
     reads the node's files); no node or Valkey unit of btcreg; the store
     follows 105 blocks with /health ok, while bchreg stays healthy.
  7. `sudo nix/services uninstall btcreg bchreg`: every unit gone, the data
     kept, the profile gone, the user kept. Then `uninstall --data btcreg
     bchreg`: the data of both deleted.

The source is this checkout's HEAD, copied with git archive, the same
files on the host and in the machine, so that both evaluate to the same
store paths. The cache is served by Python's http.server on the host's
127.0.0.1, which the machine reaches at 10.0.2.2.
"""

import json
import os
import re
import shlex
import subprocess
import time

from checks import Checks, log
from vm import DISTROS, Machine, die_with_parent, free_port

# what the install must never compile: it is all in the cache
NEVER_BUILT = re.compile(r"^(ghc|haskoin-store-\d|bitcoin|rocksdb|valkey-\d|secp256k1)")
# How Nix is installed, as docs/installing.md says: on Ubuntu the Nix
# project's command of https://nixos.org/download (multi-user, --yes since
# no one is at the keyboard); on Fedora that installer refuses SELinux
# (NixOS/nix#2374), and Fedora's own packages are the way; their daemon
# needs its folders, which the packages leave to the next boot's tmpfiles.
NIX_INSTALL = {
    "ubuntu": "sh <(curl --proto '=https' --tlsv1.2 -L https://nixos.org/nix/install) --daemon --yes",
    "fedora": "sudo dnf install nix nix-daemon && sudo systemd-tmpfiles --create "
              "&& sudo systemctl enable --now nix-daemon",
}
PROFILE = "/nix/var/nix/profiles/haskoin-store"
DATA = "/var/lib/haskoin-store"
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
NETWORKS = {"bchreg": 3005, "btcreg": 3004}
# the node and Valkey of the store alone (6), which nix/services does not run
EXTERNAL_CONF = """regtest=1
[regtest]
server=1
listen=0
rpcport=18600
rpcuser=haskoin
rpcpassword=test-only
coinstatsindex=1
disablewallet=1
zmqpubhashblock=tcp://127.0.0.1:28600
zmqpubsequence=tcp://127.0.0.1:28600
"""
EXTERNAL_CLI = f"sudo -u haskoin-store {PROFILE}/libexec/haskoin-store/btcreg/bitcoin-cli " \
    "-conf=/var/lib/external-node/bitcoin.conf -datadir=/var/lib/external-node"


def built(output):
    return re.findall(r"building '/nix/store/[a-z0-9]{32}-([^']*)\.drv'", output)


class NixServicesVm:
    def __init__(self, distro, repo, cache, keep, cpus, memory):
        self.distro = DISTROS[distro]
        self.repo = repo
        self.keep = keep
        self.run = cache / "runs" / f"nix-services-{distro}-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = Machine(self.distro, cache, self.run, cpus, memory)
        self.server = None
        self.checks = Checks(f"nix-services-vm {distro}: {self.distro.name}", self.diagnostics)

    def main(self):
        c = self.checks
        try:
            c.run("source: git archive of HEAD", self.source)
            c.run("the cache: haskoin-services built here, signed with a key of the run", self.write_cache)
            c.run("the cache served by a static web server of the host", self.serve)
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("Nix, as docs/installing.md says", self.install_nix)
            c.run("sudo nix/services install bchreg: nothing big built", self.install)
            c.run("bchreg: three units as haskoin-store; 101 blocks, /health ok", self.bchreg_runs)
            c.run("a reboot: back, and one block more", self.after_reboot)
            c.run("sudo nix/services upgrade: restarted, healthy", self.upgrade)
            c.run("btcreg, the store alone, beside bchreg: 105 blocks, /health ok", self.store_alone)
            c.run("uninstall: units and profile gone, data kept; then --data", self.uninstall)
        finally:
            if self.server is not None:
                self.server.terminate()
                self.server.wait()
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    # -- on the host

    def source(self):
        src = self.run / "src"
        src.mkdir(parents=True)
        archive = subprocess.Popen(["git", "-C", str(self.repo), "archive", "HEAD"], stdout=subprocess.PIPE)
        subprocess.run(["tar", "-x", "-C", str(src)], stdin=archive.stdout, check=True)
        if archive.wait() != 0:
            raise RuntimeError("git archive failed")

    def write_cache(self):
        secret = self.run / "cache-key"
        with os.fdopen(os.open(secret, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as f:
            subprocess.run(["nix", "key", "generate-secret", "--key-name", "release-tests-1"], stdout=f, check=True)
        self.public = subprocess.run(["nix", "key", "convert-secret-to-public"], stdin=open(secret, "rb"),
                                     capture_output=True, text=True, check=True).stdout.strip()
        start = time.monotonic()
        # the imports from derivations (the .nix files of cabal2nix) go in
        # too, so that the machine's evaluation builds none of them
        r = subprocess.run(["nix", "build", "--no-link", "--print-out-paths", "--no-eval-cache",
                            "--option", "trace-import-from-derivation", "true", "--cores", str(self.vm.cpus),
                            f"path:{self.run / 'src'}#haskoin-services"],
                           capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError("nix build failed:\n" + r.stderr[-3000:])
        roots = r.stdout.split()
        for drv in sorted(set(re.findall(r"built '(/nix/store/[^']*\.drv)\^out' during evaluation", r.stderr))):
            roots += subprocess.run(["nix-store", "--query", "--outputs", drv], capture_output=True, text=True,
                                    check=True).stdout.split()
        log(f"  {len(roots) - 1} imports from derivations")
        subprocess.run(["nix", "copy", "--to", f"file://{self.run / 'cache'}?secret-key={secret}&compression=zstd"]
                       + roots, check=True)
        size = sum(p.stat().st_size for p in (self.run / "cache").rglob("*") if p.is_file())
        log(f"  the cache written in {time.monotonic() - start:.0f} s, {size >> 20} MiB")

    def serve(self):
        self.port = free_port()
        self.server = subprocess.Popen(
            ["python3", "-I", "-m", "http.server", "--bind", "127.0.0.1", "--directory",
             str(self.run / "cache"), str(self.port)],
            stdout=open(self.run / "http.log", "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
            preexec_fn=die_with_parent)
        deadline = time.monotonic() + 10
        while subprocess.run(["curl", "-sf", "-o", "/dev/null", f"http://127.0.0.1:{self.port}/nix-cache-info"]
                             ).returncode != 0:
            if time.monotonic() > deadline:
                raise RuntimeError("the web server does not answer")
            time.sleep(0.2)

    # -- in the machine

    def machine(self):
        self.vm.make()
        self.vm.boot()
        self.vm.copy_in("tester", self.run / "src", "haskoin-store")

    def install_nix(self):
        self.vm.sh("tester", NIX_INSTALL[self.distro.key], timeout=1800)
        # the run's cache, as a user adds one of his own
        conf = (f"extra-substituters = http://10.0.2.2:{self.port}\n"
                f"extra-trusted-public-keys = {self.public}\n")
        self.vm.sh("tester", f"printf %s {shlex.quote(conf)} | sudo tee -a /etc/nix/nix.conf "
                   "&& sudo systemctl restart nix-daemon")
        self.vm.sh("tester", "nix --version")

    def install(self):
        start = time.monotonic()
        out = self.vm.sh("tester", "cd haskoin-store && sudo nix/services install bchreg", timeout=3600)
        took = time.monotonic() - start
        names = built(out)
        log(f"  the install took {took:.0f} s; built: {', '.join(names) or 'nothing'}")
        wrong = [n for n in names if NEVER_BUILT.search(n)]
        if wrong:
            raise RuntimeError(f"compiled what the cache holds: {', '.join(wrong)}")

    def cli(self, net):
        return (f"sudo -u haskoin-store {PROFILE}/libexec/haskoin-store/{net}/bitcoin-cli"
                f" -datadir={DATA}/{net}/.bitcoin")

    def active(self, units, limit=300):
        deadline = time.monotonic() + limit
        while True:
            states = self.vm.sh("checker", f"systemctl is-active {' '.join(units)} || true", echo=False).split()
            if states == ["active"] * len(units):
                log(f"  active: {' '.join(units)}")
                return
            if time.monotonic() > deadline:
                raise RuntimeError(f"not all active after {limit} s: {dict(zip(units, states))}")
            time.sleep(2)

    def follows(self, net, cli, want, limit=600):
        """The store at height want, its node's, and /health ok."""
        api = NETWORKS[net]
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
            if node == str(want) and height == want and ok is True:
                log(f"  {net}: the store at the node's height {height}, /health ok")
                return
            if time.monotonic() > deadline:
                raise RuntimeError(f"after {limit} s: node {node!r}, store {best[:200]!r}, health {health[:300]!r}")
            time.sleep(2)

    def mine(self, net, cli, blocks, want):
        self.vm.sh("checker", f"{cli} -rpcwait getblockcount", timeout=300)
        self.vm.sh("checker", f"{cli} generatetoaddress {blocks} {ADDRESS} > /dev/null")
        self.follows(net, cli, want)

    def bchreg_runs(self):
        units = ["haskoin-bchreg-node", "haskoin-bchreg-valkey", "haskoin-bchreg-store", "haskoin-bchreg.target"]
        self.active(units)
        self.mine("bchreg", self.cli("bchreg"), 101, 101)
        ps = self.vm.sh("checker", "ps -eo user:32=,comm=", echo=False).splitlines()
        for program in ("bitcoind", "valkey-server", "haskoin-store"):
            owners = sorted({p.split()[0] for p in ps if p.split()[-1].startswith(program[:15])})
            if owners != ["haskoin-store"]:
                raise RuntimeError(f"{program} runs as {owners}")
        log("  bitcoind, valkey-server and haskoin-store run as haskoin-store")
        self.vm.sh("checker", f"sudo {PROFILE}/bin/haskoin-store --version || true")

    def after_reboot(self):
        self.vm.reboot()
        self.active(["haskoin-bchreg-node", "haskoin-bchreg-valkey", "haskoin-bchreg-store"])
        self.follows("bchreg", self.cli("bchreg"), 101)
        self.mine("bchreg", self.cli("bchreg"), 1, 102)

    def main_pid(self, unit):
        return self.vm.sh("checker", f"systemctl show -p MainPID --value {unit}", echo=False).strip()

    def upgrade(self):
        before = self.main_pid("haskoin-bchreg-store")
        self.vm.sh("tester", "cd haskoin-store && sudo nix/services upgrade", timeout=1800)
        self.active(["haskoin-bchreg-node", "haskoin-bchreg-valkey", "haskoin-bchreg-store"])
        after = self.main_pid("haskoin-bchreg-store")
        if after == before:
            raise RuntimeError(f"the store was not restarted (MainPID {before})")
        self.follows("bchreg", self.cli("bchreg"), 102)
        self.vm.sh("tester", "cd haskoin-store && sudo nix/services status")

    def store_alone(self):
        conf = shlex.quote(EXTERNAL_CONF)
        self.vm.sh("checker", f"sudo install -d -o haskoin-store -g haskoin-store /var/lib/external-node && "
                   f"printf %s {conf} | sudo -u haskoin-store tee /var/lib/external-node/bitcoin.conf > /dev/null")
        # the profile's programs, as transient units: they stay with the
        # profile through the store's install
        self.vm.sh("checker", "sudo systemd-run --unit external-node -p User=haskoin-store "
                   f"{PROFILE}/libexec/haskoin-store/btcreg/bitcoind -conf=/var/lib/external-node/bitcoin.conf "
                   "-datadir=/var/lib/external-node")
        self.vm.sh("checker", "sudo systemd-run --unit external-valkey -p User=haskoin-store "
                   f"$(readlink -f {PROFILE}/bin/valkey-server) --port 6390 --bind 127.0.0.1 --save ''")
        self.vm.sh("checker", f"{EXTERNAL_CLI} -rpcwait getblockcount", timeout=300)
        self.vm.sh("tester", "cd haskoin-store && sudo nix/services install --redis-url redis://127.0.0.1:6390 "
                   "--node-rpc http://haskoin:test-only@127.0.0.1:18600/ "
                   "--node-blocks /var/lib/external-node/regtest/blocks btcreg", timeout=1800)
        self.active(["haskoin-btcreg-store", "haskoin-btcreg.target"])
        for part in ("node", "valkey"):
            if self.vm.ok("checker", f"test -e /etc/systemd/system/haskoin-btcreg-{part}.service"):
                raise RuntimeError(f"a unit haskoin-btcreg-{part} for the store alone")
        self.mine("btcreg", EXTERNAL_CLI, 105, 105)
        self.follows("bchreg", self.cli("bchreg"), 102)
        keys = self.vm.sh("checker", "exec 3<>/dev/tcp/127.0.0.1/6390; printf 'DBSIZE\\r\\n' >&3; "
                          "timeout 5 head -n 1 <&3", echo=False).strip()
        if not re.fullmatch(r":[1-9]\d*", keys):
            raise RuntimeError(f"the Valkey elsewhere holds no keys of the store: {keys!r}")
        log(f"  the Valkey elsewhere holds {keys.lstrip(':')} keys")

    def uninstall(self):
        self.vm.sh("tester", "cd haskoin-store && sudo nix/services uninstall btcreg bchreg")
        left = self.vm.sh("checker", "ls /etc/systemd/system | grep haskoin- || true; "
                          "systemctl list-units --all --no-legend 'haskoin-*' | grep -v not-found || true",
                          echo=False).strip()
        if left:
            raise RuntimeError(f"left: {left}")
        if self.vm.ok("checker", f"test -e {PROFILE}"):
            raise RuntimeError("the profile is left")
        self.vm.sh("checker", f"sudo test -d {DATA}/bchreg/.bitcoin/regtest/blocks && sudo test -d {DATA}/btcreg "
                   "&& getent passwd haskoin-store")
        log("  units and profile gone; the data and the user kept")
        self.vm.sh("checker", "sudo systemctl stop external-node external-valkey")
        self.vm.sh("tester", "cd haskoin-store && sudo nix/services uninstall --data btcreg bchreg")
        if self.vm.ok("checker", f"sudo test -e {DATA}/bchreg || sudo test -e {DATA}/btcreg"):
            raise RuntimeError(f"uninstall --data left the data: {self.vm.sh('checker', f'sudo ls -A {DATA}')}")
        log("  with --data, the data of both deleted")

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", "sudo systemctl --no-pager status 'haskoin-*' nix-daemon || true")
        self.vm.sh("checker", "sudo journalctl --no-pager -n 150 -u 'haskoin-*' -u nix-daemon || true")
        if self.distro.key == "fedora":
            self.vm.sh("checker", "sudo ausearch -m avc -ts boot 2>&1 | tail -40 || true")
