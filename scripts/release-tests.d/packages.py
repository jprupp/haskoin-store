"""The tests of the packages (docs/packaging.md, "What is tested where"):

repo-sign                   packaging/repo alone, on packages of a few bytes
                            made here: what it signs, install.sh among
                            them, verifies with the key's public half and
                            with nothing else

It uses repositories that packaging/repo makes, signed by a throwaway key:
an ed25519 key made in a container, whose armored secret key is a file in
$XDG_RUNTIME_DIR (memory) for the run, deleted at its end however it ends.
The pod packages are tested by pod_package_vm.py, which also takes
ThrowawayKey, make_repo and targets_table from here.
"""

import hashlib
import http.server
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from checks import Checks, log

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


def tiny_packages(work, version, node_note=None, pod_note=""):
    """A work folder of packaging/build, work/packages, holding packages of a
    few bytes of the version given (tiny-packages.sh): haskoin-store-pod-common
    for the pod pool of the APT targets and for fedora45. With a node_note,
    haskoin-bitcoin-core too, for trixie and fedora45; a note, of the node or
    of the pod package, changes the bytes of the file and never its name."""
    env = ["-e", f"POD_NOTE={pod_note}"] + ([] if node_note is None else ["-e", f"NODE_NOTE={node_note}"])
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
            c.run("a pod package with other bytes under a published name is refused", self.pod_changed)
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

    def pod_changed(self):
        before = self.published()
        changed = tiny_packages(self.run / "changed", "9.9.9", "first", "other bytes")
        done = self.packaging_repo("--other-key", "--out", str(self.run / "out"), "--work", str(changed))
        if done.returncode == 0 or "published already, with other content" not in done.stderr:
            raise RuntimeError(f"a pod package with other bytes was not refused: {done.stdout}{done.stderr}")
        if self.published() != before:
            raise RuntimeError("a published file changed")


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass
