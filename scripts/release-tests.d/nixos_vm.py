"""nixos-native and nixos-pod: the two NixOS modules of the flake, the
services of the machine (nixosModules.default) and the pod
(nixosModules.pod), each in a virtual machine of NixOS 26.11 that NixOS's
test framework makes from this machine's Nix (NAME.nix, whose header says
what it proves; NAME.py is its script).

The framework builds the machine, its three specialisations and their images
with the machine's Nix, from the checkout as it is (the files that git
tracks), then its driver starts QEMU and runs the script. The driver runs
here, not in a build of Nix: a build would keep the machine's disk in the
daemon's folder of builds, often /tmp, which is memory, and would need the
daemon's feature kvm. The driver keeps the machine's disk and sockets in
XDG_RUNTIME_DIR if it is set, else TMPDIR: on a desktop the first is
/run/user/UID, memory too, where a disk of gigabytes fills the folder and
the machine's writes fail. Both are set to a folder of the cache with a
short name, since the path of a Unix socket may have 107 characters at
most and the driver adds about 45; it is deleted unless --keep.
"""

import os
import shutil
import subprocess
import tempfile
import time

from checks import Checks, log

EXPR = "(import ./scripts/release-tests.d/{}.nix {{ flake = builtins.getFlake (toString ./.); }}).driver"

TITLES = {
    "nixos-native": ("the NixOS module, in NixOS 26.11",
                     "run: the services, a reboot, a Redis elsewhere, the store alone, the lines removed"),
    "nixos-pod": ("the NixOS module of the pod, in NixOS 26.11",
                  "run: the module's pod, a reboot, a new store, the lines removed"),
}


class NixosVm:
    def __init__(self, name, repo, cache, keep, max_jobs):
        self.name = name
        self.repo = repo
        self.keep = keep
        self.max_jobs = max_jobs
        self.run = cache / "runs" / f"{name}-{time.strftime('%Y%m%d-%H%M%S')}"
        self.checks = Checks(f"{name}: {TITLES[name][0]}")

    def main(self):
        c = self.checks
        self.run.mkdir(parents=True)
        try:
            c.run("build: the machine, its specialisations and the driver", self.build)
            c.run(TITLES[self.name][1], self.drive)
        finally:
            if self.keep:
                log(f"kept: {self.run}")
            else:
                shutil.rmtree(self.run, ignore_errors=True)
        log(c.summary())
        return 1 if c.failed else 0

    def build(self):
        subprocess.run(
            ["nix", "build", "--impure", "--max-jobs", str(self.max_jobs), "--cores", "8",
             "--out-link", str(self.run / "driver"), "--expr", EXPR.format(self.name)],
            cwd=self.repo, check=True)

    def drive(self):
        tmp = tempfile.mkdtemp(prefix="n", dir=self.run.parent.parent)
        try:
            subprocess.run([str(self.run / "driver/bin/nixos-test-driver")], cwd=tmp,
                           env={**os.environ, "TMPDIR": tmp, "XDG_RUNTIME_DIR": tmp}, check=True)
        finally:
            if self.keep:
                log(f"kept the machine's folder: {tmp}")
            else:
                shutil.rmtree(tmp, ignore_errors=True)
