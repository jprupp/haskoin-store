"""pod-install-vm: scripts/install-pod, the one-liner of docs/installing.md, run in a fresh self-contained VM
with no Podman (cloud-init cidata seed.iso + read-only inputs.iso + uniform run_vm_job; no host SSH, no host HTTP).
"""

from pathlib import Path

from vm import DISTROS, ensure_distro_image, make_cloud_init_seed, run_vm_job, stage_inputs, unique_run_dir

INSTALLED = {
    "ubuntu": "dpkg -s podman passt uidmap",
    "ubuntu-latest": "dpkg -s podman passt uidmap",
    "tumbleweed": "rpm -q podman passt",
}

PTY_HELPER_PY = """#!/usr/bin/env python3
import os, pty, select, signal, sys, time

cmd = sys.argv[1]
prompts = [
    ("Which networks?", "btcreg"),
    ("Drive for the node's block files", ""),
    ("Drive for the store's database", ""),
]
pid, master = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-l", "-c", cmd])
out, pending, todo = "", "", list(prompts)
deadline = time.monotonic() + 1800
try:
    while time.monotonic() < deadline:
        if not select.select([master], [], [], 1)[0]:
            done, st = os.waitpid(pid, os.WNOHANG)
            if done:
                status = os.waitstatus_to_exitcode(st)
                pid = None
                break
            continue
        try:
            data = os.read(master, 4096)
        except OSError:
            break
        if not data:
            break
        text = data.decode(errors="replace").replace("\\r", "")
        sys.stdout.write(text)
        sys.stdout.flush()
        out += text
        pending += text
        if todo and todo[0][0] in pending:
            _, reply = todo.pop(0)
            time.sleep(0.3)
            os.write(master, (reply + "\\n").encode())
            pending = ""
    else:
        raise RuntimeError("timed out waiting for script prompts")
    if pid is not None:
        _, st = os.waitpid(pid, 0)
        status = os.waitstatus_to_exitcode(st)
        pid = None
finally:
    if pid is not None:
        try:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        except OSError:
            pass
    os.close(master)
if todo:
    print(f"the script did not ask for: {[t[0] for t in todo]}", file=sys.stderr)
    sys.exit(1)
sys.exit(status)
"""

GUEST_RUN_SH = r"""#!/usr/bin/env bash
source /run/job/inputs/lib.sh

MODE="__MODE__"
DISTRO="__DISTRO__"
URL="__URL__"
INSTALLED_CHECK="__INSTALLED_CHECK__"
NET=btcreg
RPC_USER=rpctest
RPC_PORT=18443
IMAGE="ghcr.io/jprupp/haskoin-store:3"
ADDRESS="mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
SAID_FILE="$JOB_STATE/said.log"
SECRETS_FILE="$JOB_STATE/secrets.list"

if [ "$MODE" = "system" ]; then
  SECRET_FILE="/etc/haskoin-store/${NET}-node-rpc.secret"
else
  SECRET_FILE="/home/tester/.config/haskoin-store/${NET}-node-rpc.secret"
fi

job_diagnostics() {
  journalctl --no-pager -n 150 || true
  if [ "$MODE" = "system" ]; then
    podman ps -a || true
    journalctl --no-pager -n 100 -u "haskoin-${NET}*" || true
    systemctl list-units --all --no-pager "haskoin-${NET}*" || true
  else
    as_tester "podman ps -a" || true
    as_tester "journalctl --user --no-pager -n 100 -u 'haskoin-${NET}*'" || true
    as_tester "systemctl --user list-units --all --no-pager 'haskoin-${NET}*'" || true
  fi
}

run_user() {
  if [ "$MODE" = "system" ]; then
    as_tester "$1"
  else
    as_tester "$1"
  fi
}

pod() {
  if [ "$MODE" = "system" ]; then
    podman "$@"
  else
    as_tester "podman $*"
  fi
}

sctl() {
  if [ "$MODE" = "system" ]; then
    systemctl "$@"
  else
    as_tester "systemctl --user $*"
  fi
}

one_liner() {
  local flags=$1
  if [ -n "$flags" ]; then
    echo "curl -fsSL '$URL' | bash -s -- $flags"
  else
    echo "curl -fsSL '$URL' | bash"
  fi
}

install_run() {
  local flags=$1 line out rc=0
  line=$(one_liner "$flags")
  if [ "$MODE" = "user" ]; then
    out=$(as_tester "python3 /run/job/inputs/pty_run.py $(printf '%q' "$line")" 2>&1) || rc=$?
  else
    out=$(as_tester "$line" 2>&1) || rc=$?
  fi
  printf '%s\n' "$out"
  printf '%s\n' "$out" >> "$SAID_FILE"
  SCRIPT_OUT=$out
  return "$rc"
}

unit_ids() {
  local u
  for u in pod node store; do
    sctl show -p InvocationID --value "haskoin-${NET}-${u}.service"
  done | tr '\n' ' '
}

step_setup() {
  ! command -v podman > /dev/null || { echo "machine has Podman already" >&2; return 1; }
  command -v curl > /dev/null
  command -v openssl > /dev/null
}

step_install() {
  local flags
  if [ "$MODE" = "user" ]; then
    flags="--mode user --rpc-user $RPC_USER"
  else
    flags="--no-prompt --networks $NET --rpc-user $RPC_USER"
  fi
  install_run "$flags"
  podman --version
  bash -c "$INSTALLED_CHECK"
  pod image exists "$IMAGE"
  ! pod login --get-login ghcr.io > /dev/null 2>&1 || { echo "logged in to ghcr.io" >&2; return 1; }
  if [ "$MODE" = "user" ]; then
    loginctl show-user tester -p Linger --value | grep -qx yes
    local uid
    uid=$(id -u tester)
    until_ok "tester user systemd bus ready" 60 test -S "/run/user/$uid/bus"
  fi
}

step_healthy() {
  until_ok "node answers" 600 pod healthcheck run "haskoin-${NET}-node"
  pod exec "haskoin-${NET}-node" bitcoin-cli-btc \
    -conf="/etc/haskoin/${NET}/bitcoin.conf" -datadir=/home/haskoin/.bitcoin \
    generatetoaddress 101 "$ADDRESS" > /dev/null
  wait_store_at "$NET" 3004 101 600 127.0.0.1
  local pw mode out
  pw=$(cat "$SECRET_FILE" | tr -d '\n')
  echo "$pw" >> "$SECRETS_FILE"
  mode=$(stat -c %a "$SECRET_FILE")
  [ "$mode" = "600" ] || { echo "password file mode is $mode" >&2; return 1; }
  out=$(curl -sf --max-time 20 --user "${RPC_USER}:${pw}" \
    --data-binary '{"method":"getblockcount"}' "http://127.0.0.1:${RPC_PORT}/")
  echo "$out" | grep -Eq '"result"[[:space:]]*:[[:space:]]*101\b' || { echo "getblockcount: $out" >&2; return 1; }
  echo "  getblockcount over 127.0.0.1:${RPC_PORT}: 101"
  ! curl -sf --max-time 20 --user "${RPC_USER}:wrong" \
    --data-binary '{"method":"getblockcount"}' "http://127.0.0.1:${RPC_PORT}/" > /dev/null 2>&1 \
    || { echo "RPC accepted wrong password" >&2; return 1; }
}

step_again() {
  local before after flags
  before=$(unit_ids)
  [ "$(echo "$before" | wc -w)" -eq 3 ] || { echo "units not running: $before" >&2; return 1; }
  if [ "$MODE" = "user" ]; then
    flags=""
  else
    flags="--no-prompt --networks $NET"
  fi
  install_run "$flags"
  echo "$SCRIPT_OUT" | grep -q "${NET}: unchanged"
  after=$(unit_ids)
  [ "$after" = "$before" ] || { echo "unit restarted: $before -> $after" >&2; return 1; }
  if [ "$MODE" = "user" ]; then
    ! systemctl is-active --quiet "haskoin-${NET}-pod.service" || { echo "system pod beside user's" >&2; return 1; }
  fi
  wait_store_at "$NET" 3004 101 60 127.0.0.1
}

step_after_reboot() {
  until_ok "${NET}: the pod is back" 900 sctl is-active --quiet "haskoin-${NET}-pod.service"
  until_ok "node answers" 600 pod healthcheck run "haskoin-${NET}-node"
  wait_store_at "$NET" 3004 101 900 127.0.0.1
}

step_fleet_moves() {
  apt-get install -y valkey-server
  as_tester "openssl rand -hex 32 > valkey.secret && chmod 600 valkey.secret"
  local pw env_file keys
  pw=$(cat /home/tester/valkey.secret)
  echo "$pw" >> "$SECRETS_FILE"
  printf 'bind 0.0.0.0\nrequirepass %s\nmaxmemory 2gb\nmaxmemory-policy volatile-lru\nsave ""\nappendonly no\n' \
    "$pw" >> /etc/valkey/valkey.conf
  systemctl restart valkey-server
  env_file="/home/tester/.config/haskoin-store/${NET}.env"
  as_tester "umask 077 && printf 'REDIS_URL=redis://:%s@host.containers.internal:6379\n' \"\$(cat valkey.secret)\" > '$env_file' && chmod 600 '$env_file'"
  install_run "--outside"
  pod secret exists "haskoin-${NET}-redis"
  until_ok "the pod's own Valkey is gone" 120 bash -c '! su - tester -c "podman container exists haskoin-btcreg-valkey"'
  wait_store_at "$NET" 3004 101 600 127.0.0.1
  keys=$(valkey-cli -a "$pw" --no-auth-warning dbsize | awk '{print $NF}')
  [ "$keys" -gt 0 ] || { echo "machine Valkey has 0 keys" >&2; return 1; }
  echo "  the machine's Valkey holds $keys keys"
  install_run "--no-outside"
  ! pod secret exists "haskoin-${NET}-redis" || { echo "Redis secret still there" >&2; return 1; }
  until_ok "the pod's own Valkey is back" 120 pod container exists "haskoin-${NET}-valkey"
  wait_store_at "$NET" 3004 101 600 127.0.0.1
}

step_no_secrets() {
  local pw
  while IFS= read -r pw; do
    [ -n "$pw" ] || continue
    ! grep -Fq -- "$pw" "$SAID_FILE" || { echo "password found in script output" >&2; return 1; }
    ! journalctl --no-pager | grep -Fq -- "$pw" || { echo "password found in journal" >&2; return 1; }
  done < "$SECRETS_FILE"
}

step_remove() {
  local flags out state left running volumes part
  flags="--remove --no-prompt --networks $NET"
  [ "$MODE" = "user" ] && flags="$flags --mode user"
  out=$(as_tester "$(one_liner "$flags")" 2>&1)
  printf '%s\n' "$out"
  printf '%s\n' "$out" >> "$SAID_FILE"
  echo "$out" | grep -q "Removed: $NET"
  state=$(sctl show -p LoadState --value "haskoin-${NET}-pod.service")
  [ "$state" = "not-found" ] || { echo "pod unit is $state" >&2; return 1; }
  left=$(pod quadlet list --format '{{.Path}}' | grep / || true)
  [ -z "$left" ] || { echo "Quadlet files left: $left" >&2; return 1; }
  running=$(pod ps -q)
  [ -z "$running" ] || { echo "containers still run: $running" >&2; return 1; }
  [ ! -e "$SECRET_FILE" ] || { echo "secret file still exists" >&2; return 1; }
  ! pod secret ls -q | grep -q . || { echo "podman secret still exists" >&2; return 1; }
  volumes=$(pod volume ls -q)
  for part in node store; do
    echo "$volumes" | grep -qx "haskoin-${NET}-${part}" \
      || { echo "volume haskoin-${NET}-${part} deleted" >&2; return 1; }
  done
}

step_selinux() {
  [ "$(cat /sys/fs/selinux/enforce)" = "1" ]
  local out denied
  out=$(journalctl --no-pager -b -g 'avc: +denied' || true)
  if systemctl is-active --quiet auditd; then
    out="$out"$'\n'$(ausearch --input-logs -m AVC,USER_AVC -ts boot < /dev/null 2>&1 || true)
  fi
  # Filter known harmless Tumbleweed systemd-sysctl /run/sysctl.d/10-netavark- denial
  denied=$(echo "$out" | grep "denied" | grep -v 'comm="systemd-sysctl".*/run/sysctl.d/10-netavark-' || true)
  if [ -n "$denied" ]; then
    echo "$denied" | head -n 20 >&2
    return 1
  fi
}

ENFORCING=0
[ "$(cat /sys/fs/selinux/enforce 2>/dev/null || echo 0)" = "1" ] && ENFORCING=1

job_init "pod-install-${MODE} ${DISTRO}"
touch "$SAID_FILE" "$SECRETS_FILE"
if [ "$JOB_PHASE" = "1" ]; then
  echo "  SELinux enforcing: $ENFORCING"
  job_step "no Podman on the machine" step_setup
  job_step "the one-liner installs Podman, pulls from ghcr.io, no login; the pod up" step_install
  job_step "101 blocks: /health good at 101; RPC with the user and the password file" step_healthy
  job_step "run again: unchanged, nothing restarted" step_again
  if [ "$MODE" = "user" ]; then
    job_step "the store moves to Ubuntu's Valkey (--outside, a file), and back (--no-outside)" step_fleet_moves
    job_step "the passwords in no output and no journal" step_no_secrets
    job_step "--remove: no unit, the volumes kept" step_remove
    if [ "$ENFORCING" = "1" ]; then
      job_step "SELinux enforcing, no denial" step_selinux
    fi
    job_finish
  else
    job_reboot_to 2
  fi
fi
if [ "$JOB_PHASE" = "2" ]; then
  job_step "a reboot: the pod is back" step_after_reboot
  job_step "the passwords in no output and no journal" step_no_secrets
  job_step "--remove: no unit, the volumes kept" step_remove
  if [ "$ENFORCING" = "1" ]; then
    job_step "SELinux enforcing, no denial" step_selinux
  fi
  job_finish
fi
"""


class PodInstallVm:
    def __init__(self, distro, repo, cache, keep, cpus, memory, url, mode=None, local=False):
        self.distro = DISTROS[distro]
        self.mode = mode or ("user" if distro.startswith("ubuntu") else "system")
        self.repo = Path(repo)
        self.cache = Path(cache)
        self.keep = keep
        self.cpus = cpus
        self.memory = memory
        self.url = url
        self.local = local
        self.run = unique_run_dir(cache, f"pod-install-{self.mode}-{self.distro.key}")

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        image = ensure_distro_image(self.distro, self.cache)
        seed_iso = make_cloud_init_seed(self.distro, self.run)
        extra = {}
        url = self.url
        if self.local:
            extra["install-pod"] = self.repo / "scripts" / "install-pod"
            url = "file:///run/job/inputs/install-pod"
        if self.mode == "user":
            helper = self.run / "pty_run.py"
            helper.write_text(PTY_HELPER_PY)
            helper.chmod(0o755)
            extra["pty_run.py"] = helper
        script = (GUEST_RUN_SH
                  .replace("__MODE__", self.mode)
                  .replace("__DISTRO__", self.distro.key)
                  .replace("__URL__", url)
                  .replace("__INSTALLED_CHECK__", INSTALLED[self.distro.key]))
        inputs_iso = stage_inputs(self.run, script, extra)
        return run_vm_job(image, self.run, self.cpus, self.memory, disk_size="80G",
                          seed_iso=seed_iso, inputs_iso=inputs_iso, keep=self.keep,
                          name=f"pod-install-{self.mode}-{self.distro.key}")
