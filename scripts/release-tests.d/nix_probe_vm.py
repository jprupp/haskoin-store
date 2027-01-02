"""nix-probe-vm: does the machine's Nix, as Fedora ships it, run our services with SELinux enforcing and no rule of
ours? Self-contained cloud-init VM job (no host SSH).
"""

from pathlib import Path

from nix_recipe import BITCOIN_CLI, PORT, STEP2, STEP3, STEP3_COMMAND, STEP4, STEP5, STEP6, STEP7, STEP8, STEP10, UNITS
from vm import DISTROS, fetch_image, make_cloud_init_seed, run_vm_job, stage_inputs, unique_run_dir

GUEST_RUN_SH = r"""#!/usr/bin/env bash
source /run/job/inputs/lib.sh

job_diagnostics() {
  systemctl status --no-pager 'haskoin*' nix-daemon || true
  journalctl --no-pager -n 100 -u 'haskoin*' || true
  journalctl --no-pager -n 40 -u nix-daemon || true
  ls -ldZ /nix /nix/store /nix/var /nix/var/nix /nix/var/nix/daemon-socket /nix/var/nix/profiles \
    /nix/var/nix/profiles/haskoin-* 2>&1 || true
  ausearch -m avc -ts boot 2>&1 || true
}

step_enforcing() {
  grep -E '^(NAME|VERSION_ID)=' /etc/os-release
  command -v ausearch
  [ "$(getenforce)" = "Enforcing" ]
  local local_rules
  local_rules=$(command -v semanage > /dev/null && semanage fcontext -l -C || true)
  [ -z "$local_rules" ] || { echo "local fcontext rules exist: $local_rules" >&2; return 1; }
}

step_install_nix() {
  dnf install -y nix nix-daemon git jq
  systemctl enable --now nix-daemon
  nix --version
  systemctl is-active nix-daemon
}

step_step2() {
  __STEP2__
}

step_build() {
  __STEP3__
  ls -l /nix/var/nix/profiles/haskoin-*
}

step_recipe() {
  __RECIPE__
}

step_start() {
  __STEP8__
}

step_mine() {
  until_ok "the node answers" 300 sudo -u haskoin-store __BITCOIN_CLI__ \
    -datadir=/var/lib/haskoin-store/btcreg/.bitcoin getblockchaininfo
  __STEP10__
  until_ok "/health says ok at height 101" 300 bash -c '
    h=$(curl -s --max-time 10 "http://127.0.0.1:__PORT__/health" 2>/dev/null \
      | jq -er "select(.ok == true) | (.checks[] | select(.type == \"blocks\") | .data.blocks)" 2>/dev/null || true)
    [ "$h" = "101" ]
  '
}

step_avc() {
  local out
  out=$(ausearch -m avc -ts boot 2>&1 || true)
  echo "$out"
  if echo "$out" | grep -q "denied"; then
    return 1
  fi
}

job_init "nix-probe: Fedora"
job_step "SELinux enforcing, no local rule of ours" step_enforcing
job_step "1. dnf install nix nix-daemon; systemctl enable --now nix-daemon" step_install_nix
job_step "2. flakes and the binary cache" step_step2
job_step "3. as root: nix build --profile: the store, bitcoind, Valkey" step_build
job_step "4. the user, bitcoin.conf, Valkey's settings, the three units" step_recipe
job_step "4. start the three services, now and at every boot" step_start
job_step "5. 101 blocks: /health ok at height 101" step_mine
job_step "6. ausearch -m avc: no denial" step_avc
job_finish
"""


class NixProbeVm:
    def __init__(self, repo, cache, keep, cpus, memory, ref):
        self.distro = DISTROS["fedora"]
        self.repo = Path(repo)
        self.cache = Path(cache)
        self.keep = keep
        self.cpus = cpus
        self.memory = memory
        self.ref = ref
        self.run = unique_run_dir(cache, "nix-probe")

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        image = fetch_image(self.distro, self.cache)
        seed_iso = make_cloud_init_seed(self.distro, self.run)
        step3 = "\n".join(STEP3_COMMAND.format(profile=p, package=pkg, ref=self.ref) for p, pkg, _ in STEP3)
        recipe = "\n".join([STEP4, STEP5, STEP6, STEP7])
        script = (GUEST_RUN_SH
                  .replace("__STEP2__", STEP2)
                  .replace("__STEP3__", step3)
                  .replace("__RECIPE__", recipe)
                  .replace("__STEP8__", STEP8)
                  .replace("__STEP10__", STEP10)
                  .replace("__BITCOIN_CLI__", BITCOIN_CLI)
                  .replace("__PORT__", str(PORT)))
        inputs_iso = stage_inputs(self.run, script)
        return run_vm_job(image, self.run, self.cpus, self.memory, disk_size="80G",
                          seed_iso=seed_iso, inputs_iso=inputs_iso, keep=self.keep, name="nix-probe")
