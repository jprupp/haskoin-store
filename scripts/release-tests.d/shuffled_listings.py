"""shuffled-listings: the specs that use folders, each time with the entries
of every folder listed in another order.

A file system may list a folder in any order: btrfs gives the oldest entry
first, a tmpfs the newest, ext4 the order of a hash. A test, or the store,
that relies on the order passes on one machine and fails on another. Here a
library loaded before the C library (shuffled-listings.c) sorts each listing
by a hash of a seed and the names. The seed 0 gives folders before files.

The specs are those whose module, or a module of the tests that it imports,
imports System.Directory or System.IO.Temp, without those that need
containers, which are too slow to run so many times. The programs that a
spec starts list folders as usual.
"""

import os
import re
import shutil
import subprocess
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from checks import Checks, log, minutes, workspace_flake

HERE = Path(__file__).resolve().parent

# The specs that start nodes or a Valkey in containers
CONTAINERS = {
    "Haskoin.Store.Fleet.CacheSpec",
    "Haskoin.Store.Fleet.FullSpec",
    "Haskoin.Store.Fleet.ShortfallSpec",
    "Haskoin.Store.IntegrationSpec",
    "Haskoin.Store.JsonSpec",
    "Haskoin.Store.MempoolSpec",
    "Haskoin.Store.MirrorNodeSpec",
    "Haskoin.Store.NodeAxiomsSpec",
    "Haskoin.Store.ServicesSpec",
    "Haskoin.Store.SharedNodeSpec",
    "Haskoin.Store.StartSpec",
    "Haskoin.Store.Web.AnswersSpec",
    "Haskoin.Store.Web.HealthSpec",
}


def specs(tests):
    """The spec modules to run, from the imports of the modules in a folder."""
    imports = {}
    for path in tests.rglob("*.hs"):
        name = ".".join(path.relative_to(tests).with_suffix("").parts)
        imports[name] = set(re.findall(r"^import\s+(?:qualified\s+)?([\w.]+)", path.read_text(), re.M))
    gone = CONTAINERS - imports.keys()
    if gone:
        raise RuntimeError(f"no such spec, correct CONTAINERS: {', '.join(sorted(gone))}")

    def reached(module):
        seen, todo = set(), [module]
        while todo:
            for i in imports.get(todo.pop(), ()):
                if i not in seen:
                    seen.add(i)
                    todo.append(i)
        return seen

    return sorted(m for m in imports.keys() - CONTAINERS - {"Spec"}
                  if m.endswith("Spec") and {"System.Directory", "System.IO.Temp"} & reached(m))


class ShuffledListings:
    def __init__(self, repo, orders, jobs, stack_mode=False):
        self.repo = repo
        self.orders = orders
        self.jobs = jobs
        self.stack_mode = stack_mode

    def main(self):
        checks = Checks("shuffled-listings")
        # a short name: the path of a Unix socket holds 107 bytes at most
        self.work = Path(tempfile.mkdtemp(prefix="sl", dir="/var/tmp"))
        try:
            checks.run("the tests and the library are built", self.build)
            checks.run("the library changes the order of a listing", self.library_works)
            if not checks.failed:
                # one order says nothing about the others
                checks.stop = False
                self.run_orders(checks)
        finally:
            shutil.rmtree(self.work, ignore_errors=True)
        log(checks.summary())
        return 1 if checks.failed else 0

    def build(self):
        if self.stack_mode:
            dist = subprocess.run(["stack", "path", "--dist-dir"], cwd=self.repo, check=True,
                                  stdout=subprocess.PIPE, text=True).stdout.strip()
            spec = self.repo / dist / "build" / "spec" / "spec"
            if not spec.is_file():
                subprocess.run(["stack", "build", "--test", "--no-run-tests", "haskoin-store:test:spec"],
                               cwd=self.repo, check=True)
            self.env = dict(os.environ)
            self.spec = spec
        else:
            subprocess.run(["haskell-dev", "build", "--nix"], cwd=self.repo, check=True)
            out = subprocess.run(["nix", "develop", "--accept-flake-config", f"{workspace_flake(self.repo)}#haskoin-store",
                                  "-c", "env", "-0"], cwd=self.repo, check=True, stdout=subprocess.PIPE).stdout
            self.env = dict(v.split("=", 1) for v in os.fsdecode(out).split("\0") if "=" in v)
            built = [p for p in self.repo.glob("dist-haskell-dev-nix/build/*/*/*/t/spec/noopt/build/spec/spec")
                     if p.is_file()]
            if not built:
                raise RuntimeError("haskell-dev built no test program in dist-haskell-dev-nix")
            self.spec = max(built, key=lambda p: p.stat().st_mtime)
        self.library = self.work / "listings.so"
        # the compiler of the development shell, for its C library
        subprocess.run([self.env.get("CC", "cc"), "-O1", "-Wall", "-Werror", "-shared", "-fPIC", "-o", self.library,
                        HERE / "shuffled-listings.c", "-ldl", "-lpthread"], env=self.env, check=True)

    def shuffled(self, order, folder):
        return {**self.env, "LD_PRELOAD": str(self.library), "LISTING_SEED": str(order), "TMPDIR": str(folder)}

    def library_works(self):
        folder = self.work / "probe"
        folder.mkdir()
        for i in range(20):
            (folder / f"a{i}").touch()
        (folder / "z").mkdir()
        ls = shutil.which("ls", path=self.env["PATH"])

        def listed(order):
            return subprocess.run([ls, "-U", folder], env=self.shuffled(order, self.work), check=True,
                                  stdout=subprocess.PIPE, text=True).stdout.split()

        lists = [listed(order) for order in range(4)]
        if any(sorted(found) != sorted(lists[0]) or len(found) != 21 for found in lists):
            raise RuntimeError("a listing lost an entry, or has one twice")
        if len({tuple(found) for found in lists}) != 4 or lists[1] != listed(1) or lists[0][0] != "z":
            raise RuntimeError(f"the orders are not those of the seeds: {lists}")

    def run_orders(self, checks):
        modules = specs(self.repo / "test")
        log(f"{len(modules)} specs, {self.orders} orders, {self.jobs} at once")
        matches = [a for m in modules for a in ("--match", f"/{m.removesuffix('Spec')}/")]

        rts = ["+RTS", "-N1", "-RTS"] if self.jobs > 1 else []

        def run(order):
            folder = self.work / str(order)
            folder.mkdir()
            start = time.monotonic()
            done = subprocess.run([self.spec, "--no-color", *matches, *rts], cwd=self.repo, env=self.shuffled(order, folder),
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  text=True, errors="replace")
            shutil.rmtree(folder, ignore_errors=True)
            return done, minutes(time.monotonic() - start)

        def passed(done, took):
            counts = re.findall(r"^(\d+) examples?, (\d+) failures?", done.stdout, re.M)
            if done.returncode != 0 or not counts or counts[-1][0] == "0":
                at = done.stdout.find("\nFailures:")
                said = done.stdout[at:] if at >= 0 else done.stdout[-4000:]
                raise RuntimeError(f"exit status {done.returncode}\n{said}")
            log(f"{counts[-1][0]} examples in {took}")

        with ThreadPoolExecutor(self.jobs) as pool:
            for order, done in enumerate(pool.map(run, range(self.orders))):
                checks.run(f"order {order}", passed, *done)
