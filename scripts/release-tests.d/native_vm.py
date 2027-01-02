"""native-vm: scripts/install-native, run as docs/installing.md says (curl, sudo bash -s -- FLAGS), in a fresh
self-contained VM (cloud-init cidata seed.iso + read-only inputs.iso + uniform run_vm_job; no host SSH, no host HTTP).

    native-vm fedora|ubuntu|debian --nix      the programs from the binary cache, built by Nix
    native-vm fedora|ubuntu|debian --store    a haskoin-store that Stack built in a container of the same distribution,
                                              the node's release archive, and the distribution's Valkey (--binary PATH
                                              skips the build)
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from checks import log, workspace, workspace_flake
from package_bases import distro_of
from vm import DISTROS, cells_bin, ensure_distro_image, file_lock, make_cloud_init_seed, run_vm_job, stage_inputs, unique_run_dir, use_cells_backend

NET = "btcreg"
RAW = "https://raw.githubusercontent.com/jprupp/haskoin-store"
FLAKE = '"$flake#'
BUILD_IMAGES = {
    "fedora": "docker.io/library/fedora:45",
    "ubuntu": "docker.io/library/ubuntu:26.04",
    "debian": "docker.io/library/debian:forky",
}
STORE_LIBS = {
    "fedora": "libsecp256k1 gmp",
    "ubuntu": "libsecp256k1-dev libgmp10",
    "debian": "libsecp256k1-dev libgmp10",
}


def target(name):
    """The Distro of fedora, ubuntu (the LTS) or debian (14, forky)."""
    if name == "debian":
        return distro_of("forky")
    return DISTROS[name]


def _stack_resolver(root):
    for line in (Path(root) / "stack.yaml").read_text().splitlines():
        m = re.match(r"^\s*resolver:\s*(\S+)", line)
        if m:
            return m.group(1)
    raise RuntimeError(f"no resolver in {root}/stack.yaml")


def _stack_packages(root):
    return re.findall(r"^\s*-\s+repos/(\S+)", (Path(root) / "stack.yaml").read_text(), re.M)


def _archive_workspace_src(root, out_tar_gz):
    """Pack committed stack.yaml and every Stack package under repos/ into a compact tar.gz."""
    root = Path(root)
    with tempfile.TemporaryDirectory(prefix="haskoin-src-stage-") as td:
        stage = Path(td) / "src"
        stage.mkdir()
        (stage / "stack.yaml").write_bytes((root / "stack.yaml").read_bytes())
        for pkg in _stack_packages(root):
            dest = stage / "repos" / pkg
            dest.mkdir(parents=True, exist_ok=True)
            arc = subprocess.Popen(["git", "-C", str(root / "repos" / pkg), "archive", "HEAD"],
                                   stdout=subprocess.PIPE)
            subprocess.run(["tar", "-C", str(dest), "-x"], stdin=arc.stdout, check=True)
            if arc.wait():
                raise RuntimeError(f"git archive failed in repos/{pkg}")
        subprocess.run(["tar", "-C", str(stage), "-czf", str(out_tar_gz), "."], check=True)


CELLS_BUILD_STORE_SH = r"""#!/usr/bin/env bash
set -euo pipefail
jobs=${1:?}
mkdir -p /work/src
tar -xzf /run/job/inputs/src.tar.gz -C /work/src

if [ ! -x /opt/ghcup/bin/stack ]; then
  if command -v apt-get > /dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -q
    apt-get install -y --no-install-recommends \
      ca-certificates curl g++ gcc git libc6-dev libgmp-dev libsecp256k1-dev libtinfo6 make perl pkg-config xz-utils zlib1g-dev
  else
    dnf install -y \
      curl findutils gcc gcc-c++ git-core gmp-devel libsecp256k1-devel make ncurses-libs perl pkgconf-pkg-config xz zlib-devel
  fi
  mkdir -p /opt/ghcup/bin
  curl -fsSL https://get.haskellstack.org/ | sh -s -- -d /opt/ghcup/bin -f
  STACK_BIN=/opt/ghcup/bin/stack
else
  STACK_BIN=/opt/ghcup/bin/stack
fi

export STACK_ROOT=/stack-root
mkdir -p "$STACK_ROOT/hooks"
if [ ! -x "$STACK_ROOT/hooks/ghc-install.sh" ]; then
  cat > "$STACK_ROOT/hooks/ghc-install.sh" << 'EOF'
#!/bin/sh
ghc=/opt/ghcup/ghc/$HOOK_GHC_VERSION/bin/ghc
test -x "$ghc" && printf %s "$ghc"
EOF
  chmod 755 "$STACK_ROOT/hooks/ghc-install.sh"
fi

cd /work/src/repos/haskoin-store
"$STACK_BIN" --allow-different-user --work-dir .stack-work-container --jobs "$jobs" \
  build --copy-bins --local-bin-path /job/artifacts haskoin-store:exe:haskoin-store
ldd /job/artifacts/haskoin-store
"""


def _build_binary_cells(repo, name, out, cpus, memory):
    root = workspace(repo)
    resolver = _stack_resolver(root)
    slug = re.sub(r"[^a-z0-9._-]+", "-", resolver.lower()).strip("._-")
    ref = f"haskoin/stack-builder-{name}-{slug}"
    cli = cells_bin()
    r = subprocess.run([cli, "cache", "ls", "--json"], check=True, capture_output=True, text=True)
    refs = {entry["name"] for entry in json.loads(r.stdout).get("refs", [])}
    if ref in refs:
        image = f"cache:{ref}"
        publish = None
    else:
        image = f"oci:{BUILD_IMAGES[name]}"
        publish = ref
    out.mkdir(parents=True, exist_ok=True)
    log(f"\n== cells stack build of {repo} on {name} (image={image})")
    with tempfile.TemporaryDirectory(prefix=f"native-build-{name}-") as td:
        in_dir = Path(td) / "inputs"
        in_dir.mkdir()
        _archive_workspace_src(root, in_dir / "src.tar.gz")
        run_sh = in_dir / "run.sh"
        run_sh.write_text(CELLS_BUILD_STORE_SH)
        run_sh.chmod(0o755)
        helper = Path(repo) / "scripts" / "cells-container"
        cmd = [
            str(helper), "--name", f"native-build-{name}", "--image", image,
            "--vcpus", str(cpus), "--memory-mb", str(int(memory) * 1024), "--disk-gb", "16",
            "--network", "internet", "--timeout", "7200",
            "--inputs-dir", str(in_dir), "--outputs-dir", str(out),
        ]
        if publish:
            cmd += ["--publish-cache", publish]
        cmd += ["--", "/bin/bash", "/run/job/inputs/run.sh", str(cpus)]
        subprocess.run(cmd, check=True)
    binary = out / "haskoin-store"
    binary.chmod(0o755)
    return binary


def _archive_flake_src(root, out_tar_gz):
    """Pack the committed root repo + all committed submodules under a single haskoin/ directory
    using pure git archive (zero local Nix required for tarball+...#haskoin-store)."""
    root = Path(root)
    with tempfile.TemporaryDirectory(prefix="haskoin-flake-stage-") as td:
        stage = Path(td) / "haskoin"
        stage.mkdir()
        arc = subprocess.Popen(["git", "-C", str(root), "archive", "HEAD"], stdout=subprocess.PIPE)
        subprocess.run(["tar", "-C", str(stage), "-x"], stdin=arc.stdout, check=True)
        if arc.wait():
            raise RuntimeError("git archive failed at workspace root")
        sub_out = subprocess.check_output(["git", "-C", str(root), "submodule", "status"], text=True)
        for line in sub_out.splitlines():
            parts = line.split()
            if len(parts) < 2:
                continue
            rel = parts[1]
            dest = stage / rel
            dest.mkdir(parents=True, exist_ok=True)
            sarc = subprocess.Popen(["git", "-C", str(root / rel), "archive", "HEAD"], stdout=subprocess.PIPE)
            subprocess.run(["tar", "-C", str(dest), "-x"], stdin=sarc.stdout, check=True)
            if sarc.wait():
                raise RuntimeError(f"git archive failed in {rel}")
        subprocess.run(["tar", "-C", str(td), "--mode=u+w", "-czf", str(out_tar_gz), "haskoin"], check=True)


def build_binary(repo, name, out, cache, cpus, memory):
    """haskoin-store built by Stack in a cached cells VM (or reused from stack-build / suite-ubuntu)."""
    if use_cells_backend():
        import sys
        ws = workspace(repo)
        scripts_dir = str(ws / "scripts")
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        import cells_vm
        reused = cells_vm.cached_store_binary(name, top=ws)
        if reused is not None:
            log(f"== reusing pre-built {name} haskoin-store binary: {reused}")
            out.mkdir(parents=True, exist_ok=True)
            dst = out / "haskoin-store"
            shutil.copy2(reused, dst)
            dst.chmod(0o755)
            return dst
        return cells_vm.build_native_store_vm(name, out, cpus=cpus, memory=max(8, memory), top=ws)
    root = workspace(repo)
    stack_root = cache / f"stack-{name}"
    stack_root.mkdir(parents=True, exist_ok=True)
    out.mkdir(parents=True, exist_ok=True)
    ghcup = Path.home() / ".ghcup"
    log(f"\n== stack build of {repo} on {name} (an hour or more when the snapshot is not built)")
    script = Path(__file__).resolve().parent / "in-container" / "build-store"
    cgroup_arg = (["--cgroup-parent", os.environ["HASKOIN_CGROUP_SLICE"]]
                  if os.environ.get("HASKOIN_CGROUP_SLICE") else [])
    with file_lock(cache / "native-store-build.lock"), file_lock(cache / f"stack-{name}.lock"):
        subprocess.run(["podman", "run", "--rm", "--init", *cgroup_arg, "--security-opt", "label=disable",
                        f"--cpus={cpus}", f"--memory={memory}g",
                        "-v", f"{root}:/src:O", "-v", f"{ghcup}:{ghcup}:ro", "-v", f"{stack_root}:/stack-root",
                        "-v", f"{out}:/out", "-v", f"{script}:/build-store:ro", "-e", f"GHCUP={ghcup}",
                        BUILD_IMAGES[name], "bash", "/build-store", str(cpus)], check=True)
    return out / "haskoin-store"


GUEST_RUN_SH = r"""#!/usr/bin/env bash
source /job/inputs/lib.sh
# Source /run/job/inputs via absolute path
NAME="__NAME__"
HOW="__HOW__"
ALLOW_COMPILE="__ALLOW_COMPILE__"
STORE_LIBS="__STORE_LIBS__"
NET=btcreg
PORT=3004
RAW="https://raw.githubusercontent.com/jprupp/haskoin-store"
CACHE_KEY_NAME="packages.haskoin.com-1"
CACHE_URL="https://packages.haskoin.com/nix"
UNITS=(haskoin-btcreg-store haskoin-btcreg-valkey haskoin-btcreg-node)

job_diagnostics() {
  systemctl status --no-pager 'haskoin*' nix-daemon || true
  journalctl --no-pager -n 100 -u 'haskoin*' || true
  journalctl --no-pager -n 30 -u nix-daemon || true
  if [ "$NAME" = "fedora" ]; then
    ls -ldZ /nix/store /usr/local/bin/* 2>&1 | head || true
    ausearch -m avc -ts boot 2>&1 | tail -40 || true
  fi
  ls -l /nix/var/nix/profiles 2>&1 || true
}

start_site() {
  rm -rf /tmp/native-site
  mkdir -p /tmp/native-site
  cp -a /run/job/inputs/site/. /tmp/native-site/
  job_http_start /tmp/native-site
  URL="http://127.0.0.1:${JOB_HTTP_PORT}"
  if [ -d /tmp/native-site/archives ] && [ -f /tmp/native-site/raw/local/native/versions ]; then
    sed -i "s|^btc from .*|btc from ${URL}/archives|" /tmp/native-site/raw/local/native/versions
  fi
  if [ -d /tmp/native-site/nix-cache/repo ] && [ -f /tmp/native-site/nix-cache/pubkey ] && [ -f /tmp/native-site/raw/local/native/nix-cache ]; then
    local pubkey
    pubkey=$(cat /tmp/native-site/nix-cache/pubkey)
    sed -i "s|^url  *\(.*\)|url  \1 ${URL}/nix-cache/repo|" /tmp/native-site/raw/local/native/nix-cache
    sed -i "s|^key  *\(.*\)|key  \1 ${pubkey}|" /tmp/native-site/raw/local/native/nix-cache
  fi
}

run_installer() {
  local flags=$1
  curl -fsSL "${URL}/raw/local/scripts/install-native" \
    | sed -e "s|raw=${RAW}|raw=${URL}/raw|" -e "s|\"\$flake#|\"tarball+${URL}/src.tar.gz#|" \
    | bash -s -- --networks "$NET" $flags
}

blocks_height() {
  local text
  text=$(curl -s --max-time 10 "http://127.0.0.1:${PORT}/health" 2>/dev/null || true)
  [ -n "$text" ] || return 1
  echo "$text" | jq -er 'select(.ok == true) | (.checks[] | select(.type == "blocks") | .data.blocks)' 2>/dev/null
}

wait_healthy_101() {
  until_ok "/health says ok at height 101" 300 bash -c '
    h=$(curl -s --max-time 10 "http://127.0.0.1:3004/health" 2>/dev/null \
      | jq -er "select(.ok == true) | (.checks[] | select(.type == \"blocks\") | .data.blocks)" 2>/dev/null || true)
    [ "$h" = "101" ]
  '
}

step_prepare() {
  if ! command -v jq > /dev/null 2>&1 || ! command -v curl > /dev/null 2>&1; then
    if [ "$NAME" = "fedora" ]; then
      dnf install -y jq curl
    else
      apt-get update -q && apt-get install -y curl jq
    fi
  fi
  local got
  got=$(curl -fsSL "${URL}/raw/local/scripts/install-native" | grep -c "raw=${RAW}\|\"\$flake#")
  [ "$got" -ge 2 ] || { echo "cannot fetch installer from local HTTP server" >&2; return 1; }
  if [ "$HOW" = "store" ]; then
    install -d /tmp/store-bin
    cp /run/job/inputs/store-bin/haskoin-store /tmp/store-bin/haskoin-store
    chmod 755 /tmp/store-bin/haskoin-store
    local missing
    missing=$(ldd /tmp/store-bin/haskoin-store | grep 'not found' || true)
    if [ -n "$missing" ]; then
      if [ "$NAME" = "fedora" ]; then
        dnf install -y $STORE_LIBS
      else
        apt-get update -q && apt-get install -y $STORE_LIBS
      fi
      missing=$(ldd /tmp/store-bin/haskoin-store | grep 'not found' || true)
    fi
    [ -z "$missing" ] || { echo "missing libs: $missing" >&2; return 1; }
  fi
}

step_install() {
  local flags out mine_cmd cli
  if [ "$HOW" = "nix" ]; then
    flags="--nix"
  else
    flags="--store /tmp/store-bin/haskoin-store"
  fi
  date +%H:%M:%S > "$JOB_STATE/since"
  out=$(run_installer "--version local $flags" 2>&1) || {
    printf '%s\n' "$out"
    systemctl status --no-pager 'haskoin*' || true
    return 1
  }
  printf '%s\n' "$out"
  echo "$out" | grep -q "haskoin-${NET}.target" || { echo "summary does not name target" >&2; return 1; }
  mine_cmd=$(printf '%s\n' "$out" | python3 -c '
import re, sys
t = sys.stdin.read()
m = re.search(r"(sudo -u haskoin-store (\S+) -datadir=\S+ \\\n\s*generatetoaddress 101 \S+)", t)
if not m:
    sys.exit(1)
print(m.group(1).replace("\\\n", " "))
print(m.group(2))
') || { echo "installer printed no regtest command" >&2; return 1; }
  printf '%s\n' "$mine_cmd" | sed -n '1p' > "$JOB_STATE/mine"
  printf '%s\n' "$mine_cmd" | sed -n '2p' > "$JOB_STATE/cli"
  echo "  its regtest command: $(cat "$JOB_STATE/mine")"
}

step_downloaded() {
  local profile line sigs compiled=()
  for profile in haskoin-store haskoin-bitcoind; do
    line=$(nix --extra-experimental-features nix-command path-info --sigs \
      "$(readlink -f "/nix/var/nix/profiles/${profile}")")
    echo "  $line"
    sigs="${line#*$'\t'}"
    if echo " $sigs " | grep -q " ultimate " || ! echo " $sigs " | grep -q " ${CACHE_KEY_NAME}:"; then
      compiled+=("${profile} (${line%%$'\t'*})")
    fi
  done
  if [ ${#compiled[@]} -gt 0 ]; then
    local text="compiled, not downloaded from the binary cache: ${compiled[*]}"
    if ! curl -fsS --max-time 30 -o /dev/null "${CACHE_URL}/nix-cache-info"; then
      job_note "$text (${CACHE_URL} cannot be reached)"
    elif [ "$ALLOW_COMPILE" = "1" ]; then
      job_note "$text (--allow-compile)"
    else
      echo "$text" >&2
      return 1
    fi
  fi
}

step_blocks() {
  local cli mine
  cli=$(cat "$JOB_STATE/cli")
  mine=$(cat "$JOB_STATE/mine")
  until_ok "the node answers" 300 sudo -u haskoin-store "$cli" \
    -datadir="/var/lib/haskoin-store/${NET}/.bitcoin" getblockchaininfo
  bash -c "$mine" > /dev/null
  wait_healthy_101
}

step_after_reboot() {
  local names=() u
  for u in "${UNITS[@]}"; do names+=("${u}.service"); done
  systemctl is-enabled "haskoin-${NET}.target" "${names[@]}"
  until_ok "the three services are active" 300 systemctl is-active "${names[@]}"
  wait_healthy_101
}

step_again() {
  local names=() u before after out
  for u in "${UNITS[@]}"; do names+=("${u}.service"); done
  before=$(systemctl show -p InvocationID "${names[@]}")
  out=$(run_installer "--version local" 2>&1)
  printf '%s\n' "$out"
  echo "$out" | grep -q "${NET}: unchanged" || { echo "second run did not say unchanged" >&2; return 1; }
  after=$(systemctl show -p InvocationID "${names[@]}")
  [ "$before" = "$after" ] || { echo "second run restarted a service" >&2; return 1; }
  [ "$(blocks_height)" = "101" ] || { echo "/health not ok at 101" >&2; return 1; }
}

step_remove() {
  run_installer "--remove"
  local left
  left=$(
    systemctl list-units --all --no-legend 'haskoin*'
    systemctl list-unit-files --no-legend 'haskoin*'
    ls /etc/systemd/system | grep haskoin || true
    ls -d /nix/var/nix/profiles/haskoin* /usr/local/bin/bitcoin* 2>/dev/null || true
  )
  left=$(echo "$left" | sed '/^[[:space:]]*$/d')
  [ -z "$left" ] || { echo "left after removal: $left" >&2; return 1; }
  test -d "/var/lib/haskoin-store/${NET}"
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

job_init "native-vm ${NAME} --${HOW}"
start_site
if [ "$JOB_PHASE" = "1" ]; then
  job_step "tools of the machine" step_prepare
  job_step "install-native --${HOW}" step_install
  if [ "$HOW" = "nix" ]; then
    job_step "the store and the node came from the binary cache, not compiled" step_downloaded
  fi
  job_step "101 blocks, with the command it prints: /health ok at height 101" step_blocks
  job_reboot_to 2
fi
if [ "$JOB_PHASE" = "2" ]; then
  job_step "reboot: the services are back, /health ok" step_after_reboot
  job_step "install-native again: unchanged, /health ok" step_again
  job_step "install-native --remove: no unit, no program, the data kept" step_remove
  if [ "$NAME" = "fedora" ]; then
    job_step "SELinux enforcing, no denial" step_selinux
  fi
  job_finish
fi
"""


class NativeVm:
    def __init__(self, distro, how, repo, cache, keep, cpus, memory, binary=None, allow_compile=False):
        self.name = distro
        self.distro = target(distro)
        self.how = how
        self.repo = Path(repo)
        self.cache = Path(cache)
        self.keep = keep
        self.cpus = cpus
        self.memory = memory
        self.binary = Path(binary) if binary else None
        self.allow_compile = allow_compile
        self.run = unique_run_dir(cache, f"native-{distro}-{how}")

    def _ensure_cached_btc_archive(self, versions_path):
        fields = {}
        for line in versions_path.read_text().splitlines():
            parts = line.split()
            if len(parts) == 3 and parts[0] == "btc":
                fields[parts[1]] = parts[2]
        archive = fields.get("archive")
        base_url = fields.get("from")
        expected = fields.get("sha256")
        if not (archive and base_url and expected):
            return None
        arch_dir = self.cache / "archives"
        arch_dir.mkdir(parents=True, exist_ok=True)
        dest = arch_dir / archive
        with file_lock(arch_dir / f"{archive}.lock"):
            if dest.is_file():
                got = hashlib.sha256(dest.read_bytes()).hexdigest()
                if got == expected:
                    return dest
                dest.unlink(missing_ok=True)
            tmp = dest.with_suffix(".tmp")
            log(f"== caching verified node archive {archive}...")
            subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", str(tmp), f"{base_url}/{archive}"], check=True)
            got = hashlib.sha256(tmp.read_bytes()).hexdigest()
            if got != expected:
                tmp.unlink(missing_ok=True)
                raise RuntimeError(f"SHA-256 mismatch for {archive}: got {got}, expected {expected}")
            tmp.rename(dest)
        return dest

    def prepare_site(self):
        site = self.run / "site"
        raw = site / "raw" / "local"
        raw.mkdir(parents=True, exist_ok=True)
        archive = subprocess.Popen(["git", "-C", str(self.repo), "archive", "HEAD", "native",
                                    "scripts/install-native"], stdout=subprocess.PIPE)
        subprocess.run(["tar", "-C", str(raw), "-x"], stdin=archive.stdout, check=True)
        if archive.wait():
            raise RuntimeError("git archive failed")
        if self.how == "store":
            cached_arch = self._ensure_cached_btc_archive(raw / "native" / "versions")
            if cached_arch is not None:
                arch_dst = site / "archives" / cached_arch.name
                arch_dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(cached_arch, arch_dst)
        if self.how == "nix":
            _archive_flake_src(workspace(self.repo), site / "src.tar.gz")
            if self.allow_compile and use_cells_backend():
                import sys
                ws = workspace(self.repo)
                scripts_dir = str(ws / "scripts")
                if scripts_dir not in sys.path:
                    sys.path.insert(0, scripts_dir)
                import cells_vm
                local_cache = cells_vm.cached_nix_store_cache(top=ws)
                if local_cache is not None:
                    log(f"== staging local Nix store cache: {local_cache}")
                    shutil.copytree(local_cache, site / "nix-cache", symlinks=True)
        text = (raw / "scripts" / "install-native").read_text()
        for old in (f"raw={RAW}", FLAKE):
            if old not in text:
                raise RuntimeError(f"install-native no longer has {old!r}: change native_vm.py with the script")
        return site

    def main(self):
        self.run.mkdir(parents=True, exist_ok=True)
        site = self.prepare_site()
        extra = {"site": site}
        if self.how == "store":
            if self.binary is None:
                self.binary = build_binary(self.repo, self.name, self.run / "bin", self.cache,
                                           self.cpus, self.memory)
            extra["store-bin/haskoin-store"] = self.binary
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
                  .replace("source /job/inputs/lib.sh", "source /run/job/inputs/lib.sh")
                  .replace("__NAME__", self.name)
                  .replace("__HOW__", self.how)
                  .replace("__ALLOW_COMPILE__", "1" if self.allow_compile else "0")
                  .replace("__STORE_LIBS__", STORE_LIBS[self.name]))
        inputs_iso = stage_inputs(self.run, script, extra)
        return run_vm_job(image, self.run, self.cpus, self.memory, disk_size="80G",
                          seed_iso=seed_iso, inputs_iso=inputs_iso, timeout=14400, keep=self.keep,
                          name=f"native-{self.name}-{self.how}")
