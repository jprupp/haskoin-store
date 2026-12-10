"""The tests of the packages (docs/packaging.md, "What is tested where"):

package-install TARGET...   in a fresh container of each target's image: the
                            repository added with its key, the packages
                            installed, upgraded, swapped and removed
                            (packaging/in-container/test-install)
package-vm DISTRO           in a fresh virtual machine of Debian 13, Ubuntu
                            26.04 or Fedora 45: "From a package" of
                            docs/installing.md, then both nodes on regtest with their
                            stores, a reboot, and the life cycle of the
                            packages
repo-sign                   packaging/repo alone, on packages of a few bytes
                            made here: what it signs, install.sh among
                            them, verifies with the key's public half and
                            with nothing else

The first two use the packages that packaging/build left in its work folder,
and all three use repositories that packaging/repo makes, signed by a
throwaway key: an ed25519 key made in a container, whose armored secret key
is a file in $XDG_RUNTIME_DIR (memory) for the run, deleted at its end
however it ends.
"""

import functools
import hashlib
import http.server
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
from pathlib import Path

from checks import Checks, log
from vm import DISTROS, Machine

# A regtest address of nobody's, as host_vm's
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
PUBLISHED = "https://packages.haskoin.com"
MARK = re.compile(r"^<!-- package-vm: ([a-z ]+) -->\n```sh\n(.*?)^```", re.M | re.S)


def targets_table(repo):
    """The lines of packaging/targets, by target."""
    rows = {}
    for line in (repo / "packaging/targets").read_text().splitlines():
        if line.strip() and not line.startswith("#"):
            t, family, image, release, suite, suffix, nodes = line.split()
            rows[t] = dict(family=family, image=image, release=release, suite=suite, suffix=suffix, nodes=nodes)
    return rows


class ThrowawayKey:
    """An ed25519 key made in a container, for one run: its armored secret
    key (file) and its public half (public) in a folder of
    $XDG_RUNTIME_DIR, removed by close()."""

    def __init__(self):
        runtime = os.environ.get("XDG_RUNTIME_DIR")
        if not runtime:
            raise RuntimeError("no XDG_RUNTIME_DIR: the throwaway key is kept in memory only")
        self.dir = Path(tempfile.mkdtemp(prefix="haskoin-pkg-key-", dir=runtime))
        self.file = self.dir / "key.asc"
        self.public = self.dir / "public.asc"
        script = ("gpg --batch --quiet --passphrase '' --quick-gen-key "
                  "'haskoin-store throwaway test key <test@invalid>' ed25519 sign 1d 2> /dev/null "
                  "&& gpg --batch --armor --export-secret-keys > /out/key.asc "
                  "&& gpg --batch --armor --export > /out/public.asc")
        subprocess.run(["podman", "run", "--rm", "--security-opt", "label=disable", "--memory", "512m",
                        "--tmpfs", "/gnupg:rw,size=8m,mode=0700", "-e", "GNUPGHOME=/gnupg",
                        "-v", f"{self.dir}:/out", "docker.io/library/fedora:45",
                        "sh", "-c", "(command -v gpg || dnf install -y -q gnupg2) > /dev/null; " + script], check=True)
        self.file.chmod(0o600)

    def close(self):
        shutil.rmtree(self.dir, ignore_errors=True)


def tiny_packages(work, version, node_note=None, store_note=""):
    """A work folder of packaging/build, work/packages, holding packages of a
    few bytes of the version given (tiny-packages.sh): haskoin-store for
    trixie and fedora45, and a pod package for every APT target. With a
    node_note, haskoin-bitcoin-core too; a note, of the node or of the store,
    changes the bytes of the file and never its name."""
    env = ["-e", f"STORE_NOTE={store_note}"] + ([] if node_note is None else ["-e", f"NODE_NOTE={node_note}"])
    out = work / "packages"
    out.mkdir(parents=True, exist_ok=True)
    for image, kind in (("docker.io/library/debian:trixie", "deb"), ("docker.io/library/fedora:45", "rpm")):
        subprocess.run(["podman", "run", "--rm", "--security-opt", "label=disable", "--memory", "1g",
                        "-v", f"{out}:/out", "-v", f"{Path(__file__).parent / 'tiny-packages.sh'}:/tiny:ro",
                        "-e", f"VERSION={version}", *env, image, "/tiny", kind], check=True)
    return work


def gpgv(public, *files):
    """Whether gpgv verifies a clearsigned file, or a detached signature and
    its file, against the armored public key alone."""
    with tempfile.TemporaryDirectory(prefix="haskoin-gpgv-") as tmp:
        ring = Path(tmp) / "key.gpg"
        subprocess.run(["gpg", "--homedir", tmp, "--batch", "--quiet", "--dearmor", "-o", str(ring), str(public)],
                       check=True)
        return subprocess.run(["gpgv", "--keyring", str(ring), *map(str, files)], capture_output=True).returncode == 0


def make_repo(repo, work, out, url, key):
    subprocess.run([str(repo / "packaging/repo"), "--key", str(key.file), "--out", str(out), "--work", str(work),
                    "--url", url, "--other-key"], check=True)


STORE_FILE = re.compile(r"^haskoin-store[_-](\d+(?:\.\d+)*)(~[^-_]*)?-\d")


def version_key(version, pre):
    """The order of the versions of the store: 3.0.0~DATE.TIME.COMMIT (a
    pre-release, `pre` holding what follows the tilde) sorts below 3.0.0."""
    return (tuple(int(n) for n in version.split(".")), pre is None, (pre or "").lstrip("~"))


def earlier_store_package(site, row, release_version):
    """The newest file of the package haskoin-store for a target in the
    repositories folder `site` (the layout that packaging/repo writes) that
    is of an earlier version than the release's, or None."""
    if row["family"] == "fedora":
        folder = site / "fedora" / row["release"] / "x86_64"
    else:
        folder = site / row["family"] / "pool" / row["release"] / "main/h/haskoin-store"
    ours = version_key(release_version, None)
    found = []
    for f in folder.glob("haskoin-store[_-]*") if folder.is_dir() else []:
        m = STORE_FILE.match(f.name)  # not haskoin-store-pod-*: no digit follows
        if m and version_key(m[1], m[2]) < ours:
            found.append((version_key(m[1], m[2]), f))
    return max(found)[1] if found else None


class PackageInstall:
    """package-install: the packages of every target, in signed repositories
    made with a throwaway key, installed in a fresh container of the
    target's image (packaging/in-container/test-install). With `previous`,
    the repositories folder of the earlier releases (a release's
    PACKAGES_SITE), and the release's version, the newest earlier haskoin-store
    it holds for a target is in the repository too, so that the test installs
    it first and upgrades to the release's; none there, and the upgrade is
    skipped, which the output says."""

    def __init__(self, targets, repo, work, run_dir, previous=None, release_version=None):
        table = targets_table(repo)
        self.repo = repo
        self.work = work
        self.run = run_dir
        self.targets = [t for t in (table if targets == ["all"] else targets)]
        for t in self.targets:
            if t not in table:
                raise SystemExit(f"package-install: no target {t} in packaging/targets")
            if not (work / "packages" / t).is_dir():
                raise SystemExit(f"package-install: nothing built for {t} in {work} (packaging/build {t})")
        self.table = table
        self.previous = previous
        self.release_version = release_version
        self.checks = Checks("package-install: " + " ".join(self.targets), stop=False)

    def earlier_packages(self):
        """A work folder of packaging/build holding the earlier store package
        of each target, copied from the repositories folder, or None."""
        if self.previous is None:
            return None
        older = self.run / "earlier"
        for t in self.targets:
            f = earlier_store_package(self.previous, self.table[t], self.release_version)
            if f is None:
                log(f"package-install: {t}: no earlier haskoin-store in {self.previous}: the upgrade is skipped")
                continue
            log(f"package-install: {t}: installs {f.name}, published in {self.previous}, then upgrades to "
                f"{self.release_version}")
            (older / "packages" / t).mkdir(parents=True, exist_ok=True)
            shutil.copy2(f, older / "packages" / t)
        return older if older.is_dir() else None

    def main(self):
        key = None
        try:
            self.run.mkdir(parents=True)
            key = ThrowawayKey()
            older = self.earlier_packages()
            if older is not None:
                make_repo(self.repo, older, self.run / "repo", "file:///repo", key)
            make_repo(self.repo, self.work, self.run / "repo", "file:///repo", key)
            for t in self.targets:
                self.checks.run(f"{t}: install, upgrade, swap, remove", self.one, t)
        finally:
            if key:
                key.close()
            shutil.rmtree(self.run, ignore_errors=True)
        log(self.checks.summary())
        return 1 if self.checks.failed else 0

    def one(self, t):
        row = self.table[t]
        p = subprocess.run(["podman", "run", "--rm", "--name", f"haskoin-pkg-test-{t}", "--security-opt",
                            "label=disable", "--memory", "2g",
                            "-v", f"{self.run / 'repo'}:/repo:ro",
                            "-v", f"{self.repo / 'packaging/in-container'}:/in-container:ro",
                            "-v", f"{self.repo / 'packaging/haskoin-store.asc'}:/other-key.asc:ro",
                            "-e", f"FAMILY={row['family']}", "-e", f"RELEASE={row['release']}",
                            "-e", f"SUFFIX={row['suffix']}", row["image"], "/in-container/test-install"],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        for line in p.stdout.splitlines():
            log("  | " + line)
        if p.returncode != 0 or "PASSED:" not in p.stdout:
            raise RuntimeError(next((ln for ln in p.stdout.splitlines() if ln.startswith("FAILED")), "failed"))


class RepoSign:
    """repo-sign: packaging/repo on the packages of tiny_packages, with a
    throwaway key: the indexes and install.sh signed, each signature
    verified against the key's public half, and refused by another key or
    after one byte of the file changed."""

    def __init__(self, repo, run_dir):
        self.repo = repo
        self.run = run_dir
        self.key = None
        self.checks = Checks("repo-sign: packaging/repo on packages of a few bytes")

    def main(self):
        try:
            shutil.rmtree(self.run, ignore_errors=True)
            self.run.mkdir(parents=True)
            self.key = ThrowawayKey()
            c = self.checks
            c.run("packages of a few bytes, for trixie, the pod pool and fedora45", tiny_packages,
                  self.run / "work", "9.9.9", "first")
            c.run("the key refused without --other-key, and taken with it", self.key_choice)
            c.run("packaging/repo --install-script, with --other-key", self.sign)
            c.run("InRelease and repomd.xml verify against the key's public half", self.indexes)
            c.run("the packages of trixie alone, the table's last target absent: its repository", self.debian_alone)
            c.run("install.sh is the stamped file, and install.sh.asc verifies it", self.script)
            c.run("one byte of install.sh changed: the signature fails", self.one_byte)
            c.run("another key (packaging/haskoin-store.asc): the signature fails", self.other_key)
            c.run("an install.sh not stamped is refused", self.not_stamped)
            c.run("a node package built again with other bytes: the published file stays", self.node_again)
            c.run("a store package with other bytes under a published name is refused", self.store_changed)
        finally:
            if self.key:
                self.key.close()
            shutil.rmtree(self.run, ignore_errors=True)
        log(self.checks.summary())
        return 1 if self.checks.failed else 0

    def packaging_repo(self, *args):
        return subprocess.run([str(self.repo / "packaging/repo"), "--key", str(self.key.file), *args],
                              capture_output=True, text=True)

    def key_choice(self):
        refused = self.packaging_repo("--check-key")
        if refused.returncode == 0 or "--other-key" not in refused.stderr:
            raise RuntimeError(f"a throwaway key was taken without --other-key: {refused.stdout}{refused.stderr}")
        taken = self.packaging_repo("--check-key", "--other-key")
        if taken.returncode != 0:
            raise RuntimeError(f"--check-key --other-key refused the key: {taken.stderr}")

    def sign(self):
        setup = (self.repo / "containers/pod/setup").read_text()
        (self.run / "stamped").write_text(setup.replace("release_commit=@COMMIT@", "release_commit=" + "0a" * 20))
        done = self.packaging_repo("--other-key", "--out", str(self.run / "out"), "--work", str(self.run / "work"),
                                   "--url", "file:///repo", "--install-script", str(self.run / "stamped"))
        log(done.stdout + done.stderr)
        if done.returncode != 0:
            raise RuntimeError("packaging/repo failed")

    def indexes(self):
        out = self.run / "out"
        if not gpgv(self.key.public, out / "debian/dists/trixie/InRelease"):
            raise RuntimeError("debian/dists/trixie/InRelease does not verify")
        repomd = out / "fedora/45/x86_64/repodata/repomd.xml"
        if not gpgv(self.key.public, f"{repomd}.asc", repomd):
            raise RuntimeError("repomd.xml.asc does not verify")

    def debian_alone(self):
        """A work folder that holds one target, and not the last line of
        packaging/targets: packaging/repo once stopped there, without a word."""
        shutil.copytree(self.run / "work/packages/trixie", self.run / "alone/packages/trixie")
        done = self.packaging_repo("--other-key", "--out", str(self.run / "out-alone"), "--work",
                                   str(self.run / "alone"), "--url", "file:///repo")
        if done.returncode != 0:
            raise RuntimeError(f"packaging/repo failed with status {done.returncode}: {done.stdout}{done.stderr}")
        if not gpgv(self.key.public, self.run / "out-alone/debian/dists/trixie/InRelease"):
            raise RuntimeError("debian/dists/trixie/InRelease does not verify")

    def script(self):
        out = self.run / "out"
        if (out / "install.sh").read_bytes() != (self.run / "stamped").read_bytes():
            raise RuntimeError("install.sh is not the stamped file")
        for public in (self.key.public, out / "keys/haskoin-store.asc"):
            if not gpgv(public, out / "install.sh.asc", out / "install.sh"):
                raise RuntimeError(f"install.sh.asc does not verify against {public}")

    def one_byte(self):
        changed = bytearray((self.run / "out/install.sh").read_bytes())
        changed[len(changed) // 2] ^= 1
        (self.run / "changed.sh").write_bytes(changed)
        if gpgv(self.key.public, self.run / "out/install.sh.asc", self.run / "changed.sh"):
            raise RuntimeError("the signature verifies a changed install.sh")

    def other_key(self):
        out = self.run / "out"
        if gpgv(self.repo / "packaging/haskoin-store.asc", out / "install.sh.asc", out / "install.sh"):
            raise RuntimeError("the signature of the throwaway key verifies against the published key")

    def not_stamped(self):
        done = self.packaging_repo("--other-key", "--out", str(self.run / "out"), "--work", str(self.run / "work"),
                                   "--install-script", str(self.repo / "containers/pod/setup"))
        if done.returncode == 0 or "not stamped" not in done.stderr:
            raise RuntimeError(f"packaging/repo took a script not stamped: {done.stderr}")

    def published(self):
        out = self.run / "out"
        return {str(f.relative_to(out)): hashlib.sha256(f.read_bytes()).hexdigest()
                for f in sorted(out.rglob("*")) if f.suffix in (".deb", ".rpm")}

    def node_again(self):
        before = self.published()
        nodes = [name for name in before if "haskoin-bitcoin-core" in name]
        if len(nodes) != 2:
            raise RuntimeError(f"expected a node package for trixie and fedora45, found {nodes}")
        # a second build: the node's packages new, and everything else the files published
        again = tiny_packages(self.run / "again", "9.9.9", "second")
        for f in (self.run / "work/packages").rglob("*"):
            if f.is_file() and "haskoin-bitcoin-core" not in f.name:
                shutil.copy2(f, again / "packages" / f.relative_to(self.run / "work/packages"))
        done = self.packaging_repo("--other-key", "--out", str(self.run / "out"), "--work", str(again))
        log(done.stdout + done.stderr)
        if done.returncode != 0:
            raise RuntimeError("packaging/repo refused a node package built again")
        if self.published() != before:
            raise RuntimeError("a published file changed")
        for name in nodes:
            if f"kept: {name} (a node package built again" not in done.stdout:
                raise RuntimeError(f"no line that says {name} was kept as published")

    def store_changed(self):
        before = self.published()
        changed = tiny_packages(self.run / "changed", "9.9.9", "first", "other bytes")
        done = self.packaging_repo("--other-key", "--out", str(self.run / "out"), "--work", str(changed))
        if done.returncode == 0 or "published already, with other content" not in done.stderr:
            raise RuntimeError(f"a store package with other bytes was not refused: {done.stdout}{done.stderr}")
        if self.published() != before:
            raise RuntimeError("a published file changed")


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


# What each node is on regtest in the machine: its package, unit, settings,
# data folder, the store's instance and port.
NODES = {
    "core": dict(unit="bitcoin.service", conf="/etc/bitcoin/bitcoin.conf", data="/var/lib/bitcoin",
                 net="btcreg", port=3000, version="Bitcoin Core"),
    "cash": dict(package="haskoin-bitcoin-cash-node", unit="bitcoin-cash-node.service",
                 conf="/etc/bitcoin-cash-node/bitcoin.conf", data="/var/lib/bitcoin-cash-node",
                 net="bchreg", port=3001, version="Bitcoin Cash Node"),
}


class PackageVm:
    def __init__(self, distro, repo, work, cache, keep, cpus, memory):
        if distro not in ("debian", "ubuntu", "fedora"):
            raise SystemExit("package-vm: debian, ubuntu or fedora")
        self.key_name = distro
        self.distro = DISTROS[distro]
        self.target = {"debian": "trixie", "ubuntu": "resolute", "fedora": "fedora45"}[distro]
        self.repo = repo
        self.work = work
        self.keep = keep
        self.run = cache / "runs" / f"package-vm-{distro}-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = Machine(self.distro, cache, self.run, cpus, memory)
        self.apt = distro != "fedora"
        self.checks = Checks(f"package-vm {distro}: {self.distro.name}", self.diagnostics)
        self.server = None

    def main(self):
        c = self.checks
        key = None
        try:
            if not (self.work / "packages" / self.target).is_dir():
                raise SystemExit(f"package-vm: nothing built for {self.target} (packaging/build {self.target})")
            self.run.mkdir(parents=True)
            key = ThrowawayKey()
            url = self.serve()
            make_repo(self.repo, self.work, self.run / "repo", url, key)
            key.close()
            key = None
            blocks = self.readme_blocks(url)
            c.run("machine: image verified, disk, boot", self.machine)
            for n, block in enumerate(blocks, 1):
                c.run(f"readme block {n}: {block.strip().splitlines()[0][:60]}", self.vm.sh, "tester",
                      "set -e\n" + block, True, True, 1800)
            c.run("installed with the recommendations: a node of Bitcoin, Valkey", self.recommended)
            c.run("Valkey as the host install sets it, enabled", self.valkey)
            c.run("bitcoin on regtest, its store btcreg: 101 blocks followed, /health ok", self.chain, "core")
            c.run("reboot, nobody logged in: back, and one block more followed", self.after_reboot, "core")
            c.run("Bitcoin Cash Node in place of Bitcoin Core: bchreg followed", self.swap_to_cash)
            c.run("haskoin-store removed: the stores' data kept", self.removal)
        finally:
            if key:
                key.close()
            if self.server:
                self.server.shutdown()
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def serve(self):
        """The repositories, on a port of the host's loopback, which the
        machine reaches at 10.0.2.2 (QEMU's user network)."""
        (self.run / "repo").mkdir()
        handler = functools.partial(Quiet, directory=str(self.run / "repo"))
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return f"http://10.0.2.2:{self.server.server_address[1]}"

    def readme_blocks(self, url):
        readme = (self.repo / "docs/installing.md").read_text()
        start = readme.index("## From a package")
        end = readme.index("\n## ", start + 1)
        blocks = [body.replace(PUBLISHED, url) for systems, body in MARK.findall(readme[start:end])
                  if self.key_name in systems.split() or "all" in systems.split()]
        if not blocks:
            raise RuntimeError(f"docs/installing.md marks no block of From a package for {self.key_name}")
        # the page's last block enables the units of mainnet: the test
        # runs regtest, whose instance it makes itself (docs/installing.md, "Another
        # network")
        return [b for b in blocks if "systemctl enable" not in b]

    def machine(self):
        self.vm.make()
        self.vm.boot()

    def installed(self, name):
        q = f"dpkg-query -W -f '${{Status}}' {name} | grep -q 'ok installed'" if self.apt else f"rpm -q {name}"
        return self.vm.ok("checker", q)

    def recommended(self):
        node = "haskoin-bitcoin-core"
        valkey = "valkey-server" if self.apt else "valkey"
        for p in ("haskoin-store", node, valkey):
            if not self.installed(p):
                raise RuntimeError(f"{p} not installed")
        self.vm.sh("checker", "haskoin-store --version; /usr/bin/bitcoind --version | head -1")
        self.vm.sh("checker", "systemctl is-enabled bitcoin.service haskoin-store@btc.service || true")

    def valkey(self):
        unit = "valkey-server" if self.apt else "valkey"
        self.vm.sh("tester", "printf 'save \"\"\\nappendonly no\\n' | sudo tee -a /etc/valkey/valkey.conf > /dev/null")
        self.vm.sh("tester", f"sudo systemctl enable {unit} && sudo systemctl restart {unit}")

    def regtest(self, node):
        """The page's "Another network" for regtest: the node's settings
        on regtest, and an instance of the store for it."""
        n = NODES[node]
        self.vm.sh("tester", "\n".join([
            "set -e",
            f"sudo sed -i -e '1i regtest=1' -e 's/^\\[main\\]/[regtest]/' {n['conf']}",
            f"sudo install -d -o bitcoin -g bitcoin -m 0750 /var/lib/haskoin/{n['net']} "
            f"/var/lib/haskoin/{n['net']}/.bitcoin",
            f"sudo ln -sfn {n['conf']} /var/lib/haskoin/{n['net']}/.bitcoin/bitcoin.conf",
            f"sudo install -d /etc/haskoin-store/{n['net']}",
            f"printf 'NET={n['net']}\\nPORT={n['port']}\\n' | sudo tee /etc/haskoin-store/{n['net']}/store.env",
            f"sudo systemctl enable --now {n['unit']} haskoin-store@{n['net']}",
        ]))

    def cli(self, node):
        n = NODES[node]
        return f"sudo -u bitcoin bitcoin-cli -conf={n['conf']}"

    def chain(self, node):
        self.regtest(node)
        self.active(node)
        self.mine_and_follow(node, 101)
        # what the store found of its node, and the node's own files
        self.vm.sh("checker", f"sudo ls -la {NODES[node]['data']}/regtest | head -5")
        if not self.apt:
            self.vm.sh("checker", "getenforce; ps -eZ | grep -E 'bitcoind|haskoin-store' | grep -v grep")

    def active(self, node):
        n = NODES[node]
        units = [n["unit"], f"haskoin-store@{n['net']}"]
        deadline = time.monotonic() + 300
        while True:
            states = self.vm.sh("checker", f"systemctl is-active {' '.join(units)} || true", echo=False).split()
            if states == ["active"] * len(units):
                return
            if time.monotonic() > deadline:
                raise RuntimeError(f"not all active after 300 s: {dict(zip(units, states))}")
            time.sleep(2)

    def mine_and_follow(self, node, blocks):
        cli = self.cli(node)
        self.vm.sh("checker", f"{cli} -rpcwait getblockcount", timeout=300)
        self.vm.sh("checker", f"{cli} generatetoaddress {blocks} {ADDRESS} > /dev/null")
        want = int(self.vm.sh("checker", f"{cli} getblockcount", echo=False).strip())
        port = NODES[node]["port"]
        deadline = time.monotonic() + 600
        while True:
            best = self.vm.sh("checker", f"curl -s http://127.0.0.1:{port}/block/best?notx=true", echo=False,
                              check=False)
            health = self.vm.sh("checker", f"curl -s http://127.0.0.1:{port}/health", echo=False, check=False)
            try:
                height = json.loads(best)["height"]
                ok = json.loads(health)["ok"]
            except (ValueError, KeyError, TypeError):
                height, ok = None, False
            if height == want and ok is True:
                log(f"  the store at the node's height {height}, /health ok")
                return
            if time.monotonic() > deadline:
                raise RuntimeError(f"after 600 s: node {want}, store {best[:200]!r}, health {health[:300]!r}")
            time.sleep(2)

    def after_reboot(self, node):
        self.vm.reboot()
        self.active(node)
        self.mine_and_follow(node, 1)

    def swap_to_cash(self):
        self.vm.sh("tester", "sudo systemctl disable --now haskoin-store@btcreg bitcoin.service")
        if self.apt:
            self.vm.sh("tester", "sudo apt-get install -y haskoin-bitcoin-cash-node")
        else:
            self.vm.sh("tester", "sudo dnf install -y --allowerasing haskoin-bitcoin-cash-node")
        self.vm.sh("checker", "/usr/bin/bitcoind --version | head -1 | grep 'Bitcoin Cash Node'")
        self.chain("cash")

    def removal(self):
        self.vm.sh("tester", "sudo systemctl disable --now haskoin-store@bchreg")
        if self.apt:
            self.vm.sh("tester", "sudo apt-get remove -y haskoin-store")
        else:
            self.vm.sh("tester", "sudo dnf remove -y haskoin-store")
        self.vm.sh("checker", "sudo test -d /var/lib/haskoin/btcreg/.haskoin-store -o -d /var/lib/haskoin/btcreg")
        self.vm.sh("checker", "sudo ls /var/lib/haskoin /var/lib/haskoin/bchreg")

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", "sudo systemctl --no-pager status 'haskoin-store@*' bitcoin.service "
                   "bitcoin-cash-node.service 'valkey*' || true")
        self.vm.sh("checker", "sudo journalctl --no-pager -n 150 -u 'haskoin-store@*' -u bitcoin.service "
                   "-u bitcoin-cash-node.service || true")
        if not self.apt:
            self.vm.sh("checker", "sudo ausearch -m avc -ts boot 2>/dev/null | tail -40 || true")
