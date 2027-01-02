#!/usr/bin/env bash
# Shared helper library for self-contained guest VM tests (no host SSH, no host HTTP).
# Runs inside the guest as a systemd oneshot (cells-job.service) across reboots.
set -uo pipefail
export HOME="${HOME:-/root}"

JOB_STATE=/var/lib/cells-job
JOB_INPUTS=/run/job/inputs
JOB_REBOOTING=0
JOB_FINISHED=0
JOB_PUBLISH_CLEAN=0
JOB_TITLE="${JOB_TITLE:-haskoin-vm-test}"
JOB_HTTP_PID=""
JOB_HTTP_PORT=""

job_outputs_device() {
  local i
  for i in $(seq 1 20); do
    if [ -e /dev/virtio-ports/job.outputs ]; then
      echo /dev/virtio-ports/job.outputs
      return 0
    fi
    if [ -e /dev/vport0p2 ]; then
      echo /dev/vport0p2
      return 0
    fi
    sleep 0.5
  done
  return 1
}

job_emit_outputs() {
  local dir=${1:?} dev
  dev=$(job_outputs_device) || { echo "job.outputs virtio port not found" >&2; return 1; }
  tar --dereference -C "$dir" -cf "$dev" .
  sync || true
}

job_log_device() {
  local i
  for i in $(seq 1 30); do
    if [ -e /dev/virtio-ports/job.log ]; then
      echo /dev/virtio-ports/job.log
      return 0
    fi
    if [ -e /dev/vport0p1 ]; then
      echo /dev/vport0p1
      return 0
    fi
    sleep 0.5
  done
  echo /dev/ttyS0
}

job_init() {
  JOB_TITLE="${1:-$JOB_TITLE}"
  mkdir -p "$JOB_STATE"
  touch "$JOB_STATE/passed" "$JOB_STATE/failed" "$JOB_STATE/notes"
  JOB_PHASE=$(cat "$JOB_STATE/phase" 2>/dev/null || echo 1)
  JOB_LOG=$(job_log_device)
  # Pipe stdout/stderr through cat so child processes inherit a plain pipe instead of
  # /dev/vport* (virtio_device_t), preventing SELinux denials in confined domains like iptables_t.
  exec > >(stdbuf -oL cat >> "$JOB_LOG" 2>/dev/null || cat >> "$JOB_LOG") 2>&1
  trap job_on_exit EXIT
  if [ "$JOB_PHASE" = "1" ]; then
    echo "$JOB_TITLE"
  else
    echo ""
    echo "== resumed after reboot (phase $JOB_PHASE)"
  fi
}

job_summary() {
  local p f
  p=$(wc -l < "$JOB_STATE/passed" | tr -d ' ')
  f=$(wc -l < "$JOB_STATE/failed" | tr -d ' ')
  echo ""
  echo "=== summary: $JOB_TITLE ==="
  echo "  passed: $p  failed: $f"
  if [ -s "$JOB_STATE/failed" ]; then
    while IFS= read -r line; do
      echo "  FAILED: $line"
    done < "$JOB_STATE/failed"
  fi
  if [ -s "$JOB_STATE/notes" ]; then
    while IFS= read -r line; do
      echo "  note: $line"
    done < "$JOB_STATE/notes"
  fi
}

job_emit_exit() {
  local rc=$1
  echo "CELLS_JOB_EXIT=$rc"
  if [ "$JOB_LOG" != "/dev/ttyS0" ] && [ -w /dev/ttyS0 ]; then
    echo "CELLS_JOB_EXIT=$rc" > /dev/ttyS0 2>/dev/null || true
  fi
  sleep 0.3
  sync || true
}

job_on_exit() {
  local rc=$?
  if [ -n "${JOB_HTTP_PID:-}" ]; then
    kill "$JOB_HTTP_PID" 2>/dev/null || true
  fi
  if [ "$JOB_REBOOTING" = "1" ]; then
    return 0
  fi
  local final=0
  if [ "$JOB_FINISHED" != "1" ] || [ "$rc" -ne 0 ] || [ -s "$JOB_STATE/failed" ]; then
    final=1
    if [ "$JOB_FINISHED" != "1" ] && ! [ -s "$JOB_STATE/failed" ]; then
      echo "unexpected exit (status $rc) in phase ${JOB_PHASE:-?}" >> "$JOB_STATE/failed"
    fi
    if declare -F job_diagnostics > /dev/null 2>&1; then
      echo ""
      echo "== diagnostics"
      job_diagnostics || true
    fi
  fi
  job_summary
  if [ "$final" -eq 0 ] && [ "$JOB_PUBLISH_CLEAN" = "1" ]; then
    rm -rf "$JOB_STATE" /tmp/* /var/tmp/* 2>/dev/null || true
    sync || true
  fi
  job_emit_exit "$final"
  systemctl poweroff --no-block 2>/dev/null || poweroff -f || true
}

job_note() {
  echo "$*" >> "$JOB_STATE/notes"
  echo "  note: $*"
}

job_step() {
  local title=$1
  shift
  local t0 t1 rc
  t0=$(date +%s)
  echo ""
  echo "== $title"
  set +e
  ( set -euo pipefail; "$@" )
  rc=$?
  t1=$(date +%s)
  if [ "$rc" -eq 0 ]; then
    echo "PASS ($((t1 - t0))s)"
    echo "$title" >> "$JOB_STATE/passed"
  else
    echo "FAIL ($((t1 - t0))s): exit $rc"
    echo "$title: exit $rc" >> "$JOB_STATE/failed"
    exit 1
  fi
}

job_reboot_to() {
  local next=$1
  echo "$next" > "$JOB_STATE/phase"
  sync
  JOB_REBOOTING=1
  echo "  rebooting to phase $next..."
  systemctl reboot
  sleep 60
  exit 0
}

job_finish() {
  JOB_FINISHED=1
  exit 0
}

until_ok() {
  local desc=$1 limit=$2
  shift 2
  local deadline=$(( $(date +%s) + limit ))
  while ! "$@"; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "after ${limit}s: $desc" >&2
      return 1
    fi
    sleep 2
  done
  echo "  $desc"
}

json_height() {
  local port=$1 host=${2:-127.0.0.1} out
  out=$(curl -sf --max-time 10 "http://${host}:${port}/block/best?notx=true" 2>/dev/null || true)
  echo "$out" | sed -n 's/.*"height"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1
}

wait_store_at() {
  local net=$1 port=$2 want=$3 limit=${4:-600} host=${5:-127.0.0.1}
  until_ok "$net: healthy at $want ($host)" "$limit" bash -c '
    out=$(curl -sf --max-time 10 "http://$1:$2/block/best?notx=true" 2>/dev/null || true)
    h=$(echo "$out" | sed -n "s/.*\"height\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n 1)
    [ "$h" = "$3" ] && curl -sf --max-time 10 "http://$1:$2/health" > /dev/null 2>&1
  ' _ "$host" "$port" "$want"
}

job_http_start() {
  local dir=$1
  local pf="$JOB_STATE/http.port"
  rm -f "$pf"
  python3 -c '
import functools, http.server, sys
class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args): pass
h = functools.partial(Quiet, directory=sys.argv[1])
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), h)
open(sys.argv[2], "w").write(str(s.server_address[1]))
s.serve_forever()
' "$dir" "$pf" > /dev/null 2>&1 &
  JOB_HTTP_PID=$!
  local i
  for i in $(seq 1 50); do
    if [ -s "$pf" ]; then
      JOB_HTTP_PORT=$(cat "$pf")
      return 0
    fi
    sleep 0.1
  done
  echo "local HTTP server failed to start for $dir" >&2
  return 1
}

as_tester() {
  local uid home f rc=0
  uid=$(id -u tester)
  home=$(getent passwd tester | cut -d: -f6)
  f=$(mktemp /tmp/as-tester-XXXXXX.sh)
  printf '%s\n' "$*" > "$f"
  chmod 0644 "$f"
  if grep -qiE '^(ID|ID_LIKE)=.*suse' /etc/os-release 2>/dev/null; then
    # On openSUSE SELinux enforcing, sudo -i from init_t is denied executing /bin/bash.
    sudo -H -u tester env "HOME=$home" bash -l "$f" || rc=$?
  elif [ -S "/run/user/$uid/bus" ]; then
    sudo -iu tester env "XDG_RUNTIME_DIR=/run/user/$uid" \
      "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus" \
      bash -l "$f" || rc=$?
  else
    sudo -iu tester bash -l "$f" || rc=$?
  fi
  rm -f "$f"
  return "$rc"
}
