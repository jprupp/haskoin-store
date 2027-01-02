"""pod-vm and pod-valkey-vm: the Podman pod of docs/installing.md and docs/pod.md, in a fresh self-contained VM
(cloud-init cidata seed.iso + read-only inputs.iso + uniform run_vm_job; no host SSH, no host HTTP).

pod-vm ubuntu: for one user (rootless) on Ubuntu 26.04.
pod-vm fedora: for the machine (rootful) on Fedora 45, SELinux enforcing.
pod-valkey-vm: two rootless stores of btcreg sharing the machine's Valkey on Ubuntu 26.04.
"""

import subprocess
from pathlib import Path

from checks import workspace, workspace_flake
from vm import DISTROS, Distro, ensure_distro_image, make_cloud_init_seed, run_vm_job, stage_inputs, unique_run_dir, use_cells_backend

NETS = ("btcreg", "bchreg")
PORTS = {"btcreg": (18444, 3004, "btc"), "bchreg": (18544, 3005, "bch")}
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"

PACKAGES = {
    "fedora": "dnf install -y podman passt curl",
    "ubuntu": "apt-get update && apt-get install -y podman passt uidmap curl",
}

GUEST_RUN_SH = r"""#!/usr/bin/env bash
source /run/job/inputs/lib.sh

MODE="__MODE__"
DISTRO="__DISTRO__"
PKG_CMD="__PKG_CMD__"
ADDRESS="mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"

job_diagnostics() {
  journalctl --no-pager -n 150 || true
}

run_user() {
  if [ "$MODE" = "system" ]; then
    bash -lc "$1"
  else
    as_tester "$1"
  fi
}

pod() { run_user "podman $*"; }
sctl() {
  if [ "$MODE" = "system" ]; then
    systemctl "$@"
  else
    as_tester "systemctl --user $*"
  fi
}

port_p2p() { [ "$1" = btcreg ] && echo 18444 || echo 18544; }
port_api() { [ "$1" = btcreg ] && echo 3004 || echo 3005; }
chain_of() { [ "$1" = btcreg ] && echo btc || echo bch; }

install_app() {
  local folder=$1 name=$2 app=""
  if run_user "podman quadlet install --help | grep -q -- --application"; then
    app="--application $name "
  fi
  run_user "podman quadlet install ${app}${folder}"
}

drop_in() {
  local rel=$1 text=$2 base
  if [ "$MODE" = "system" ]; then
    base=/etc/containers/systemd
    mkdir -p "$base/$(dirname "$rel")"
    printf '%s' "$text" > "$base/$rel"
  else
    base=/home/tester/.config/containers/systemd
    run_user "mkdir -p '$base/$(dirname "$rel")'"
    printf '%s' "$text" | run_user "tee '$base/$rel' > /dev/null"
  fi
}

mine_blocks() {
  local net=$1 blocks=$2 chain
  chain=$(chain_of "$net")
  run_user "podman exec haskoin-${net}-node bitcoin-cli-${chain} \
    -conf=/etc/haskoin/${net}/bitcoin.conf -datadir=/home/haskoin/.bitcoin \
    generatetoaddress $blocks $ADDRESS > /dev/null"
}

step_setup() {
  if ! command -v podman > /dev/null 2>&1 || ! command -v curl > /dev/null 2>&1; then
    bash -c "$PKG_CMD"
  fi
  podman --version
  if [ "$MODE" != "system" ]; then
    loginctl enable-linger tester
    local uid
    uid=$(id -u tester)
    until_ok "tester user systemd bus ready" 60 test -S "/run/user/$uid/bus"
  fi
}

step_load() {
  local image
  image=$(run_user "podman load -q -i /run/job/inputs/image.tar" | awk '{print $NF}')
  echo "  loaded: $image"
  run_user "podman tag '$image' ghcr.io/jprupp/haskoin-store:3"
}

step_install() {
  local net podfile p2p api part
  for net in btcreg bchreg; do
    run_user "tar -xzf /run/job/inputs/haskoin-store-quadlet-${net}.tar.gz"
    if [ "$MODE" = "system" ]; then
      podfile="haskoin-store-quadlet-${net}/haskoin-${net}.pod"
      sed -i -e '/^# The machine.s IPv4 and IPv6/,/^Network=pasta/d' \
        -e "s/^\\[Pod\\]\$/&\n# On Podman's bridge network: written by install-pod for the whole machine./" \
        "$podfile"
      ! grep -q pasta "$podfile"
    fi
    install_app "haskoin-store-quadlet-${net}" "haskoin-${net}"
  done
  for net in btcreg bchreg; do
    p2p=$(port_p2p "$net")
    api=$(port_api "$net")
    if [ "$MODE" != "system" ]; then
      drop_in "haskoin-${net}.pod.d/ipv6.conf" \
        "[Pod]"$'\n'"PublishPort=[::1]:${p2p}:${p2p}"$'\n'"PublishPort=[::1]:${api}:3000"$'\n'
    fi
    for part in node valkey store; do
      drop_in "haskoin-${net}-${part}.container.d/local.conf" \
        "[Container]"$'\n'"AutoUpdate=local"$'\n'
    done
  done
  sctl daemon-reload
  for net in btcreg bchreg; do
    sctl start "haskoin-${net}-pod"
  done
}

step_healthy() {
  local net p2p api
  for net in btcreg bchreg; do
    p2p=$(port_p2p "$net")
    api=$(port_api "$net")
    until_ok "${net}: node answers" 600 run_user "podman healthcheck run haskoin-${net}-node"
    mine_blocks "$net" 101
    wait_store_at "$net" "$api" 101 600 127.0.0.1
    timeout 5 bash -c "exec 3<>/dev/tcp/127.0.0.1/${p2p}"
    if [ "$MODE" != "system" ]; then
      wait_store_at "$net" "$api" 101 60 "[::1]"
      timeout 5 bash -c "exec 3<>/dev/tcp/::1/${p2p}"
    fi
  done
}

step_after_reboot() {
  # cells-job.service runs as root with nobody logged in; lingering must have started both pods.
  wait_store_at btcreg 3004 101 600 127.0.0.1
  wait_store_at bchreg 3005 101 600 127.0.0.1
}

step_updates() {
  local before second
  before=$(run_user "podman container inspect -f '{{.Image}}' haskoin-btcreg-store")
  run_user "mkdir -p second && printf 'FROM ghcr.io/jprupp/haskoin-store:3\nLABEL release-test=second\n' > second/Containerfile"
  run_user "podman build -q -t ghcr.io/jprupp/haskoin-store:3 second"
  run_user "podman auto-update"
  wait_store_at btcreg 3004 101 600 127.0.0.1
  wait_store_at bchreg 3005 101 600 127.0.0.1
  second=$(run_user "podman container inspect -f '{{.Image}}' haskoin-btcreg-store")
  [ "$second" != "$before" ] || { echo "auto-update kept the first image" >&2; return 1; }
}

step_remove() {
  local net left volumes part
  for net in btcreg bchreg; do
    sctl stop "haskoin-${net}-pod"
    if run_user "podman quadlet rm --help | grep -q -- --recursive"; then
      run_user "podman quadlet rm --recursive haskoin-${net}"
    else
      run_user "podman quadlet rm --force haskoin-${net}.pod haskoin-${net}-node.container \
        haskoin-${net}-valkey.container haskoin-${net}-store.container \
        haskoin-${net}-node.volume haskoin-${net}-store.volume haskoin-${net}-sockets.volume"
    fi
  done
  sctl daemon-reload
  left=$(run_user "podman quadlet list --format '{{.Path}}'" | grep / || true)
  [ -z "$left" ] || { echo "Quadlet files left: $left" >&2; return 1; }
  volumes=$(run_user "podman volume ls -q")
  for net in btcreg bchreg; do
    for part in node store; do
      echo "$volumes" | grep -qx "haskoin-${net}-${part}" \
        || { echo "volume haskoin-${net}-${part} deleted" >&2; return 1; }
    done
  done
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

step_valkey() {
  apt-get install -y valkey-server
  as_tester "openssl rand -hex 32 > valkey.secret && chmod 600 valkey.secret"
  local pw
  pw=$(cat /home/tester/valkey.secret)
  printf 'bind 0.0.0.0\nrequirepass %s\nmaxmemory 2gb\nmaxmemory-policy volatile-lru\nsave ""\nappendonly no\n' \
    "$pw" >> /etc/valkey/valkey.conf
  systemctl restart valkey-server
}

step_fleet() {
  as_tester 'tar -xzf /run/job/inputs/haskoin-store-quadlet-btcreg.tar.gz && cd haskoin-store-quadlet-btcreg &&
    rm haskoin-btcreg-valkey.container && mkdir ../b &&
    for f in *; do
      perl -pe "s/haskoin-btcreg/haskoin-btcregb/g; s/^(PublishPort=127\\.0\\.0\\.1:)(\\d+)/\$1.(\$2+10000)/e" \
        "$f" > "../b/${f/haskoin-btcreg/haskoin-btcregb}"
    done && mv ../b ../haskoin-store-quadlet-btcregb'
  local name
  for name in btcreg btcregb; do
    as_tester "printf 'redis://:%s@host.containers.internal:6379' \"\$(cat valkey.secret)\" | \
      podman secret create haskoin-${name}-redis -"
    as_tester "sed -i 's|^Environment=REDIS_URL=.*|Secret=haskoin-${name}-redis,type=env,target=REDIS_URL|' \
      haskoin-store-quadlet-${name}/haskoin-${name}-store.container"
    install_app "haskoin-store-quadlet-${name}" "haskoin-${name}"
  done
  sctl daemon-reload
  for name in btcreg btcregb; do
    sctl start "haskoin-${name}-pod"
  done
  ! as_tester "podman container exists haskoin-btcreg-valkey" || { echo "pod's own Valkey runs" >&2; return 1; }
  until_ok "btcreg: node answers" 600 as_tester "podman healthcheck run haskoin-btcreg-node"
  until_ok "btcregb: node answers" 600 as_tester "podman healthcheck run haskoin-btcregb-node"
  mine_blocks btcreg 101
  as_tester '
    a="podman exec haskoin-btcreg-node bitcoin-cli-btc -conf=/etc/haskoin/btcreg/bitcoin.conf -datadir=/home/haskoin/.bitcoin"
    b="podman exec haskoin-btcregb-node bitcoin-cli-btc -conf=/etc/haskoin/btcreg/bitcoin.conf -datadir=/home/haskoin/.bitcoin"
    for h in $(seq 1 101); do
      $b submitblock "$($a getblock "$($a getblockhash "$h")" 0)"
    done'
  wait_store_at btcreg 3004 101 600 127.0.0.1
  wait_store_at btcregb 13004 101 600 127.0.0.1
  as_tester 'valkey-cli -a "$(cat valkey.secret)" --no-auth-warning dbsize'
}

job_init "pod-${MODE} ${DISTRO}"
if [ "$JOB_PHASE" = "1" ]; then
  job_step "Podman from the distribution; lingering for one user" step_setup
  job_step "the image loaded and tagged :3" step_load
  if [ "$MODE" = "valkey" ]; then
    job_step "Valkey of the machine, with a password" step_valkey
    job_step "two stores of btcreg on that Valkey, as docs/fleet.md says" step_fleet
    job_finish
  else
    job_step "btcreg and bchreg installed and started" step_install
    job_step "101 blocks: healthy, P2P and HTTP over IPv4 and IPv6" step_healthy
    job_reboot_to 2
  fi
fi
if [ "$JOB_PHASE" = "2" ]; then
  job_step "reboot, nobody logged in: both pods back" step_after_reboot
  job_step "auto-update to a second image" step_updates
  job_step "podman quadlet rm: the units gone, the volumes kept" step_remove
  if [ "$DISTRO" = "fedora" ]; then
    job_step "SELinux enforcing, no denial" step_selinux
  fi
  job_finish
fi
"""


class PodVm:
    def __init__(self, mode, distro, repo, cache, keep, cpus, memory, prefix="pod", run_name=None):
        self.mode = mode  # "user", "system" or "valkey"
        self.distro = distro if isinstance(distro, Distro) else DISTROS[distro]
        self.repo = Path(repo)
        self.cache = Path(cache)
        self.keep = keep
        self.cpus = cpus
        self.memory = memory
        self.run = unique_run_dir(cache, run_name or f"{prefix}-{mode}-{self.distro.key}")

    def build(self):
        if use_cells_backend():
            import sys
            ws = workspace(self.repo)
            scripts_dir = str(ws / "scripts")
            if scripts_dir not in sys.path:
                sys.path.insert(0, scripts_dir)
            import cells_vm
            art = cells_vm.ensure_pod_artifacts(ws)
            extra = {"image.tar": art / "image.tar"}
            for net in NETS:
                src = art / f"haskoin-store-quadlet-{net}.tar.gz"
                extra[src.name] = src
            return extra
        out = self.run / "built"
        out.mkdir(parents=True, exist_ok=True)
        flake = workspace_flake(self.repo)
        for name in ("image", "quadlet-tarballs"):
            subprocess.run(["nix", "build", f"{flake}#{name}", "--out-link", str(self.run / name)],
                           cwd=self.repo, check=True)
        with open(out / "image.tar", "wb") as f:
            subprocess.run([str(self.run / "image")], stdout=f, check=True)
        extra = {"image.tar": out / "image.tar"}
        for net in NETS:
            src = self.run / "quadlet-tarballs" / f"haskoin-store-quadlet-{net}.tar.gz"
            extra[src.name] = src
        return extra

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        extra = self.build()
        if use_cells_backend() and self.distro.key in ("ubuntu", "fedora"):
            import sys
            ws = workspace(self.repo)
            scripts_dir = str(ws / "scripts")
            if scripts_dir not in sys.path:
                sys.path.insert(0, scripts_dir)
            import cells_vm
            image = f"cache:{cells_vm.ensure_test_vm(self.distro.key, top=ws)}"
            seed_iso = None
        else:
            image = ensure_distro_image(self.distro, self.cache)
            seed_iso = make_cloud_init_seed(self.distro, self.run)
        script = (GUEST_RUN_SH
                  .replace("__MODE__", self.mode)
                  .replace("__DISTRO__", self.distro.key)
                  .replace("__PKG_CMD__", PACKAGES[self.distro.key]))
        inputs_iso = stage_inputs(self.run, script, extra)
        return run_vm_job(image, self.run, self.cpus, self.memory, disk_size="80G",
                          seed_iso=seed_iso, inputs_iso=inputs_iso, keep=self.keep,
                          name=f"pod-{self.mode}-{self.distro.key}")
