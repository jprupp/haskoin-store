"""microos-vm: openSUSE MicroOS booted with Combustion on a standard COMBUSTION CD-ROM ISO (no QEMU -fw_cfg,
no host SSH, no host HTTP). The configuration of the first boot is microos/haskoin-btcreg.combustion, with the
test's own setup before it (user tester with sudo, transactional-update/rebootmgr masked, and the self-contained
cells-job.service runner).

  1 the Combustion script only: the pod runs and the store is healthy at 101 blocks, with no command typed
  2 scripts/install-pod as tester, defaults (system mode, Quadlet path), btcreg: installs no package, takes
    Combustion's files as its own, says MicroOS updates itself, healthy after, idempotent on second run
  3 a reboot: the pod is back
  4 --remove: the units and Quadlet files are gone, the volumes stay
  5 SELinux enforcing throughout; every denial found is printed, and one of ours fails the run
"""

from pathlib import Path

from vm import DISTROS, GUEST_BOOT_SH, ensure_distro_image, make_iso, run_vm_job, stage_inputs, unique_run_dir

FIRST_BOOT = """#!/bin/bash
# combustion: network
set -eu
# the test's own: whether the image had Podman, user tester with sudo, no updates under test, and test service
if command -v podman > /dev/null; then echo yes; else echo no; fi > /etc/release-tests-podman
command -v sudo > /dev/null || zypper --non-interactive install sudo
useradd -m -s /bin/bash tester
mkdir -p /etc/tmpfiles.d /etc/sudoers.d
echo 'd /home/tester 0700 tester tester -' > /etc/tmpfiles.d/release-tests-home.conf
echo 'tester ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/tester
chmod 440 /etc/sudoers.d/tester
cat > /etc/cells-job-boot <<'HASKOIN_BOOT'
{boot_sh}
HASKOIN_BOOT
chmod 755 /etc/cells-job-boot
cat > /etc/systemd/system/cells-job.service <<'HASKOIN_SVC'
[Unit]
Description=Haskoin self-contained VM test job
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash /etc/cells-job-boot
StandardOutput=journal+console
StandardError=journal+console
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
HASKOIN_SVC
systemctl enable cells-job.service
systemctl mask transactional-update.timer rebootmgr.service
"""

GUEST_RUN_SH = r"""#!/usr/bin/env bash
source /run/job/inputs/lib.sh

NET=btcreg
ADDRESS=mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
OURS='container_|spc_t|podman|conmon|netavark|aardvark|crun|quadlet|haskoin|bitcoin|valkey'

job_diagnostics() {
  podman ps -a || true
  journalctl --no-pager -n 120 -u 'haskoin-*' || true
}

pod_running() { systemctl is-active --quiet "haskoin-${NET}-pod.service"; }

run_script() {
  local flags=$1 out
  out=$(curl -fsS file:///run/job/inputs/install-pod | bash -s -- --no-prompt $flags 2>&1) || {
    printf '%s\n' "$out"
    return 1
  }
  printf '%s\n' "$out"
  SCRIPT_OUT=$out
}

sys_state() {
  findmnt -no SOURCE /
  rpm -qa | sort | sha256sum
}

step_combustion() {
  grep -E '^(ID|VERSION_ID)=' /etc/os-release
  ! touch /usr/release-tests 2> /dev/null
  job_note "the image had Podman before the script: $(cat /etc/release-tests-podman)"
  podman --version
  until_ok "${NET}: the pod runs, nobody typed anything" 1800 pod_running
  until_ok "${NET}: node answers" 900 podman healthcheck run "haskoin-${NET}-node"
  podman exec "haskoin-${NET}-node" bitcoin-cli-btc \
    -conf="/etc/haskoin/${NET}/bitcoin.conf" -datadir=/home/haskoin/.bitcoin \
    generatetoaddress 101 "$ADDRESS" > /dev/null
  wait_store_at "$NET" 3004 101 600
}

step_installer() {
  local before pod after again=0 replaced=0
  before=$(sys_state)
  pod=$(systemctl show -p InvocationID --value "haskoin-${NET}-pod.service")
  run_script "--networks $NET"
  echo "$SCRIPT_OUT" | grep -q "openSUSE MicroOS updates itself"
  echo "$SCRIPT_OUT" | grep -q "installing them again" && again=1 || true
  echo "$SCRIPT_OUT" | grep -q "${NET}: its files changed: replacing them" && replaced=1 || true
  if [ "$again" = 0 ] && [ "$replaced" = 0 ]; then
    echo "$SCRIPT_OUT" | grep -q "${NET}: unchanged"
  fi
  if [ "$again" = 1 ]; then
    job_note "${NET}: the script took Combustion's files through its \"another layout\" branch"
  elif [ "$replaced" = 1 ]; then
    job_note "${NET}: the script took Combustion's files as its own and replaced them"
  else
    job_note "${NET}: the script took Combustion's files as its own and changed nothing"
  fi
  [ "$(sys_state)" = "$before" ] || { echo "the script changed the snapshot or packages" >&2; return 1; }
  ! echo "$SCRIPT_OUT" | grep -Eq '\b(zypper|dnf|apt-get)\b'
  if [ "$again" = 1 ] || [ "$replaced" = 1 ]; then
    after=$(systemctl show -p InvocationID --value "haskoin-${NET}-pod.service")
    [ "$after" != "$pod" ] || { echo "script changed files but did not restart pod" >&2; return 1; }
  fi
  wait_store_at "$NET" 3004 101 900
  run_script "--networks $NET"
  echo "$SCRIPT_OUT" | grep -q "${NET}: unchanged"
}

step_after_reboot() {
  until_ok "${NET}: the pod is back" 900 pod_running
  wait_store_at "$NET" 3004 101 900
}

step_remove() {
  run_script "--remove --networks $NET"
  local state left running volumes part
  state=$(systemctl show -p LoadState --value "haskoin-${NET}-pod.service")
  [ "$state" = "not-found" ] || { echo "pod unit is $state" >&2; return 1; }
  left=$(podman quadlet list --format '{{.Path}}' | grep / || true)
  [ -z "$left" ] || { echo "Quadlet files left: $left" >&2; return 1; }
  running=$(podman ps -q)
  [ -z "$running" ] || { echo "containers still run: $running" >&2; return 1; }
  volumes=$(podman volume ls -q)
  for part in node store; do
    echo "$volumes" | grep -qx "haskoin-${NET}-${part}" || { echo "volume haskoin-${NET}-${part} deleted" >&2; return 1; }
  done
}

step_selinux() {
  [ "$(cat /sys/fs/selinux/enforce)" = "1" ]
  local out count ours
  out=$(journalctl --no-pager -g 'avc: +denied' || true)
  count=$(echo "$out" | grep -c "denied" || true)
  echo "$out" | grep "denied" | head -n 20 | sed 's/^/  denial: /' || true
  ours=$(echo "$out" | grep "denied" | grep -E "$OURS" || true)
  if [ -n "$ours" ]; then
    echo "SELinux denials of ours:" >&2
    echo "$ours" | head -n 10 >&2
    return 1
  fi
  job_note "SELinux enforcing; ${count} denial(s) in the journal, none of ours"
}

job_init "microos-vm: openSUSE MicroOS"
if [ "$JOB_PHASE" = "1" ]; then
  job_step "1: the script's pod runs, healthy at 101, nothing typed" step_combustion
  job_step "2: the installer takes over: system mode, Quadlet path, nothing installed" step_installer
  job_reboot_to 2
fi
if [ "$JOB_PHASE" = "2" ]; then
  job_step "3: a reboot: the pod is back" step_after_reboot
  job_step "4: --remove: the volumes stay" step_remove
  job_step "5: SELinux enforcing, no denial of ours" step_selinux
  job_finish
fi
"""


class MicroosVm:
    def __init__(self, repo, cache, keep, cpus, memory):
        self.repo = Path(repo)
        self.cache = Path(cache)
        self.keep = keep
        self.cpus = cpus
        self.memory = memory
        self.run = unique_run_dir(cache, "microos")

    def make_seed_iso(self):
        example = (self.repo / "microos" / "haskoin-btcreg.combustion").read_text()
        *head, rest = example.split("\n", 2)
        if head != ["#!/bin/bash", "# combustion: network"]:
            raise RuntimeError(f"the example's first lines are not the script's header: {head}")
        seed = self.run / "combustion-iso"
        script = seed / "combustion" / "script"
        script.parent.mkdir(parents=True, exist_ok=True)
        script.write_text(FIRST_BOOT.format(boot_sh=GUEST_BOOT_SH.rstrip("\n")) + rest)
        script.chmod(0o755)
        return make_iso(seed, self.run / "seed.iso", "COMBUSTION")

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        image = ensure_distro_image(DISTROS["microos"], self.cache)
        seed_iso = self.make_seed_iso()
        inputs_iso = stage_inputs(self.run, GUEST_RUN_SH, {"install-pod": self.repo / "scripts" / "install-pod"})
        return run_vm_job(image, self.run, self.cpus, self.memory, disk_size="60G",
                          seed_iso=seed_iso, inputs_iso=inputs_iso, keep=self.keep, name="microos")
