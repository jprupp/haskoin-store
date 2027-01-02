"""outside-vm fedora: the setup recipe of "An outside Valkey or node", in a fresh self-contained VM
(cloud-init cidata seed.iso + read-only inputs.iso + uniform run_vm_job; no host SSH, no host HTTP).
"""

from pathlib import Path

from checks import workspace
from package_bases import distro_of
from package_vm import build_package_sites
from vm import ensure_distro_image, make_cloud_init_seed, run_vm_job, stage_inputs, unique_run_dir, use_cells_backend


def node_archive(repo):
    """Bitcoin Core's archive of native/versions: {field: value}."""
    fields = {}
    for line in (Path(repo) / "native" / "versions").read_text().splitlines():
        words = line.split()
        if len(words) == 3 and words[0] == "btc":
            fields[words[1]] = words[2]
    return fields


GUEST_RUN_SH = r"""#!/usr/bin/env bash
source /run/job/inputs/lib.sh

ARCHIVE_URL="__ARCHIVE_URL__"
ARCHIVE_FILE="__ARCHIVE_FILE__"
ARCHIVE_SHA256="__ARCHIVE_SHA256__"
ARCHIVE_BIN="__ARCHIVE_BIN__"
URL="http://127.0.0.1:18080"
IMAGE="registry.fedoraproject.org/fedora-minimal:45"
FOLDER="/srv/haskoin/btcreg"
BLOCKS="${FOLDER}/regtest/blocks"
RPC_USER="rpctest"
RPC_PORT=18443
ZMQ_PORT=28332
ADDRESS="mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
UID_STORE=1001

job_diagnostics() {
  podman ps -a || true
  systemctl status --no-pager haskoin-store-valkey bitcoin-btcreg || true
  journalctl --no-pager -n 40 -u bitcoin-btcreg || true
  journalctl --no-pager -n 60 -u haskoin-store-btcreg || true
  journalctl --no-pager -n 60 -u haskoin-store-bchreg || true
  ausearch -m avc -ts boot 2>&1 | tail -30 || true
  ss -ltn || true
}

start_pkg_server() {
  python3 -c '
import functools, http.server, sys
class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args): pass
h = functools.partial(Quiet, directory=sys.argv[1])
http.server.ThreadingHTTPServer(("127.0.0.1", 18080), h).serve_forever()
' /run/job/inputs/site-1 > /dev/null 2>&1 &
  JOB_HTTP_PID=$!
  until_ok "local package HTTP server ready" 30 curl -fsS -o /dev/null "${URL}/keys/haskoin-store.asc"
}

cli() {
  /usr/local/bin/bitcoin-cli -regtest -datadir="$FOLDER" -conf="${FOLDER}/bitcoin.conf" \
    -rpcuser="$RPC_USER" -rpcpassword="$(cat /root/node-rpc.secret)" "$@"
}

run_script() {
  local out rc=0
  curl -fsS -o /tmp/install-pod "${URL}/test/install-pod"
  curl -fsS -o /tmp/packages.key "${URL}/keys/haskoin-store.asc"
  out=$(HASKOIN_PACKAGES_URL="$URL" HASKOIN_PACKAGES_KEY=/tmp/packages.key \
    bash /tmp/install-pod --no-prompt "$@" 2>&1) || rc=$?
  printf '%s\n' "$out"
  SCRIPT_OUT=$out
  return "$rc"
}

is_installed() { rpm -q "$1" > /dev/null 2>&1; }
pod_running() { systemctl is-active --quiet "haskoin-store-$1-pod.service"; }
have_volume() { podman volume ls -q | grep -qx "$1"; }

mine_bch() {
  podman exec haskoin-store-bitcoind-bchreg bitcoin-cli-bch \
    -conf=/etc/haskoin/bchreg/bitcoin.conf -datadir=/home/haskoin/.bitcoin \
    generatetoaddress 101 "$ADDRESS" > /dev/null
}

step_address() {
  if ! command -v podman > /dev/null 2>&1 || ! command -v firewalld > /dev/null 2>&1 \
     || ! command -v valkey-server > /dev/null 2>&1 || ! command -v setfacl > /dev/null 2>&1 \
     || ! command -v semanage > /dev/null 2>&1 || ! command -v jq > /dev/null 2>&1; then
    dnf install -y podman passt firewalld valkey acl policycoreutils-python-utils jq
  fi
  systemctl enable --now firewalld
  podman image exists "$IMAGE" 2> /dev/null || podman pull -q "$IMAGE"
  as_tester "podman image exists '$IMAGE' 2> /dev/null || podman pull -q '$IMAGE'"
  local machine gateway
  machine=$(ip -4 -o route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  cat > /tmp/listen.py <<'PY'
import socket, sys, threading, time
for addr, port in (("127.0.0.1", 7001), (sys.argv[1], 7002), ("0.0.0.0", 7003)):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((addr, port))
    s.listen(5)
    threading.Thread(target=lambda s=s: [s.accept()[0].close() for _ in iter(int, 1)], daemon=True).start()
time.sleep(600)
PY
  nohup python3 /tmp/listen.py "$machine" > /tmp/listen.log 2>&1 &
  local lpid=$!
  sleep 1
  gateway=$(podman network inspect podman -f '{{(index .Subnets 0).Gateway}}')
  cat > /tmp/probe.sh <<'SH'
getent hosts host.containers.internal | cut -d ' ' -f 1
for p in 7001 7002 7003; do
  timeout 3 bash -c "exec 3<>/dev/tcp/host.containers.internal/$p" 2>/dev/null && echo "open $p" || echo "closed $p"
done
SH
  chmod 755 /tmp/probe.sh
  local sys_out usr_out sys_addr
  sys_out=$(podman run -i --rm "$IMAGE" bash < /tmp/probe.sh)
  usr_out=$(as_tester "podman run -i --rm '$IMAGE' bash < /tmp/probe.sh")
  sys_addr=$(echo "$sys_out" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
  kill "$lpid" 2>/dev/null || true
  if [ "$sys_addr" != "$gateway" ]; then
    job_note "in system mode host.containers.internal is $sys_addr, not the bridge gateway $gateway"
  fi
  job_note "ADDRESS: host.containers.internal = $sys_addr (gateway $gateway, machine $machine)"
}

step_valkey() {
  openssl rand -hex 32 > /root/valkey.secret
  chmod 600 /root/valkey.secret
  systemctl disable --now valkey || true
  install -d -m 0755 /etc/haskoin-store
  install -m 0640 -g valkey /dev/null /etc/haskoin-store/valkey.conf
  cat > /etc/haskoin-store/valkey.conf <<EOF
bind 0.0.0.0
requirepass $(cat /root/valkey.secret)
maxmemory 2gb
maxmemory-policy volatile-lru
save ""
appendonly no
supervised systemd
dir /var/lib/haskoin-store/valkey
logfile ""
EOF
  cat > /etc/systemd/system/haskoin-store-valkey.service <<'EOF'
[Unit]
Description=haskoin-store: Valkey
[Service]
Type=notify
User=valkey
ExecStart=/usr/bin/valkey-server /etc/haskoin-store/valkey.conf
StateDirectory=haskoin-store/valkey
StateDirectoryMode=0700
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now haskoin-store-valkey
  valkey-cli -a "$(cat /root/valkey.secret)" --no-auth-warning ping | grep -q PONG
  ss -ltn | grep ':6379 '
}

step_node() {
  (
    cd /tmp
    curl -fsSLO "${ARCHIVE_URL}/${ARCHIVE_FILE}"
    echo "${ARCHIVE_SHA256}  ${ARCHIVE_FILE}" | sha256sum -c -
    tar -xzf "${ARCHIVE_FILE}"
    install -m 0755 "${ARCHIVE_BIN}/bitcoind" "${ARCHIVE_BIN}/bitcoin-cli" /usr/local/bin/
  )
  useradd --system --user-group --home-dir /srv/haskoin --shell /usr/sbin/nologin bitcoin
  install -d -m 0750 -o bitcoin -g bitcoin "$FOLDER"
  openssl rand -hex 32 > /root/node-rpc.secret
  chmod 600 /root/node-rpc.secret
  local machine pw salt hash
  machine=$(ip -4 -o route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  pw=$(cat /root/node-rpc.secret)
  salt=$(openssl rand -hex 16)
  hash=$(printf '%s' "$pw" | openssl dgst -sha256 -hmac "$salt" -r | cut -d ' ' -f 1)
  cat > "${FOLDER}/bitcoin.conf" <<EOF
regtest=1
server=1
disablewallet=1
listen=0
listenonion=0
natpmp=0
fastprune=1
[regtest]
rpcbind=0.0.0.0
rpcallowip=127.0.0.1
rpcallowip=10.88.0.0/16
rpcauth=${RPC_USER}:${salt}\$${hash}
zmqpubhashblock=tcp://${machine}:${ZMQ_PORT}
zmqpubsequence=tcp://${machine}:${ZMQ_PORT}
EOF
  chown bitcoin:bitcoin "${FOLDER}/bitcoin.conf"
  chmod 640 "${FOLDER}/bitcoin.conf"
  cat > /etc/systemd/system/bitcoin-btcreg.service <<EOF
[Unit]
Description=Bitcoin Core on regtest, for the store
After=network-online.target
[Service]
User=bitcoin
Group=bitcoin
ExecStart=/usr/local/bin/bitcoind -conf=${FOLDER}/bitcoin.conf -datadir=${FOLDER}
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now bitcoin-btcreg
  until_ok "the node answers" 300 cli getblockcount
  cli generatetoaddress 101 "$ADDRESS" > /dev/null
}

step_blocks_folder() {
  ls -l "$BLOCKS"
  setfacl -m "u:${UID_STORE}:--x" /srv/haskoin "$FOLDER" "${FOLDER}/regtest"
  setfacl -m "u:${UID_STORE}:r-x,d:u::rwx,d:g::---,d:u:${UID_STORE}:r-x,d:m::r-x,d:o::---" "$BLOCKS"
  find "$BLOCKS" -maxdepth 1 -type f \( -name 'blk*.dat' -o -name 'rev*.dat' -o -name xor.dat \) \
    -print0 | xargs -0 setfacl -m "u:${UID_STORE}:r--"
  setfacl -m "u:${UID_STORE}:r-x" "${BLOCKS}/index"
  semanage fcontext -a -t container_ro_file_t "${BLOCKS}(/.*)?"
  restorecon -R "$BLOCKS"
  getfacl -p "$BLOCKS" "${BLOCKS}/blk00000.dat" | grep -v '^#'
  ls -dZ "$BLOCKS"
}

step_firewall() {
  podman run -d --name zone "$IMAGE" sleep 60 > /dev/null
  sleep 2
  firewall-cmd --get-zone-of-interface=podman0 || true
  podman rm -f zone > /dev/null
  if firewall-cmd --get-zones | tr ' ' '\n' | grep -qx podman; then
    firewall-cmd --permanent --zone=podman --add-port=6379/tcp --add-port="${RPC_PORT}/tcp" --add-port="${ZMQ_PORT}/tcp"
  else
    local p
    for p in 6379 "$RPC_PORT" "$ZMQ_PORT"; do
      firewall-cmd --permanent --zone=public --add-rich-rule="rule family=ipv4 source address=10.88.0.0/16 port port=${p} protocol=tcp accept"
    done
    job_note "Fedora 45 firewalld has no podman zone: opened ports via public rich rule for 10.88.0.0/16"
  fi
  firewall-cmd --reload
  local pub
  pub=$(firewall-cmd --zone=public --list-all)
  for p in 6379 "$RPC_PORT" "$ZMQ_PORT"; do
    ! echo "$pub" | grep -q "ports:.*${p}/tcp" || { echo "public zone exposes $p/tcp" >&2; return 1; }
  done
}

step_files() {
  install -d -m 0755 /etc/haskoin-store
  (
    umask 077
    printf 'REDIS_URL=redis://:%s@host.containers.internal:6379\nNODE_RPC=http://%s:%s@host.containers.internal:%s/\nNODE_BLOCKS=%s\n' \
      "$(cat /root/valkey.secret)" "$RPC_USER" "$(cat /root/node-rpc.secret)" "$RPC_PORT" "$BLOCKS" \
      > /etc/haskoin-store/btcreg.env
    printf 'REDIS_URL=redis://:%s@host.containers.internal:6379\n' \
      "$(cat /root/valkey.secret)" > /etc/haskoin-store/bchreg.env
  )
  stat -c '%a %U %n' /etc/haskoin-store/*.env
}

step_install_outside() {
  run_script --networks "btcreg bchreg" --outside
  until_ok "btcreg: pod runs" 900 pod_running btcreg
  until_ok "bchreg: pod runs" 900 pod_running bchreg
  until_ok "btcreg: outside node answers" 600 cli getblockcount
  until_ok "bchreg: pod's own node answers" 900 podman healthcheck run haskoin-store-bitcoind-bchreg
  mine_bch
  wait_store_at bchreg 3005 101 900
  wait_store_at btcreg 3004 101 900
  local net keys
  for net in btcreg bchreg; do
    keys=$(valkey-cli -a "$(cat /root/valkey.secret)" --no-auth-warning --scan --pattern "hs3:${net}:*" | head -n 1)
    [ -n "$keys" ] || { echo "Valkey has no key for $net" >&2; return 1; }
  done
  ! is_installed haskoin-store-valkey-btcreg
  ! is_installed haskoin-store-bitcoind-btcreg
  ! is_installed haskoin-store-valkey-bchreg
  is_installed haskoin-store-bitcoind-bchreg
}

step_new_files() {
  cli generatetoaddress 600 "$ADDRESS" > /dev/null
  wait_store_at btcreg 3004 701 900
  test -f "${BLOCKS}/blk00001.dat" || { echo "no second block file blk00001.dat" >&2; return 1; }
  getfacl -p "${BLOCKS}/blk00001.dat" | grep -v '^#'
  ls -Z "${BLOCKS}/blk00001.dat"
  setpriv --reuid "$UID_STORE" --regid "$UID_STORE" --clear-groups test -r "${BLOCKS}/blk00001.dat"
  ! podman exec haskoin-store-btcreg touch "${BLOCKS}/dp-write" 2>/dev/null
}

step_back() {
  systemctl disable --now bitcoin-btcreg
  run_script --networks btcreg --no-outside
  local cmd
  cmd=$(printf '%s\n' "$SCRIPT_OUT" | sed -n 's/^[[:space:]]*\(\(sudo \)\{0,1\}podman volume rm [^[:space:]]* && .*\)$/\1/p' | head -n 1)
  [ -n "$cmd" ] || { echo "script printed no database delete command" >&2; return 1; }
  until_ok "port $RPC_PORT is free" 90 python3 -c \
    "import socket; s = socket.socket(); s.bind(('127.0.0.1', ${RPC_PORT})); s.close()"
  bash -c "$cmd"
  until_ok "haskoin-store-valkey-btcreg installed" 900 is_installed haskoin-store-valkey-btcreg
  until_ok "haskoin-store-bitcoind-btcreg installed" 900 is_installed haskoin-store-bitcoind-btcreg
  until_ok "btcreg: pod runs on own node" 900 pod_running btcreg
  until_ok "btcreg: own node answers" 900 podman healthcheck run haskoin-store-bitcoind-btcreg
  podman exec haskoin-store-bitcoind-btcreg bitcoin-cli-btc \
    -conf=/etc/haskoin/btcreg/bitcoin.conf -datadir=/home/haskoin/.bitcoin \
    generatetoaddress 101 "$ADDRESS" > /dev/null
  wait_store_at btcreg 3004 101 900
  rm -f /etc/haskoin-store/btcreg.env
}

step_remove_both() {
  run_script --remove --networks "btcreg bchreg"
  local net part v
  for net in btcreg bchreg; do
    echo "$SCRIPT_OUT" | grep -q "$net"
    for part in store bitcoind valkey; do
      local p="haskoin-store-${net}"
      [ "$part" = bitcoind ] && p="haskoin-store-bitcoind-${net}"
      [ "$part" = valkey ] && p="haskoin-store-valkey-${net}"
      ! is_installed "$p" || { echo "$p still installed" >&2; return 1; }
    done
    for v in "haskoin-store-${net}" "haskoin-store-${net}-sockets" "haskoin-store-bitcoind-${net}"; do
      have_volume "$v" || { echo "volume $v deleted by --remove" >&2; return 1; }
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

job_init "outside-vm fedora45"
start_pkg_server
job_step "address: host.containers.internal in a pod of the machine and of a user" step_address
job_step "1. Valkey, with a password, on every address" step_valkey
job_step "2. the node: release archive, its own unit, 101 blocks" step_node
job_step "3. the blocks folder: ACLs and the SELinux label, for uid 1001" step_blocks_folder
job_step "4. the firewall: what the pod needs" step_firewall
job_step "5. the outside files, mode 600" step_files
job_step "6. install-pod --outside: btcreg on both, bchreg on the Valkey" step_install_outside
job_step "the node's new block file after the store started" step_new_files
job_step "--no-outside: the store stops, the commands printed run, healthy on the pod's own" step_back
job_step "--remove: no package, the volumes kept" step_remove_both
job_step "SELinux enforcing, no denial since the boot" step_selinux
job_note "not run: --mode user --outside on the Quadlet path (files come from GitHub/ghcr.io at pushed commit)"
job_finish
"""


class OutsideVm:
    def __init__(self, repo, cache, keep, cpus, memory):
        self.repo = Path(repo)
        self.cache = Path(cache)
        self.keep = keep
        self.cpus = cpus
        self.memory = memory
        self.distro = distro_of("fedora45")
        self.archive = node_archive(self.repo)
        self.run = unique_run_dir(cache, "outside-fedora45")

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        cache_dir, _ = build_package_sites(self.repo, self.cache)
        if use_cells_backend():
            import sys
            ws = workspace(self.repo)
            scripts_dir = str(ws / "scripts")
            if scripts_dir not in sys.path:
                sys.path.insert(0, scripts_dir)
            import cells_vm
            image = f"cache:{cells_vm.ensure_test_vm('fedora', top=ws)}"
            seed_iso = None
        else:
            image = ensure_distro_image(self.distro, self.cache)
            seed_iso = make_cloud_init_seed(self.distro, self.run)
        a = self.archive
        script = (GUEST_RUN_SH
                  .replace("__ARCHIVE_URL__", a["from"])
                  .replace("__ARCHIVE_FILE__", a["archive"])
                  .replace("__ARCHIVE_SHA256__", a["sha256"])
                  .replace("__ARCHIVE_BIN__", a["bin"]))
        inputs_iso = stage_inputs(self.run, script, {"site-1": cache_dir / "site-1"})
        return run_vm_job(image, self.run, self.cpus, self.memory, disk_size="80G",
                          seed_iso=seed_iso, inputs_iso=inputs_iso, keep=self.keep, name="outside")
