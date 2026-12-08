"""pod-cache: the binary cache of a release, in a fresh virtual machine of
Fedora 45, Debian 13 or Ubuntu 26.04 (README, "Running in a Podman pod").

What it proves, in order:

  1. A cache written by scripts/publish-nix-cache, from this checkout's
     HEAD, with a key made for the run and thrown away with it, and served
     from the host by a plain static web server (Python's http.server, on
     the host's 127.0.0.1, which the machine reaches at 10.0.2.2 through
     QEMU's user network).
  2. A first install for one user, of both regtest pods, from an empty Nix
     store, with the cache's address and key given through the installer's
     own options (--no-cache, which leaves out the cache of
     containers/pod/nix-cache, and --nix-option extra-substituters and
     extra-trusted-public-keys), builds nothing that the cache holds: every
     line "building '...drv'" of Nix's output is read, and none may name a
     package of the cache, nor GHC, the store, a node or Valkey. The
     install's time is printed. Both nodes then answer, on images of the
     release of the checkout; then the pods are uninstalled with their
     data, which takes the volume haskoin-nix with them.
  3. The same install with the cache's address pointing at nothing (a port
     of the host where nothing listens) goes on from source: Nix warns that
     the cache does not answer, then compiles a package that the cache
     would have given. The test does not wait for the build to end, most of
     an hour: it stops there, and the machine is deleted.

The source is this checkout's HEAD, copied with git archive, and the same
files make the cache and the machine's repository (made a repository with
no commit, since the installer copies the files that git tracks), so that
both evaluate to the same store paths.
"""

import os
import re
import shlex
import subprocess
import time

from checks import Checks, log
from pod_vm import PACKAGES
from vm import DISTROS, Machine, die_with_parent, free_port

# the packages that a first install from the cache must never build
NEVER_BUILT = re.compile(r"ghc|haskoin|bitcoin|valkey")


def built(output):
    """The names of the derivations that Nix's output says it built, in
    order: "building '/nix/store/HASH-NAME.drv'..." gives NAME."""
    return re.findall(r"building '/nix/store/[a-z0-9]{32}-([^']*)\.drv'", output)


class CacheVm:
    def __init__(self, distro, repo, cache, keep, cpus, memory):
        self.distro = DISTROS[distro]
        self.repo = repo
        self.keep = keep
        stamp = time.strftime("%Y%m%d-%H%M%S")
        self.run = cache / "runs" / f"pod-cache-{distro}-{stamp}"
        self.vm = Machine(self.distro, cache, self.run, cpus, memory)
        self.server = None
        self.checks = Checks(f"pod-cache {distro}: {self.distro.name}", self.diagnostics)

    def main(self):
        c = self.checks
        try:
            c.run("source: git archive of HEAD", self.source)
            c.run("the cache: scripts/publish-nix-cache with a key made for the run", self.write_cache)
            c.run("the cache served by a static web server of the host", self.serve)
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("Podman from the distribution", self.podman)
            c.run("tester: sub-ids and lingering", self.for_one_user)
            c.run("a first install from the cache builds nothing that the cache holds", self.from_cache)
            c.run("the nodes answer, on images of the checkout's release; then uninstalled", self.pods_run)
            c.run("a cache that does not answer: the build goes on from source", self.fallback)
        finally:
            if self.server is not None:
                self.server.terminate()
                self.server.wait()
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
        self.version = re.search(r"^version: *(\S+)", (src / "package.yaml").read_text(), re.M).group(1)

    def write_cache(self):
        # the key, made in the pinned image of Nix (nothing of Nix on the
        # host), straight into a file of the run's folder: never printed
        common = (self.run / "src/containers/pod/common.sh").read_text()
        image = re.search(r"^nix_image=(\S+)", common, re.M).group(1)
        secret = self.run / "cache-key"
        with os.fdopen(os.open(secret, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as f:
            subprocess.run(["podman", "run", "--rm", "--env", "NIX_CONFIG=experimental-features = nix-command",
                            image, "nix", "key", "generate-secret", "--key-name", "release-tests-1"],
                           stdout=f, check=True)
        self.public = subprocess.run(
            ["podman", "run", "--rm", "-i", "--env", "NIX_CONFIG=experimental-features = nix-command",
             image, "nix", "key", "convert-secret-to-public"],
            stdin=open(secret, "rb"), capture_output=True, text=True, check=True).stdout.strip()
        log(f"  the run's public key: {self.public}")
        start = time.monotonic()
        # the build on the host takes no more processors than the machine
        # is given (--cpus): the host may be shared
        subprocess.run([str(self.run / "src/scripts/publish-nix-cache"), "--key", str(secret),
                        "--out", str(self.run / "cache"), "--published", "none",
                        "--nix-option", "cores", str(self.vm.cpus)], check=True)
        log(f"  the cache written in {time.monotonic() - start:.0f} s")
        # the names of its paths, from its narinfo files
        self.names = set()
        for info in (self.run / "cache").glob("*.narinfo"):
            path = re.search(r"^StorePath: /nix/store/[a-z0-9]{32}-(\S+)", info.read_text(), re.M).group(1)
            self.names.add(path)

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
        log(f"  serving {self.run / 'cache'} on 127.0.0.1:{self.port}, the machine's 10.0.2.2:{self.port}")

    def machine(self):
        self.vm.make()
        self.vm.boot()
        self.vm.copy_in("tester", self.run / "src", "haskoin-store")

    def podman(self):
        self.vm.sh("tester", PACKAGES[self.distro.key], timeout=1800)
        self.vm.sh("tester", "podman --version && cd haskoin-store && git init -q && git add -A")

    def for_one_user(self):
        out = self.vm.sh("tester", 'grep "^$USER:" /etc/subuid /etc/subgid || true')
        if out.count(":") < 4:
            self.vm.sh("tester", "sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "
                       "$USER && podman system migrate")
        self.vm.sh("tester", "sudo loginctl enable-linger $USER")

    def install(self, url):
        """The installer's command, with the cache at url and the run's key."""
        return ("containers/pod/install --no-cache"
                f" --nix-option extra-substituters {url}"
                f" --nix-option extra-trusted-public-keys {shlex.quote(self.public)} btcreg bchreg")

    def held(self, name):
        """Whether a derivation of that name has its output in the cache
        (a derivation of several outputs adds their names to its own)."""
        return name in self.names or any(n.startswith(name + "-") for n in self.names)

    def from_cache(self):
        start = time.monotonic()
        out = self.vm.sh("tester", f"cd haskoin-store && {self.install(f'http://10.0.2.2:{self.port}')}",
                         timeout=3 * 3600)
        took = time.monotonic() - start
        names = built(out)
        fetched = re.findall(r"copying path '/nix/store/[a-z0-9]{32}-([^']*)' from 'http://10\.0\.2\.2", out)
        log(f"  the install took {took:.0f} s ({took / 60:.1f} min)")
        log(f"  {len(fetched)} paths taken from the run's cache; built: {', '.join(names) or 'nothing'}")
        wrong = [n for n in names if self.held(n) or NEVER_BUILT.search(n)]
        if wrong:
            raise RuntimeError(f"built what the cache holds: {', '.join(wrong)}")
        if not any(n.startswith("haskoin-store") for n in fetched):
            raise RuntimeError("the store was not taken from the run's cache")

    def pods_run(self):
        for net in ("btcreg", "bchreg"):
            label = self.vm.sh("tester", "podman image inspect --format "
                               "'{{index .Labels \"org.haskoin.pod.version\"}}' "
                               f"localhost/haskoin-pod-{net}:latest", echo=False).strip()
            if label != self.version:
                raise RuntimeError(f"the image of {net} is of release {label}, not {self.version}")
            node = f"podman exec haskoin-{net}-node bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data"
            deadline = time.monotonic() + 300
            while not self.vm.ok("tester", f"{node} getblockcount"):
                if time.monotonic() > deadline:
                    raise RuntimeError(f"the node of {net} does not answer after 300 s")
                time.sleep(2)
            log(f"  haskoin-{net}: release {label}, its node answers")
        self.vm.sh("tester", "cd haskoin-store && containers/pod/uninstall --data btcreg bchreg")
        if self.vm.ok("tester", "podman volume exists haskoin-nix"):
            raise RuntimeError("the volume haskoin-nix is left: the next install would not start empty")

    def fallback(self):
        dead = free_port()
        url = f"http://10.0.2.2:{dead}"
        # in the background, in a session of its own, so that it can be
        # stopped whole once it compiles
        self.vm.sh("tester", f"cd haskoin-store && setsid {self.install(url)} > ~/fallback.log 2>&1 "
                   "< /dev/null & echo $! > ~/fallback.pid")
        start = time.monotonic()
        try:
            while True:
                out = self.vm.sh("tester", "cat ~/fallback.log", echo=False)
                compiled = [n for n in built(out) if self.held(n) and not n.startswith("cabal2nix-")]
                if compiled:
                    break
                if not self.vm.ok("tester", "kill -0 $(cat ~/fallback.pid)"):
                    raise RuntimeError("the install ended before it compiled anything:\n" + out[-3000:])
                if time.monotonic() - start > 3600:
                    raise RuntimeError("nothing compiled within an hour")
                time.sleep(10)
        finally:
            self.vm.sh("tester", "kill -- -$(cat ~/fallback.pid) 2> /dev/null; "
                       "podman ps --quiet | xargs -r podman kill > /dev/null || true", check=False)
        warned = f"unable to download '{url}/nix-cache-info'" in out
        log(f"  after {time.monotonic() - start:.0f} s, compiling {compiled[0]}, which the cache holds")
        log(f"  Nix warned that {url} does not answer: {warned}")
        if not warned:
            raise RuntimeError(f"no warning that {url} does not answer")

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", "sudo journalctl --no-pager -n 100 || true")
