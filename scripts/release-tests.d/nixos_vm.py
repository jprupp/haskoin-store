"""nixos-native: the NixOS module of the flake, the services of the machine
(nixosModules.default), in a plain bootable NixOS 26.11 qcow2 disk image built
from nix/store/nixos-native-test.nix. No nixos-test-driver: QEMU boots the
overlay disk directly and the embedded cells-job.service runs all assertions
across a real reboot and powers off.
"""

import subprocess
import sys
from pathlib import Path

from checks import log, workspace, workspace_flake
from vm import run_vm_job, unique_run_dir, use_cells_backend


class NixosVm:
    def __init__(self, name, repo, cache, keep, max_jobs):
        self.name = name
        self.repo = Path(repo)
        self.keep = keep
        self.max_jobs = max_jobs
        self.run = unique_run_dir(cache, name)

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        if use_cells_backend():
            ws = workspace(self.repo)
            scripts_dir = str(ws / "scripts")
            if scripts_dir not in sys.path:
                sys.path.insert(0, scripts_dir)
            import cells_vm
            image = cells_vm.build_nixos_image_vm(self.name, self.run / "nixos-img", top=ws)
        else:
            out = subprocess.run(
                ["nix", "build", "--max-jobs", str(self.max_jobs), "--cores", "4",
                 "--no-link", "--print-out-paths", f"{workspace_flake(self.repo)}#{self.name}-image"],
                check=True, capture_output=True, text=True,
            ).stdout.strip().splitlines()[-1]
            image = Path(out) / "nixos.qcow2"
        log(f"  NixOS image: {image}")
        return run_vm_job(image, self.run, cpus=4, memory=4, disk_size="16G", keep=self.keep, name=self.name,
                          cache_image=False, network="none")
