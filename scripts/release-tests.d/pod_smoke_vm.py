"""pod-smoke: tiny integration smoke test validating that the Nix-built OCI pod starts and serves
/health OK on btcreg across supported Podman operating systems (ubuntu, fedora, debian).
"""

import subprocess
from pathlib import Path

from checks import workspace, workspace_flake
from package_bases import distro_of
from vm import DISTROS, ensure_distro_image, make_cloud_init_seed, run_vm_job, stage_inputs, unique_run_dir, use_cells_backend

NET = "btcreg"
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"

GUEST_RUN_SH = r"""#!/usr/bin/env bash
source /run/job/inputs/lib.sh

MODE="__MODE__"
DISTRO="__DISTRO__"
NET="btcreg"
ADDRESS="mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"

job_diagnostics() {
  if [ "$MODE" = "system" ]; then
    podman ps -a || true
    systemctl status --no-pager "haskoin-${NET}*" || true
    journalctl --no-pager -n 100 -u "haskoin-${NET}*" || true
  else
    as_tester "podman ps -a" || true
    as_tester "systemctl --user status --no-pager 'haskoin-${NET}*'" || true
    as_tester "journalctl --user --no-pager -n 100 -u 'haskoin-${NET}*'" || true
  fi
}

run_user() {
  if [ "$MODE" = "system" ]; then
    bash -lc "$1"
  else
    as_tester "$1"
  fi
}

sctl() {
  if [ "$MODE" = "system" ]; then
    systemctl "$@"
  else
    as_tester "systemctl --user $*"
  fi
}

step_setup() {
  podman --version
  if [ "$MODE" != "system" ]; then
    loginctl enable-linger tester
    local uid
    uid=$(id -u tester)
    until_ok "tester user systemd bus ready" 60 test -S "/run/user/$uid/bus"
  fi
}

step_load_and_start() {
  local image app="" podfile
  image=$(run_user "podman load -q -i /run/job/inputs/image.tar" | awk '{print $NF}')
  echo "  loaded: $image"
  run_user "podman tag '$image' ghcr.io/jprupp/haskoin-store:3"
  run_user "tar -xzf /run/job/inputs/haskoin-store-quadlet-${NET}.tar.gz"
  if [ "$MODE" = "system" ]; then
    podfile="haskoin-store-quadlet-${NET}/haskoin-${NET}.pod"
    sed -i -e '/^# The machine.s IPv4 and IPv6/,/^Network=pasta/d' \
      -e "s/^\\[Pod\\]\$/&\n# On Podman's bridge network: written by install-pod for the whole machine./" \
      "$podfile"
  fi
  if run_user "podman quadlet install --help | grep -q -- --application"; then
    app="--application haskoin-${NET} "
  fi
  run_user "podman quadlet install ${app}haskoin-store-quadlet-${NET}"
  sctl daemon-reload
  sctl start "haskoin-${NET}-pod.service"
  local part
  for part in node valkey store; do
    until_ok "haskoin-${NET}-${part} active" 120 sctl is-active --quiet "haskoin-${NET}-${part}.service"
  done
}

step_healthy() {
  until_ok "bitcoind rpc answers" 120 run_user \
    "podman exec haskoin-${NET}-node bitcoin-cli-btc -conf=/etc/haskoin/${NET}/bitcoin.conf -datadir=/home/haskoin/.bitcoin getblockcount"
  run_user "podman exec haskoin-${NET}-node bitcoin-cli-btc \
    -conf=/etc/haskoin/${NET}/bitcoin.conf -datadir=/home/haskoin/.bitcoin \
    generatetoaddress 101 ${ADDRESS} > /dev/null"
  until_ok "/health ok at height 101" 180 bash -c '
    h=$(curl -fsS --max-time 10 "http://127.0.0.1:3004/health" 2>/dev/null \
      | jq -er "select(.ok == true) | (.checks[] | select(.type == \"blocks\") | .data.blocks)" 2>/dev/null || true)
    [ "$h" = "101" ]
  '
  local best
  best=$(curl -fsS --max-time 10 "http://127.0.0.1:3004/block/best" | jq -er '.height')
  [ "$best" = "101" ] || { echo "unexpected /block/best height: $best" >&2; return 1; }
  echo "  /health ok and /block/best == 101"
}

step_selinux() {
  [ "$(getenforce)" = "Enforcing" ]
  local out
  out=$(ausearch -m avc -ts boot 2>&1 || true)
  if echo "$out" | grep -q "denied"; then
    echo "$out" >&2
    return 1
  fi
}

job_init "pod-smoke ${DISTRO} (${MODE})"
job_step "podman ready" step_setup
job_step "load OCI image and start btcreg pod" step_load_and_start
job_step "mine 101 blocks and verify /health ok" step_healthy
if [ "$DISTRO" = "fedora" ]; then
  job_step "SELinux enforcing, no denial" step_selinux
fi
job_finish
"""


class PodSmokeVm:
    def __init__(self, distro, repo, cache, keep, cpus, memory):
        self.name = distro
        self.distro = distro_of("forky") if distro == "debian" else DISTROS[distro]
        self.mode = "user" if distro == "ubuntu" else "system"
        self.repo = Path(repo)
        self.cache = Path(cache)
        self.keep = keep
        self.cpus = cpus
        self.memory = memory
        self.run = unique_run_dir(cache, f"pod-smoke-{distro}")

    def build_artifacts(self):
        if use_cells_backend():
            import sys
            ws = workspace(self.repo)
            scripts_dir = str(ws / "scripts")
            if scripts_dir not in sys.path:
                sys.path.insert(0, scripts_dir)
            import cells_vm
            art = cells_vm.ensure_pod_artifacts(ws)
            return {
                "image.tar": art / "image.tar",
                f"haskoin-store-quadlet-{NET}.tar.gz": art / f"haskoin-store-quadlet-{NET}.tar.gz",
            }
        out = self.run / "built"
        out.mkdir(parents=True, exist_ok=True)
        flake = workspace_flake(self.repo)
        img_script = subprocess.check_output(
            ["nix", "build", "--no-link", "--print-out-paths", f"{flake}#image"], text=True
        ).strip()
        with open(out / "image.tar", "wb") as f:
            subprocess.run([img_script], stdout=f, check=True)
        tarballs = Path(subprocess.check_output(
            ["nix", "build", "--no-link", "--print-out-paths", f"{flake}#quadlet-tarballs"], text=True
        ).strip())
        return {
            "image.tar": out / "image.tar",
            f"haskoin-store-quadlet-{NET}.tar.gz": tarballs / f"haskoin-store-quadlet-{NET}.tar.gz",
        }

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        extra = self.build_artifacts()
        if use_cells_backend() and self.name in ("fedora", "ubuntu", "debian"):
            import sys
            ws = workspace(self.repo)
            scripts_dir = str(ws / "scripts")
            if scripts_dir not in sys.path:
                sys.path.insert(0, scripts_dir)
            import cells_vm
            image = f"cache:{cells_vm.ensure_test_vm(self.name, top=ws)}"
            seed_iso = None
        else:
            image = ensure_distro_image(self.distro, self.cache)
            seed_iso = make_cloud_init_seed(self.distro, self.run)
        script = (GUEST_RUN_SH
                  .replace("__MODE__", self.mode)
                  .replace("__DISTRO__", self.name))
        inputs_iso = stage_inputs(self.run, script, extra)
        return run_vm_job(image, self.run, self.cpus, self.memory, disk_size="80G",
                          seed_iso=seed_iso, inputs_iso=inputs_iso, timeout=900,
                          keep=self.keep, name=f"pod-smoke-{self.name}", network="none")
