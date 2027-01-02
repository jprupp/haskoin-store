"""package-vm TARGET: the distribution packages (docs/packages.md) in a fresh self-contained VM
(cloud-init cidata seed.iso + read-only inputs.iso + uniform run_vm_job; no host SSH, no host HTTP).

Three versions of one release are built and pre-signed into static repository snapshots (site-1, site-2, site-3)
served from a local 127.0.0.1:18080 HTTP server inside the guest, switching snapshots for the two upgrades.
"""

import json
import os
import re
import shlex
import shutil
import subprocess
import tarfile
import tempfile
from pathlib import Path

from checks import log, workspace, workspace_flake
from package_bases import distro_of
from vm import ensure_distro_image, file_lock, make_cloud_init_seed, run_vm_job, stage_inputs, unique_run_dir, use_cells_backend

SITE_PORT = 18080
SITE_URL = f"http://127.0.0.1:{SITE_PORT}"


def config_digest(archive):
    """The ID of the image in an oci-archive: the digest of its config blob."""
    with tarfile.open(archive) as t:
        index = json.load(t.extractfile("index.json"))
        manifest = json.load(t.extractfile("blobs/sha256/" + index["manifests"][0]["digest"].split(":")[1]))
        return manifest["config"]["digest"].split(":")[1]


def host_run(cmd, **kw):
    log("  host$ " + " ".join(shlex.quote(str(c)) for c in cmd))
    return subprocess.run([str(c) for c in cmd], check=True, **kw)


def snapshot_site(src_site, dst_site, prev_sites):
    """Copy src_site into dst_site, symlinking unchanged .deb/.rpm payloads from earlier snapshots to save space."""
    src_site = Path(src_site)
    dst_site = Path(dst_site)
    dst_site.mkdir(parents=True, exist_ok=True)
    for root, dirs, files in os.walk(src_site):
        rel_dir = Path(root).relative_to(src_site)
        (dst_site / rel_dir).mkdir(parents=True, exist_ok=True)
        for d in dirs:
            p = Path(root) / d
            if p.is_symlink():
                os.symlink(os.readlink(p), dst_site / rel_dir / d)
        for fname in files:
            src_f = Path(root) / fname
            dst_f = dst_site / rel_dir / fname
            if src_f.is_symlink():
                os.symlink(os.readlink(src_f), dst_f)
                continue
            linked = False
            if fname.endswith((".deb", ".rpm")):
                for prev in prev_sites:
                    cand = Path(prev) / rel_dir / fname
                    if cand.exists() and not cand.is_symlink() and cand.stat().st_size == src_f.stat().st_size:
                        os.symlink(os.path.relpath(cand, dst_f.parent), dst_f)
                        linked = True
                        break
            if not linked:
                shutil.copy2(src_f, dst_f)


def build_package_sites(repo, cache):
    """Build (or reuse from per-commit cache) the 3 pre-signed repository snapshots (site-1, site-2, site-3)
    and meta.json for URL http://127.0.0.1:18080. Returns (cache_dir, meta)."""
    repo = Path(repo)
    cache = Path(cache)
    if use_cells_backend():
        import sys
        ws = workspace(repo)
        scripts_dir = str(ws / "scripts")
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        import cells_vm
        dest = cells_vm.ensure_pkg_vm_sites(ws)
        return dest, json.loads((dest / "meta.json").read_text())
    sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True,
                         text=True).stdout.strip()
    pk = repo / "packaging"
    x = subprocess.run(["git", "show", f"{sha}:package.yaml"], cwd=repo, check=True, capture_output=True,
                       text=True).stdout
    x = re.search(r"^version: *(\S+)", x, re.M).group(1)
    flake = workspace_flake(repo)
    stream_path = subprocess.run(["nix", "eval", "--raw", f"{flake}#image.outPath"],
                                 check=True, capture_output=True, text=True).stdout.strip()
    cache_key = f"{sha[:16]}-{Path(stream_path).name.split('-', 1)[0][:16]}-sites"
    pkg_cache_root = cache / "pkg-vm"
    pkg_cache_root.mkdir(parents=True, exist_ok=True)
    cache_dir = pkg_cache_root / cache_key
    meta_file = cache_dir / "meta.json"
    cgroup_arg = (["--cgroup-parent", os.environ["HASKOIN_CGROUP_SLICE"]]
                  if os.environ.get("HASKOIN_CGROUP_SLICE") else [])
    with file_lock(pkg_cache_root / f"{cache_key}.lock"):
        if not meta_file.exists():
            tmp_cache = Path(tempfile.mkdtemp(prefix=f"{cache_key}-", dir=pkg_cache_root))
            try:
                versions, tags, ids = {}, {}, {}
                for n in (1, 2, 3):
                    v = host_run([pk / "version", "--commit", sha, "--release", x, "--revision", n],
                                 capture_output=True, text=True, cwd=repo).stdout.strip()
                    versions[str(n)] = v
                    tags[str(n)] = host_run([pk / "version", "--tag", v],
                                            capture_output=True, text=True).stdout.strip()
                pre_img = os.environ.get("HASKOIN_IMAGE_TAR")
                if pre_img and Path(pre_img).is_file():
                    shutil.copy2(pre_img, tmp_cache / "stream.tar")
                else:
                    stream = subprocess.run(["nix", "build", "--no-link", "--print-out-paths", f"{flake}#image"],
                                            check=True, capture_output=True, text=True).stdout.strip()
                    with open(tmp_cache / "stream.tar", "wb") as f:
                        subprocess.run([stream], stdout=f, check=True)
                first = tmp_cache / "image-1.tar"
                host_run(["skopeo", "copy", "--quiet", "--format", "oci", f"docker-archive:{tmp_cache / 'stream.tar'}",
                          f"oci-archive:{first}:localhost/haskoin-store:{tags['1']}"])
                (tmp_cache / "stream.tar").unlink()
                ids["1"] = config_digest(first)
                pid = os.getpid()
                for n in (2, 3):
                    (tmp_cache / f"Containerfile.{n}").write_text(
                        f"FROM oci-archive:{first.name}\nLABEL release-test=revision-{n}\n")
                    tmp = f"localhost/dp-vm-image-{pid}:{n}"
                    host_run(["podman", "build", "-q", *cgroup_arg, "--format", "oci", "-t", tmp, "-f",
                              tmp_cache / f"Containerfile.{n}", tmp_cache])
                    archive = tmp_cache / f"image-{n}.tar"
                    host_run(["skopeo", "copy", "--quiet", "--format", "oci", f"containers-storage:{tmp}",
                              f"oci-archive:{archive}:localhost/haskoin-store:{tags[str(n)]}"])
                    host_run(["podman", "rmi", tmp])
                    ids[str(n)] = config_digest(archive)
                for n in (1, 2, 3):
                    host_run([pk / "build", "--commit", sha, "--release", x, "--revision", n,
                              "--image", tmp_cache / f"image-{n}.tar", "--out", tmp_cache / f"p{n}",
                              "--prefix", f"dp-vm-{pid}-build{n}"])
                    (tmp_cache / f"image-{n}.tar").unlink()
                # Throwaway GPG key for signing the static snapshots (short path for AF_UNIX S.gpg-agent limit)
                home = Path(tempfile.mkdtemp(prefix="pv-gpg-"))
                home.chmod(0o700)
                env = {"GNUPGHOME": str(home), "PATH": "/usr/bin:/bin"}
                subprocess.run(["gpg", "--batch", "--quiet", "--passphrase", "", "--quick-generate-key",
                                "package-vm throwaway <throwaway@example.org>", "ed25519", "sign", "never"],
                               check=True, env=env, stderr=subprocess.DEVNULL)
                key = tmp_cache / "throwaway.key"
                with open(key, "wb") as f:
                    subprocess.run(["gpg", "--batch", "--armor", "--export-secret-keys", "throwaway@example.org"],
                                   check=True, env=env, stdout=f, stderr=subprocess.DEVNULL)
                key.chmod(0o600)
                subprocess.run(["gpgconf", "--kill", "all"], env=env)
                live_site = tmp_cache / "live-site"
                live_site.mkdir()
                repo_env = {
                    "PATH": "/usr/bin:/bin:" + str(os.environ["HOME"]) + "/.nix-profile/bin",
                    "HOME": str(os.environ["HOME"]),
                    "PACKAGING_REPO_PREFIX": f"dp-vm-{pid}-repo",
                    **({"HASKOIN_CGROUP_SLICE": os.environ["HASKOIN_CGROUP_SLICE"]}
                       if os.environ.get("HASKOIN_CGROUP_SLICE") else {}),
                }
                prev = []
                for n in (1, 2, 3):
                    host_run([pk / "repo", "--key", key, "--other-key", "--site", live_site, "--channel",
                              "release", "--add", tmp_cache / f"p{n}", "--url", SITE_URL], env=repo_env)
                    (live_site / "test").mkdir(exist_ok=True)
                    (live_site / "test" / "install-pod").write_bytes((repo / "scripts" / "install-pod").read_bytes())
                    snap = tmp_cache / f"site-{n}"
                    snapshot_site(live_site, snap, prev)
                    prev.append(snap)
                    shutil.rmtree(tmp_cache / f"p{n}")
                shutil.rmtree(live_site)
                shutil.rmtree(home)
                key.unlink()
                (tmp_cache / "meta.json").write_text(json.dumps({"versions": versions, "tags": tags, "ids": ids}))
                if cache_dir.exists():
                    shutil.rmtree(cache_dir)
                tmp_cache.rename(cache_dir)
            finally:
                if tmp_cache.exists():
                    shutil.rmtree(tmp_cache, ignore_errors=True)
        return cache_dir, json.loads(meta_file.read_text())


GUEST_RUN_SH = r"""#!/usr/bin/env bash
source /run/job/inputs/lib.sh

TARGET="__TARGET__"
FAMILY="__FAMILY__"
FEDORA="__FEDORA__"
TAG1="__TAG1__"
TAG2="__TAG2__"
TAG3="__TAG3__"
ID1="__ID1__"
ID2="__ID2__"
ID3="__ID3__"
STOP_AFTER="__STOP_AFTER__"
URL="http://127.0.0.1:18080"
RPC_USER="rpctest"
ADDRESS="mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
[ "$FEDORA" = "1" ] && PM="dnf" || PM="apt-get"

job_diagnostics() {
  podman ps -a || true
  journalctl --no-pager -n 120 -u 'haskoin-store-*' || true
}

start_pkg_server() {
  local snap=${1:-site-1}
  ln -sfn "/run/job/inputs/${snap}" /run/pkg-site
  python3 -c '
import functools, http.server, sys
class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args): pass
h = functools.partial(Quiet, directory=sys.argv[1])
http.server.ThreadingHTTPServer(("127.0.0.1", 18080), h).serve_forever()
' /run/pkg-site > /dev/null 2>&1 &
  JOB_HTTP_PID=$!
  until_ok "local package HTTP server ready" 30 curl -fsS -o /dev/null "${URL}/keys/haskoin-store.asc"
}

switch_site() {
  ln -sfn "/run/job/inputs/$1" /run/pkg-site
}

pkg_name() {
  case "$1" in
    store) echo "haskoin-store-$2" ;;
    node) echo "haskoin-store-bitcoind-$2" ;;
    valkey) echo "haskoin-store-valkey-$2" ;;
    image) echo "haskoin-store-container" ;;
  esac
}

pod_unit() { echo "haskoin-store-$1-pod.service"; }
pod_running() { systemctl is-active --quiet "$(pod_unit "$1")"; }

is_installed() {
  if [ "$FEDORA" = "1" ]; then
    rpm -q "$1" > /dev/null 2>&1
  else
    dpkg-query -W -f '${Status}' "$1" 2>/dev/null | grep -q '^install ok installed'
  fi
}

have_volume() {
  podman volume ls -q | grep -qx "$1"
}

run_script() {
  local flags=$1 out rc=0
  curl -fsS -o /tmp/install-pod "${URL}/test/install-pod"
  curl -fsS -o /tmp/packages.key "${URL}/keys/haskoin-store.asc"
  out=$(HASKOIN_PACKAGES_URL="$URL" HASKOIN_PACKAGES_KEY=/tmp/packages.key \
    bash /tmp/install-pod --no-prompt $flags 2>&1) || rc=$?
  printf '%s\n' "$out"
  SCRIPT_OUT=$out
  return "$rc"
}

mine_blocks() {
  local net=$1 blocks=$2 chain
  [ "$net" = btcreg ] && chain=btc || chain=bch
  podman exec "$(pkg_name node "$net")" "bitcoin-cli-${chain}" \
    -conf="/etc/haskoin/${net}/bitcoin.conf" -datadir=/home/haskoin/.bitcoin \
    generatetoaddress "$blocks" "$ADDRESS" > /dev/null
}

restarts_since() {
  local net=$1 since=$2
  journalctl --no-pager -o cat --since "$since" -u "$(pod_unit "$net")" | grep -c '^Started ' || true
}

check_image_n() {
  local n=$1 tag want got net used
  eval "tag=\$TAG${n}; want=\$ID${n}"
  tag="localhost/haskoin-store:${tag}"
  got=$(podman image inspect -f '{{.Id}}' "$tag")
  [ "$got" = "$want" ] || { echo "$tag has ID $got, expected $want" >&2; return 1; }
  for net in btcreg bchreg; do
    used=$(podman container inspect -f '{{.ImageName}}' "$(pkg_name store "$net")")
    echo "$used" | grep -qF "$tag" || { echo "$net store runs $used, not $tag" >&2; return 1; }
  done
}

step_install() {
  curl -fsS "${URL}/keys/haskoin-store.asc" | head -n 1
  if [ "$FEDORA" = "1" ]; then
    curl -fsSLo /etc/yum.repos.d/haskoin-store.repo "${URL}/keys/haskoin-store.repo"
    dnf install -y haskoin-store-btcreg
  else
    curl -fsSLo /etc/apt/sources.list.d/haskoin-store.sources "${URL}/keys/${FAMILY}-${TARGET}.sources"
    apt-get update && apt-get install -y haskoin-store-btcreg
  fi
  run_script "--networks bchreg"
  local net
  for net in btcreg bchreg; do
    is_installed "$(pkg_name store "$net")" || { echo "$(pkg_name store "$net") not installed" >&2; return 1; }
  done
}

step_start() {
  if [ "$FEDORA" != "1" ]; then
    until_ok "btcreg: the pod runs, with no command" 600 pod_running btcreg
    until_ok "bchreg: the pod runs, with no command" 600 pod_running bchreg
    return 0
  fi
  until_ok "bchreg: the pod runs, the script started it" 600 pod_running bchreg
  ! pod_running btcreg || { echo "btcreg runs after plain dnf install" >&2; return 1; }
  local wb_btc wb_bch
  wb_btc=$(systemctl show -p WantedBy --value "$(pod_unit btcreg)")
  wb_bch=$(systemctl show -p WantedBy --value "$(pod_unit bchreg)")
  [ -z "$wb_btc" ] && echo "$wb_bch" | grep -q "multi-user.target" \
    || { echo "wanted by: btcreg '$wb_btc', bchreg '$wb_bch'" >&2; return 1; }
  mkdir -p /etc/containers/systemd/haskoin-store-btcreg.pod.d
  printf '[Install]\nWantedBy=multi-user.target\n' > /etc/containers/systemd/haskoin-store-btcreg.pod.d/10-boot.conf
  systemctl daemon-reload
  systemctl start haskoin-store-btcreg-pod
  until_ok "btcreg: the pod runs after the three lines" 600 pod_running btcreg
}

step_healthy() {
  until_ok "btcreg: node answers" 900 podman healthcheck run haskoin-store-bitcoind-btcreg
  mine_blocks btcreg 101
  wait_store_at btcreg 3004 101 600
  timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/18444'

  until_ok "bchreg: node answers" 900 podman healthcheck run haskoin-store-bitcoind-bchreg
  mine_blocks bchreg 101
  wait_store_at bchreg 3005 101 600
  timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/18544'
  job_note "IPv4 only: a pod of the machine is on Podman's bridge, which is IPv4 only"
}

step_image_ours() {
  check_image_n 1
}

step_after_reboot() {
  until_ok "btcreg: the pod is back" 600 pod_running btcreg
  wait_store_at btcreg 3004 101 600
  until_ok "bchreg: the pod is back" 600 pod_running bchreg
  wait_store_at bchreg 3005 101 600
}

upgrade_to() {
  local n=$1 how=$2 b_btc b_bch since count old_tag
  b_btc=$(systemctl show -p InvocationID --value "$(pod_unit btcreg)")
  b_bch=$(systemctl show -p InvocationID --value "$(pod_unit bchreg)")
  since=$(date '+%Y-%m-%d %H:%M:%S')
  switch_site "site-${n}"
  if [ "$how" = "pm" ]; then
    if [ "$FEDORA" = "1" ]; then
      dnf upgrade -y --refresh 'haskoin-store*'
    else
      apt-get update && apt-get install -y --only-upgrade 'haskoin-store*'
    fi
  else
    run_script "--networks bchreg"
    if [ "$FEDORA" = "1" ]; then
      dnf upgrade -y --refresh haskoin-store-btcreg
    else
      apt-get install -y --only-upgrade haskoin-store-btcreg haskoin-store-container
    fi
  fi
  until_ok "btcreg: back on new image ($n)" 900 bash -c \
    '[ "$(systemctl show -p InvocationID --value haskoin-store-btcreg-pod.service)" != "$1" ] && systemctl is-active --quiet haskoin-store-btcreg-pod.service' _ "$b_btc"
  until_ok "bchreg: back on new image ($n)" 900 bash -c \
    '[ "$(systemctl show -p InvocationID --value haskoin-store-bchreg-pod.service)" != "$1" ] && systemctl is-active --quiet haskoin-store-bchreg-pod.service' _ "$b_bch"
  count=$(restarts_since btcreg "$since")
  [ "$count" -eq 1 ] || { echo "btcreg started $count times in upgrade $n" >&2; return 1; }
  count=$(restarts_since bchreg "$since")
  [ "$count" -eq 1 ] || { echo "bchreg started $count times in upgrade $n" >&2; return 1; }
  wait_store_at btcreg 3004 101 600
  wait_store_at bchreg 3005 101 600
  check_image_n "$n"
  eval "old_tag=localhost/haskoin-store:\$TAG$((n - 1))"
  until_ok "old image $old_tag is gone" 300 bash -c '! podman image exists "$1"' _ "$old_tag"
}

step_upgrades() {
  upgrade_to 2 pm
  upgrade_to 3 script
}

step_outside() {
  local since gateway vsvc vpkg pw salt digest blocks keys
  since=$(date '+%Y-%m-%d %H:%M:%S')
  $PM remove -y haskoin-store-valkey-btcreg haskoin-store-bitcoind-btcreg
  until_ok "btcreg: pod started again without them" 300 bash -c \
    '[ "$(journalctl --no-pager -o cat --since "$1" -u haskoin-store-btcreg-pod.service | grep -c "^Started " || true)" -ge 1 ]' _ "$since"
  until_ok "btcreg: store says it has no node" 300 bash -c \
    'journalctl --no-pager -o cat --since "$1" -u haskoin-store-btcreg | grep -q "No node was given"' _ "$since"
  gateway=$(podman network inspect podman -f '{{(index .Subnets 0).Gateway}}')
  [ "$FEDORA" = "1" ] && vpkg=valkey vsvc=valkey || vpkg=valkey-server vsvc=valkey-server
  command -v valkey-server > /dev/null 2>&1 || $PM install -y "$vpkg"
  openssl rand -hex 32 > /root/valkey.secret
  printf 'bind 127.0.0.1 -%s\nrequirepass %s\nmaxmemory 2gb\nmaxmemory-policy volatile-lru\nsave ""\nappendonly no\n' \
    "$gateway" "$(cat /root/valkey.secret)" >> /etc/valkey/valkey.conf
  systemctl restart "$vsvc"
  if systemctl is-active --quiet firewalld; then
    firewall-cmd --zone=podman --add-port=6379/tcp --add-port=18443/tcp --add-port=28332/tcp
  fi
  mkdir -p /srv/haskoin/node
  chown 1001:1001 /srv/haskoin/node
  if [ "$FEDORA" = "1" ]; then
    command -v semanage > /dev/null 2>&1 || dnf install -y policycoreutils-python-utils
    semanage fcontext -a -t container_ro_file_t '/srv/haskoin(/.*)?'
    restorecon -R /srv/haskoin
  fi
  pw=$(openssl rand -hex 32)
  salt=$(openssl rand -hex 16)
  digest=$(printf '%s' "$pw" | openssl dgst -sha256 -hmac "$salt" -r | cut -d ' ' -f 1)
  cat > /srv/haskoin/node/bitcoin.conf <<EOF
regtest=1
server=1
disablewallet=0
listen=0
listenonion=0
[regtest]
rpcbind=${gateway}
rpcbind=127.0.0.1
rpcallowip=127.0.0.1
rpcallowip=10.0.0.0/8
rpcauth=${RPC_USER}:${salt}\$${digest}
zmqpubhashblock=tcp://${gateway}:28332
zmqpubsequence=tcp://${gateway}:28332
EOF
  chown 1001:1001 /srv/haskoin/node/bitcoin.conf
  podman run -d --name dp-node --network host --security-opt label=disable --user 1001:1001 \
    -v /srv/haskoin/node:/data "localhost/haskoin-store:${TAG3}" \
    bitcoind-btc -conf=/data/bitcoin.conf -datadir=/data
  local cli="podman exec dp-node bitcoin-cli-btc -regtest -datadir=/data -conf=/data/bitcoin.conf -rpcconnect=127.0.0.1 -rpcuser=${RPC_USER} -rpcpassword=${pw}"
  until_ok "the hand-run node answers" 300 $cli getblockcount
  $cli -named createwallet wallet_name=w descriptors=true || true
  $cli generatetoaddress 101 "$ADDRESS" > /dev/null
  blocks="/srv/haskoin/node/regtest/blocks"
  printf 'http://%s:%s@host.containers.internal:18443/' "$RPC_USER" "$pw" \
    | podman secret create --replace haskoin-store-btcreg-node-rpc -
  printf 'redis://:%s@host.containers.internal:6379' "$(cat /root/valkey.secret)" \
    | podman secret create --replace haskoin-store-btcreg-redis -
  mkdir -p /etc/containers/systemd/haskoin-store-btcreg.container.d
  cat > /etc/containers/systemd/haskoin-store-btcreg.container.d/outside.conf <<EOF
[Unit]
RequiresMountsFor=${blocks}
[Container]
Secret=haskoin-store-btcreg-node-rpc,type=env,target=NODE_RPC
Secret=haskoin-store-btcreg-redis,type=env,target=REDIS_URL
Environment=NODE_BLOCKS=${blocks}
Volume=${blocks}:${blocks}:ro
EOF
  systemctl stop haskoin-store-btcreg-pod.service
  podman volume rm haskoin-store-btcreg
  systemctl daemon-reload
  systemctl start haskoin-store-btcreg-pod.service
  wait_store_at btcreg 3004 101 900
  ! podman exec haskoin-store-btcreg touch "${blocks}/dp-write" 2>/dev/null \
    || { echo "store wrote to node block folder" >&2; return 1; }
  keys=$(valkey-cli -a "$(cat /root/valkey.secret)" --no-auth-warning dbsize | awk '{print $NF}')
  [ "$keys" -gt 0 ] || { echo "machine Valkey has 0 keys" >&2; return 1; }
  podman rm -f dp-node
  rm -f /etc/containers/systemd/haskoin-store-btcreg.container.d/outside.conf
  podman secret rm haskoin-store-btcreg-node-rpc haskoin-store-btcreg-redis
  rm -rf /srv/haskoin
}

step_remove_script() {
  run_script "--remove --networks bchreg"
  echo "$SCRIPT_OUT" | grep -q "bchreg"
  local part v
  for part in store node valkey; do
    ! is_installed "$(pkg_name "$part" bchreg)" || { echo "$(pkg_name "$part" bchreg) still installed" >&2; return 1; }
  done
  for v in haskoin-store-bchreg haskoin-store-bchreg-sockets haskoin-store-bitcoind-bchreg; do
    have_volume "$v" || { echo "volume $v deleted by --remove" >&2; return 1; }
  done
}

whole_again() {
  $PM install -y haskoin-store-btcreg haskoin-store-valkey-btcreg haskoin-store-bitcoind-btcreg
  until_ok "btcreg: pod runs whole" 900 pod_running btcreg
  until_ok "btcreg: node answers" 900 podman healthcheck run haskoin-store-bitcoind-btcreg
}

step_purges() {
  whole_again
  local v
  for v in haskoin-store-btcreg haskoin-store-btcreg-sockets haskoin-store-bitcoind-btcreg; do
    have_volume "$v" || { echo "volume $v missing before purges" >&2; return 1; }
  done
  apt-get purge -y haskoin-store-bitcoind-btcreg
  ! have_volume haskoin-store-bitcoind-btcreg || { echo "node volume still present after purge" >&2; return 1; }
  have_volume haskoin-store-btcreg && have_volume haskoin-store-btcreg-sockets
  until_ok "pod runs without a node" 300 pod_running btcreg
  apt-get purge -y haskoin-store-btcreg
  for v in haskoin-store-btcreg haskoin-store-btcreg-sockets haskoin-store-bitcoind-btcreg; do
    ! have_volume "$v" || { echo "volume $v still present after btcreg purge" >&2; return 1; }
  done
  for v in haskoin-store-bchreg haskoin-store-bchreg-sockets haskoin-store-bitcoind-bchreg; do
    have_volume "$v" || { echo "volume $v of bchreg gone before purge" >&2; return 1; }
  done
  apt-get purge -y haskoin-store-bchreg haskoin-store-bitcoind-bchreg haskoin-store-valkey-bchreg
  for v in haskoin-store-bchreg haskoin-store-bchreg-sockets haskoin-store-bitcoind-bchreg; do
    ! have_volume "$v" || { echo "volume $v still present after bchreg purge" >&2; return 1; }
  done
}

step_fedora_remove() {
  whole_again
  dnf remove -y haskoin-store-btcreg haskoin-store-valkey-btcreg haskoin-store-bitcoind-btcreg
  local v
  for v in haskoin-store-btcreg haskoin-store-btcreg-sockets haskoin-store-bitcoind-btcreg; do
    have_volume "$v" || { echo "volume $v deleted by dnf remove" >&2; return 1; }
  done
  podman volume rm haskoin-store-btcreg haskoin-store-btcreg-sockets haskoin-store-bitcoind-btcreg \
    haskoin-store-bchreg haskoin-store-bchreg-sockets haskoin-store-bitcoind-bchreg
  for v in haskoin-store-btcreg haskoin-store-btcreg-sockets haskoin-store-bitcoind-btcreg \
           haskoin-store-bchreg haskoin-store-bchreg-sockets haskoin-store-bitcoind-bchreg; do
    ! have_volume "$v" || { echo "podman volume rm left $v" >&2; return 1; }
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

job_init "package-vm ${TARGET}"
if [ "$JOB_PHASE" = "1" ]; then
  start_pkg_server site-1
  job_step "1: btcreg by the recipe, bchreg by the script" step_install
  job_step "2: which pods run, and which would at boot" step_start
  job_step "3: healthy at 101 blocks, P2P and API over IPv4" step_healthy
  job_step "4: the image is the checkout's" step_image_ours
  if [ -n "$STOP_AFTER" ] && [ "$STOP_AFTER" -le 6 ]; then
    job_note "stopped after phase 1 (--stop-after $STOP_AFTER)"
    job_finish
  fi
  job_reboot_to 2
fi
if [ "$JOB_PHASE" = "2" ]; then
  job_step "5: a reboot: both pods back" step_after_reboot
  start_pkg_server site-1
  job_step "6: upgrades: the package manager, then the script" step_upgrades
  job_step "7: outside Valkey and node" step_outside
  job_step "8: the script's --remove of bchreg" step_remove_script
  if [ "$FEDORA" = "1" ]; then
    job_step "10: dnf remove, then podman volume rm" step_fedora_remove
    job_step "11: SELinux enforcing, no denial" step_selinux
  else
    job_step "9: purges" step_purges
  fi
  job_finish
fi
"""


class PackageVm:
    def __init__(self, target, repo, cache, keep, cpus, memory, stop_after=None, prefix="package"):
        self.target = target
        self.distro = distro_of(target)
        self.repo = Path(repo)
        self.cache = Path(cache)
        self.keep = keep
        self.cpus = cpus
        self.memory = memory
        self.stop_after = stop_after
        self.fedora = self.distro.key in ("fedora45", "rawhide")
        self.family = "fedora" if self.fedora else ("ubuntu" if self.distro.key in ("resolute", "stonking")
                                                    else "debian")
        self.run = unique_run_dir(cache, f"{prefix}-{self.distro.key}")

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        cache_dir, meta = build_package_sites(self.repo, self.cache)
        if use_cells_backend() and self.distro.key in ("forky", "resolute", "fedora45"):
            import sys
            ws = workspace(self.repo)
            scripts_dir = str(ws / "scripts")
            if scripts_dir not in sys.path:
                sys.path.insert(0, scripts_dir)
            import cells_vm
            image = f"cache:{cells_vm.ensure_test_vm(self.family, top=ws)}"
            seed_iso = None
        else:
            image = ensure_distro_image(self.distro, self.cache)
            seed_iso = make_cloud_init_seed(self.distro, self.run)
        extra = {
            "site-1": cache_dir / "site-1",
            "site-2": cache_dir / "site-2",
            "site-3": cache_dir / "site-3",
        }
        script = (GUEST_RUN_SH
                  .replace("__TARGET__", self.target)
                  .replace("__FAMILY__", self.family)
                  .replace("__FEDORA__", "1" if self.fedora else "0")
                  .replace("__TAG1__", meta["tags"]["1"])
                  .replace("__TAG2__", meta["tags"]["2"])
                  .replace("__TAG3__", meta["tags"]["3"])
                  .replace("__ID1__", meta["ids"]["1"])
                  .replace("__ID2__", meta["ids"]["2"])
                  .replace("__ID3__", meta["ids"]["3"])
                  .replace("__STOP_AFTER__", "" if self.stop_after is None else str(self.stop_after)))
        inputs_iso = stage_inputs(self.run, script, extra)
        return run_vm_job(image, self.run, self.cpus, self.memory, disk_size="80G",
                          seed_iso=seed_iso, inputs_iso=inputs_iso, keep=self.keep,
                          name=f"package-{self.target}")
