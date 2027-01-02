"""coreos-vm: Fedora CoreOS (stable stream), booted from its official openstack qcow2 with Ignition supplied on
a standard config-2 CD-ROM ISO (no QEMU -fw_cfg, no host SSH, no host HTTP). The configuration of the boot is
the Butane example of btcreg (coreos/haskoin-btcreg.bu), merged with the test's own (Zincati masked, plus the
self-contained cells-job.service runner). Nothing is installed by hand.

  1 the example only: the pod runs and the store is healthy at 101 blocks, with no command typed
  2 the script as core, system mode, bchreg: image-based, no package manager, healthy at 101
  3 the script for btcreg, whose files Ignition wrote: unchanged, replaced, or reinstalled; healthy after;
    then --rpc-user works
  4 rpm-ostree status shows no layered package
  5 P2P and API over IPv4 (the bridge of a pod of the machine has no IPv6); podman auto-update --dry-run lists
    both pods' containers
  6 a reboot: both pods are back
  7 --remove for both: the units are gone, the volumes stay
  8 SELinux enforcing throughout, no denial
"""

import json
import subprocess
import urllib.parse
from pathlib import Path

from checks import log, workspace, workspace_flake
from package_bases import coreos_image
from vm import GUEST_BOOT_SH, make_iso, run_vm_job, stage_inputs, unique_run_dir, use_cells_backend

GUEST_RUN_SH = r"""#!/usr/bin/env bash
source /run/job/inputs/lib.sh

RPC_USER=rpctest
ADDRESS=mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
OURS='container_|spc_t|podman|conmon|netavark|aardvark|crun|quadlet|haskoin|bitcoin|valkey'
SAID_FILE="$JOB_STATE/said.log"
touch "$SAID_FILE"

job_diagnostics() {
  podman ps -a || true
  journalctl --no-pager -n 120 -u 'haskoin-*' || true
}

unit_of() { echo "haskoin-$1-$2.service"; }
pod_running() { systemctl is-active --quiet "$(unit_of "$1" pod)"; }

run_script() {
  local flags=$1 out rc=0
  # Run as user core (with sudo), fetching install-pod from the read-only inputs mount via curl file://
  out=$(su - core -c "curl -fsS file:///run/job/inputs/install-pod | bash -s -- --no-prompt --mode system $flags" 2>&1) || rc=$?
  printf '%s\n' "$out"
  printf '%s\n' "$out" >> "$SAID_FILE"
  SCRIPT_OUT=$out
  return "$rc"
}

mine_blocks() {
  local net=$1 blocks=$2 chain
  [ "$net" = btcreg ] && chain=btc || chain=bch
  podman exec "haskoin-${net}-node" "bitcoin-cli-${chain}" \
    -conf="/etc/haskoin/${net}/bitcoin.conf" -datadir=/home/haskoin/.bitcoin \
    generatetoaddress "$blocks" "$ADDRESS" > /dev/null
}

step_example() {
  grep -E '^(VARIANT_ID|VERSION_ID)=' /etc/os-release
  podman --version
  test -e /run/ostree-booted
  until_ok "btcreg: the pod runs, nobody typed anything" 1800 pod_running btcreg
  until_ok "btcreg: node answers" 900 podman healthcheck run haskoin-btcreg-node
  mine_blocks btcreg 101
  wait_store_at btcreg 3004 101 600
}

step_script_bchreg() {
  run_script "--networks bchreg"
  echo "$SCRIPT_OUT" | grep -q "Fedora CoreOS updates itself"
  ! echo "$SCRIPT_OUT" | grep -Eq '\b(dnf|apt|apt-get|rpm-ostree)\b'
  until_ok "bchreg: node answers" 900 podman healthcheck run haskoin-bchreg-node
  mine_blocks bchreg 101
  wait_store_at bchreg 3005 101 600
}

step_script_btcreg() {
  local before after again=0 replaced=0
  before=$(systemctl show -p InvocationID --value "$(unit_of btcreg pod)")
  run_script "--networks btcreg"
  echo "$SCRIPT_OUT" | grep -q "installing them again" && again=1 || true
  echo "$SCRIPT_OUT" | grep -q "btcreg: its files changed: replacing them" && replaced=1 || true
  after=$(systemctl show -p InvocationID --value "$(unit_of btcreg pod)")
  if [ "$again" = 1 ] || [ "$replaced" = 1 ]; then
    [ "$after" != "$before" ] || { echo "script changed files but did not restart pod" >&2; return 1; }
  else
    echo "$SCRIPT_OUT" | grep -q "btcreg: unchanged"
  fi
  if [ "$again" = 1 ]; then
    job_note 'btcreg: the script took Ignition'\''s files through its "another layout" branch'
  elif [ "$replaced" = 1 ]; then
    job_note "btcreg: the script took Ignition's files as its own and replaced them"
  else
    job_note "btcreg: the script took Ignition's files as its own and changed nothing"
  fi
  wait_store_at btcreg 3004 101 900

  run_script "--networks btcreg --rpc-user $RPC_USER"
  until_ok "btcreg: node answers after --rpc-user" 900 podman healthcheck run haskoin-btcreg-node
  local pw res
  pw=$(cat /etc/haskoin-store/btcreg-node-rpc.secret | tr -d '\n')
  if grep -Fq "$pw" "$SAID_FILE"; then
    echo "the password is in the script's output" >&2
    return 1
  fi
  res=$(curl -sf --max-time 20 --user "${RPC_USER}:${pw}" \
    --data-binary '{"method":"getblockcount"}' http://127.0.0.1:18443/)
  echo "$res" | grep -Eq '"result"[[:space:]]*:[[:space:]]*101\b' || { echo "getblockcount: $res" >&2; return 1; }
  wait_store_at btcreg 3004 101 900
}

step_ostree() {
  local out
  out=$(rpm-ostree status)
  echo "$out"
  if echo "$out" | grep -q "LayeredPackages"; then
    echo "rpm-ostree status shows layered packages" >&2
    return 1
  fi
}

step_ports() {
  wait_store_at btcreg 3004 101 900
  timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/18444'
  wait_store_at bchreg 3005 101 900
  timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/18544'
  job_note "IPv4 only: a pod of the machine is on Podman's bridge, which is IPv4 only"
  local out net part
  out=$(podman auto-update --dry-run --format '{{.Unit}} {{.Container}}')
  echo "$out"
  for net in btcreg bchreg; do
    for part in node valkey store; do
      echo "$out" | grep -q "haskoin-${net}-${part}" || { echo "missing haskoin-${net}-${part}" >&2; return 1; }
    done
  done
}

step_after_reboot() {
  until_ok "btcreg: the pod is back" 900 pod_running btcreg
  wait_store_at btcreg 3004 101 900
  until_ok "bchreg: the pod is back" 900 pod_running bchreg
  wait_store_at bchreg 3005 101 900
}

step_remove() {
  run_script "--remove --networks btcreg,bchreg"
  local net part state volumes
  for net in btcreg bchreg; do
    state=$(systemctl show -p LoadState --value "$(unit_of "$net" pod)")
    [ "$state" = "not-found" ] || { echo "$net: unit is $state" >&2; return 1; }
  done
  volumes=$(podman volume ls -q)
  for net in btcreg bchreg; do
    for part in node store; do
      echo "$volumes" | grep -qx "haskoin-${net}-${part}" || { echo "volume haskoin-${net}-${part} deleted" >&2; return 1; }
    done
  done
}

step_selinux() {
  [ "$(getenforce)" = "Enforcing" ]
  local out ours
  out=$(journalctl -b --no-pager -g 'avc: +denied' || true)
  ours=$(echo "$out" | grep -E "denied" | grep -E "$OURS" || true)
  if [ -n "$ours" ]; then
    echo "SELinux denials:" >&2
    echo "$ours" | head -n 10 >&2
    return 1
  fi
}

job_init "coreos-vm: Fedora CoreOS, stable stream"
if [ "$JOB_PHASE" = "1" ]; then
  job_step "1: the example's pod runs, healthy at 101, nothing typed" step_example
  job_step "2: the script, bchreg: image-based, no package manager" step_script_bchreg
  job_step "3: the script on Ignition's files for btcreg; --rpc-user" step_script_btcreg
  job_step "4: no layered package" step_ostree
  job_step "5: ports over IPv4; auto-update lists both pods" step_ports
  job_reboot_to 2
fi
if [ "$JOB_PHASE" = "2" ]; then
  job_step "6: a reboot: both pods back" step_after_reboot
  job_step "7: --remove for both: the volumes stay" step_remove
  job_step "8: SELinux enforcing, no denial" step_selinux
  job_finish
fi
"""


class CoreosVm:
    def __init__(self, repo, cache, keep, cpus, memory):
        self.repo = Path(repo)
        self.cache = Path(cache)
        self.keep = keep
        self.cpus = cpus
        self.memory = memory
        self.run = unique_run_dir(cache, "coreos")
        self.butane_bin = None

    def butane_run(self, text, work, files=None):
        if use_cells_backend():
            import sys
            ws = workspace(self.repo)
            scripts_dir = str(ws / "scripts")
            if scripts_dir not in sys.path:
                sys.path.insert(0, scripts_dir)
            import cells_vm
            return cells_vm.compile_butane_vm(text, files_dir=files, top=ws)
        if not self.butane_bin:
            build = ["nix", "build", "--no-link", "--print-out-paths", "--inputs-from", workspace_flake(self.repo),
                     "nixpkgs#butane"]
            out = subprocess.run(build, check=True, capture_output=True, text=True)
            self.butane_bin = out.stdout.split()[-1] + "/bin/butane"
        cmd = [self.butane_bin, "--strict"] + (["--files-dir", str(files)] if files else [])
        r = subprocess.run(cmd, input=text, capture_output=True, cwd=work)
        if r.returncode != 0 or r.stderr.strip():
            raise RuntimeError(f"butane: {r.stderr.decode()}")
        return r.stdout

    def make_seed_iso(self):
        """Compile Butane (example + cells-job.service) into Ignition JSON inside a standard config-2 ISO."""
        work = self.run / "butane"
        work.mkdir(parents=True, exist_ok=True)
        svc_text = (
            "[Unit]\n"
            "Description=Haskoin self-contained VM test job\n"
            "After=network-online.target\n"
            "Wants=network-online.target\n"
            "[Service]\n"
            "Type=oneshot\n"
            "ExecStart=/usr/bin/env bash /usr/local/libexec/cells-job-boot\n"
            "StandardOutput=journal+console\n"
            "StandardError=journal+console\n"
            "TimeoutStartSec=0\n"
            "[Install]\n"
            "WantedBy=multi-user.target\n"
        )
        if use_cells_backend():
            import sys
            ws = workspace(self.repo)
            scripts_dir = str(ws / "scripts")
            if scripts_dir not in sys.path:
                sys.path.insert(0, scripts_dir)
            import cells_vm
            art = cells_vm.ensure_pod_artifacts(ws)
            ign_obj = json.loads((art / "example.ign").read_text())
            ign_obj.setdefault("storage", {}).setdefault("files", []).append({
                "path": "/usr/local/libexec/cells-job-boot",
                "mode": 0o755,
                "contents": {"source": "data:," + urllib.parse.quote(GUEST_BOOT_SH, safe="")},
            })
            units = ign_obj.setdefault("systemd", {}).setdefault("units", [])
            units.append({"name": "zincati.service", "enabled": False, "mask": True})
            units.append({"name": "cells-job.service", "enabled": True, "contents": svc_text})
            ign = json.dumps(ign_obj).encode()
        else:
            example = self.repo / "coreos" / "haskoin-btcreg.bu"
            (work / "example.ign").write_bytes(self.butane_run(example.read_bytes(), work))
            boot_indented = "\n".join("          " + line for line in GUEST_BOOT_SH.splitlines())
            svc_indented = "\n".join("        " + line for line in svc_text.splitlines())
            test_bu = (
                "variant: fcos\n"
                "version: 1.6.0\n"
                "ignition:\n"
                "  config:\n"
                "    merge:\n"
                "      - local: example.ign\n"
                "storage:\n"
                "  files:\n"
                "    - path: /usr/local/libexec/cells-job-boot\n"
                "      mode: 0755\n"
                "      contents:\n"
                "        inline: |\n"
                f"{boot_indented}\n"
                "systemd:\n"
                "  units:\n"
                "    - name: zincati.service\n"
                "      enabled: false\n"
                "      mask: true\n"
                "    - name: cells-job.service\n"
                "      enabled: true\n"
                "      contents: |\n"
                f"{svc_indented}\n"
            )
            ign = self.butane_run(test_bu.encode(), work, files=work)
        seed = self.run / "config-2"
        (seed / "openstack" / "latest").mkdir(parents=True, exist_ok=True)
        (seed / "openstack" / "latest" / "user_data").write_bytes(ign)
        return make_iso(seed, self.run / "seed.iso", "config-2")

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        image, version = coreos_image(self.cache)
        log(f"  Fedora CoreOS {version} (openstack qcow2)")
        seed_iso = self.make_seed_iso()
        inputs_iso = stage_inputs(self.run, GUEST_RUN_SH, {"install-pod": self.repo / "scripts" / "install-pod"})
        return run_vm_job(image, self.run, self.cpus, self.memory, disk_size="60G",
                          seed_iso=seed_iso, inputs_iso=inputs_iso, keep=self.keep, name="coreos")
