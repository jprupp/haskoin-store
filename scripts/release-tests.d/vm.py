"""A fresh self-contained virtual machine of a Linux distribution, for the tests of
scripts/release-tests: its cloud image, verified against the checksum that the
distribution publishes, a copy-on-write overlay disk, a standard CD-ROM seed ISO
(cloud-init cidata, CoreOS config-2, or MicroOS COMBUSTION), an optional read-only
inputs ISO (LABEL=JOB_INPUTS), and plain QEMU/KVM streaming test output over a
virtio-serial port (job.log).

No host SSH, no host HTTP server, no QEMU -fw_cfg, and no host-side reboot
orchestration: the guest's cells-job.service runs all phases across reboots
and powers off cleanly after emitting HASKOIN_JOB_EXIT=0|1.

Only the base images are kept between runs, in CACHE/images. Everything else of
a run (the overlay disk, ISOs, job.toml, job.log, console.log) lives in a folder
of its own under CACHE/runs, deleted at the end unless --keep is given.
"""

import contextlib
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from dataclasses import dataclass
from pathlib import Path

from bases import APPLIANCES, ROLLING, name_of, read_table

GUEST_LIB = Path(__file__).resolve().parent / "guest" / "lib.sh"

GUEST_BOOT_SH = """#!/usr/bin/env bash
set -euo pipefail
mkdir -p /run/job/inputs
if ! mountpoint -q /run/job/inputs; then
  for _ in $(seq 1 30); do
    if [ -e /dev/disk/by-label/JOB_INPUTS ]; then
      mount -o ro /dev/disk/by-label/JOB_INPUTS /run/job/inputs
      break
    fi
    sleep 0.5
  done
fi
exec bash /run/job/inputs/run.sh
"""

GUEST_SERVICE = """[Unit]
Description=Haskoin self-contained VM test job
After=network-online.target cloud-final.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash /usr/local/libexec/cells-job-boot
StandardOutput=journal+console
StandardError=journal+console
TimeoutStartSec=0

[Install]
WantedBy=cloud-init.target
"""


@dataclass
class Distro:
    key: str
    name: str
    url: str
    sums: str
    # the hash function of the published checksums
    algo: str
    # whether cloud-init reads apt's package lists at the first boot
    apt: bool
    # openSUSE: zypper, and cloud-init adds sudo (the minimal image has none)
    zypper: bool = False


def from_table():
    """fedora, ubuntu (the LTS) and ubuntu-latest: the three bases of
    suite-bases, which follow the distributions (bases.py); and the rolling
    ones, tumbleweed and microos, at their one address."""
    table = read_table()
    keys = {"fedora": "fedora", "ubuntu-lts": "ubuntu", "ubuntu-latest": "ubuntu-latest"}
    found = {key: Distro(key, name_of(role, table[role].version), table[role].url, table[role].sums,
                         table[role].algo, role != "fedora")
             for role, key in keys.items()}
    for key, (name, image) in ROLLING.items():
        found[key] = Distro(key, name, APPLIANCES + image, APPLIANCES + image + ".sha256", "sha256", False,
                            zypper=key == "tumbleweed")
    return found


DISTROS = from_table()


def log(message):
    print(message, flush=True)


def file_hash(path, algo):
    h = hashlib.new(algo)
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def published_hash(distro):
    """The checksum of the image in the distribution's list: the line that
    names the file, whatever its format."""
    text = subprocess.run(
        ["curl", "-sSfL", "--retry", "3", "--retry-delay", "5", "--retry-all-errors", distro.sums],
        check=True, capture_output=True, text=True,
    ).stdout
    name = distro.url.rsplit("/", 1)[1]
    width = hashlib.new(distro.algo).digest_size * 2
    for line in text.splitlines():
        words = line.replace("(", " ").replace(")", " ").replace("*", " ").split()
        if name in words:
            for w in words:
                if len(w) == width and all(c in "0123456789abcdef" for c in w):
                    return w
    raise RuntimeError(f"{distro.sums} names no checksum of {name}")


@contextlib.contextmanager
def file_lock(path):
    """Advisory exclusive lock on path, shared across processes and workspaces."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(f, fcntl.LOCK_UN)


def unique_run_dir(cache, prefix):
    """A run folder under CACHE/runs that cannot collide with another process started in the same second."""
    runs = Path(cache) / "runs"
    runs.mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix=f"{prefix}-{time.strftime('%Y%m%d-%H%M%S')}-", dir=runs))


def fetch_image(distro, cache):
    """The cloud image, verified: a cached one is used only while it matches the published checksum."""
    images = Path(cache) / "images"
    images.mkdir(parents=True, exist_ok=True)
    path = images / distro.url.rsplit("/", 1)[1]
    want = published_hash(distro)
    with file_lock(images / (path.name + ".lock")):
        if path.exists() and file_hash(path, distro.algo) == want:
            log(f"image {path.name}: cached, {distro.algo} as published")
            return path
        log(f"downloading {distro.url}")
        part = path.with_suffix(path.suffix + ".part")
        subprocess.run(["curl", "-sSfL", "--retry", "5", "--retry-all-errors", "-C", "-",
                        "-o", str(part), distro.url], check=True)
        got = file_hash(part, distro.algo)
        if got != want:
            part.unlink()
            raise RuntimeError(f"{path.name}: {distro.algo} {got}, published {want}")
        part.rename(path)
        log(f"image {path.name}: {distro.algo} as published")
        return path


def die_with_parent():
    """In the child, before QEMU starts: the kernel sends it SIGTERM when this script ends."""
    import ctypes
    import signal
    ctypes.CDLL(None, use_errno=True).prctl(1, signal.SIGTERM)


def make_iso(src_dir, iso_path, volid):
    """Build a read-only RockRidge/Joliet ISO9660 image with volume label volid."""
    args = ["-quiet", "-output", str(iso_path), "-volid", volid, "-r", "-J", str(src_dir)]
    for tool in ("genisoimage", "mkisofs", "xorrisofs"):
        if shutil.which(tool):
            subprocess.run([tool, *args], check=True)
            return Path(iso_path)
    if shutil.which("nix"):
        subprocess.run(["nix", "shell", "nixpkgs#cdrkit", "--command", "genisoimage", *args], check=True)
        return Path(iso_path)
    raise FileNotFoundError("no genisoimage, mkisofs, xorrisofs, or nix on PATH")


def make_cloud_init_seed(distro, run_dir):
    """Standard cidata seed.iso that installs tester, package-manager defaults, and cells-job.service."""
    boot_lines = "\n".join("      " + line for line in GUEST_BOOT_SH.splitlines())
    svc_lines = "\n".join("      " + line for line in GUEST_SERVICE.splitlines())
    lines = [
        "#cloud-config",
        "users:",
        "  - name: tester",
        "    shell: /bin/bash",
        "    sudo: ALL=(ALL) NOPASSWD:ALL",
        "ssh_pwauth: false",
        "write_files:",
        "  - path: /usr/local/libexec/cells-job-boot",
        "    permissions: '0755'",
        "    content: |",
        boot_lines,
        "  - path: /etc/systemd/system/cells-job.service",
        "    permissions: '0644'",
        "    content: |",
        svc_lines,
    ]
    if distro.apt:
        lines += [
            "  - path: /etc/apt/apt.conf.d/90release-tests",
            "    content: |",
            '      APT::Get::Assume-Yes "true";',
            '      DPkg::Lock::Timeout "600";',
            "package_update: true",
        ]
    elif distro.zypper:
        lines += [
            "  - path: /etc/release-tests",
            "    content: zypper",
            "package_update: false",
            "packages:",
            "  - sudo",
        ]
    else:
        lines += [
            "  - path: /etc/dnf/dnf.conf",
            "    append: true",
            "    content: |",
            "      assumeyes=True",
        ]
    lines += [
        "runcmd:",
        "  - systemctl daemon-reload",
        "  - systemctl enable cells-job.service",
        "  - systemctl start --no-block cells-job.service",
    ]
    seed = Path(run_dir) / "cloud-init"
    seed.mkdir(parents=True, exist_ok=True)
    (seed / "user-data").write_text("\n".join(lines) + "\n")
    (seed / "meta-data").write_text(
        f"instance-id: release-tests-{distro.key}\nlocal-hostname: haskoin-{distro.key}\n"
    )
    return make_iso(seed, Path(run_dir) / "seed.iso", "cidata")


def stage_inputs(run_dir, run_sh, extra_files=None):
    """Create inputs/ with lib.sh, run.sh, and optional extra files, then pack inputs.iso (LABEL=JOB_INPUTS)."""
    inputs = Path(run_dir) / "inputs"
    inputs.mkdir(parents=True, exist_ok=True)
    shutil.copy2(GUEST_LIB, inputs / "lib.sh")
    script = inputs / "run.sh"
    script.write_text(run_sh)
    script.chmod(0o755)
    for rel, src in (extra_files or {}).items():
        dst = inputs / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        src_path = Path(src)
        if src_path.is_dir():
            shutil.copytree(src_path, dst, symlinks=True)
        else:
            shutil.copy2(src_path, dst)
    return make_iso(inputs, Path(run_dir) / "inputs.iso", "JOB_INPUTS")


def write_job_toml(bundle_dir, cpus, memory, disk_gb, image_from, seed_iso=None, inputs_iso=None,
                   timeout=5400, network="internet", min_vcpus=None, avoid_production=None,
                   outputs_enabled=False, publish_cache=None, priority=None):
    """Write a cells-compatible job.toml manifest (docs/cells.md) for this VM job."""
    if min_vcpus is None:
        min_vcpus = min(2, int(cpus))
    if priority is None:
        raw_prio = os.environ.get("HASKOIN_CELLS_PRIORITY", "").strip()
        priority = int(raw_prio) if raw_prio.isdigit() else 50
    if avoid_production is None:
        avoid_production = os.environ.get("HASKOIN_CELLS_AVOID_PRODUCTION", "prefer").strip()
    if avoid_production in ("true", "True", True):
        avoid_line = "avoid_production = true"
    elif avoid_production in ("false", "False", False):
        avoid_line = "avoid_production = false"
    else:
        avoid_line = f'avoid_production = "{avoid_production}"'
    lines = [
        "[job]",
        'project = "haskoin"',
        f"priority = {int(priority)}",
        f"timeout_sec = {int(timeout)}",
        "boot_timeout_sec = 300",
        "max_preemptions = 3",
        "",
        "[resources]",
        f"vcpus = {int(cpus)}",
        f"min_vcpus = {int(min_vcpus)}",
        f"memory_mb = {int(memory) * 1024}",
        f"disk_gb = {int(disk_gb)}",
        "",
        "[requirements]",
        'runtime = "vm"',
        'need = ["kvm"]',
        avoid_line,
        "",
        "[image]",
        f'from = "{image_from}"',
        "",
        "[vm]",
    ]
    if seed_iso:
        lines.append(f'seed_iso = "{seed_iso}"')
    if inputs_iso:
        lines.append(f'inputs_iso = "{inputs_iso}"')
    lines.append(f'network = "{network}"')
    lines.append('firmware = "bios"')
    if outputs_enabled:
        lines += ["", "[outputs]", "enabled = true"]
    if publish_cache:
        lines += ["", "[cache]", f'publish = "{publish_cache}"']
    (Path(bundle_dir) / "job.toml").write_text("\n".join(lines) + "\n")


def cells_bin():
    found = shutil.which("cells")
    if found:
        return found
    candidate = Path.home() / ".local" / "bin" / "cells"
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return str(candidate)
    raise RuntimeError("cells CLI was not found on PATH or ~/.local/bin")


def cells_image_ref(base_image):
    stem = Path(base_image).stem.lower()
    slug = re.sub(r"[^a-z0-9._-]+", "-", stem).strip("._-") or "image"
    return f"haskoin/{slug}"


def cells_cache_refs():
    """Return the set of cached layer names currently registered on the cells hub."""
    cli = cells_bin()
    last = None
    for attempt in range(4):
        r = subprocess.run([cli, "cache", "ls", "--json"], capture_output=True, text=True)
        if r.returncode == 0:
            return {entry["name"] for entry in json.loads(r.stdout).get("refs", [])}
        last = r
        time.sleep(0.5 * (attempt + 1))
    raise subprocess.CalledProcessError(last.returncode, last.args, last.stdout, last.stderr)


def ensure_distro_image(distro, cache):
    """Return a cache:<ref> string if the distro image is already cached in cells (avoiding any host
    download on the client), otherwise download & verify locally (and import when using cells)."""
    if use_cells_backend():
        ref = cells_image_ref(distro.url.rsplit("/", 1)[1])
        if ref in cells_cache_refs():
            log(f"image {ref}: cached in cells")
            return f"cache:{ref}"
    return fetch_image(distro, cache)


def use_cells_backend():
    return os.environ.get("HASKOIN_VM_BACKEND", "cells").strip().lower() != "local"


def ensure_cells_image(base_image, lock_dir):
    """Ensure base_image is imported into the cells hub cache and return its cache ref."""
    if isinstance(base_image, str) and base_image.startswith("cache:"):
        return base_image[len("cache:"):]
    ref = cells_image_ref(base_image)
    cli = cells_bin()
    lock_dir = Path(lock_dir)
    lock_dir.mkdir(parents=True, exist_ok=True)
    with file_lock(lock_dir / "cells-cache-import.lock"):
        if ref not in cells_cache_refs():
            log(f"cells cache import {ref} ({Path(base_image).name})...")
            subprocess.run([cli, "cache", "import", ref, str(base_image)], check=True)
    return ref


def _place_bundle_file(src, dst):
    """Put src into bundle dst as a regular file inside the bundle (hardlink if same fs, else copy)."""
    src, dst = Path(src), Path(dst)
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists():
        dst.unlink()
    try:
        os.link(src, dst)
    except OSError:
        subprocess.run(["cp", "--reflink=auto", str(src), str(dst)], check=True)


_ACTIVE_LOCK = threading.Lock()
_ACTIVE_JOBS = {}  # job_id -> (cli, proc)
_SIGNALS_INSTALLED = False


def cancel_active_cells_jobs():
    """Cancel every in-flight cells job submitted by this process (including worker threads)."""
    with _ACTIVE_LOCK:
        items = list(_ACTIVE_JOBS.items())
    for jid, (cli, proc) in items:
        try:
            subprocess.run([cli, "cancel", jid], capture_output=True, text=True, timeout=15)
        except Exception:
            pass
        if proc is not None and proc.poll() is None:
            try:
                proc.terminate()
            except Exception:
                pass


def install_cells_signal_handlers():
    """Ensure SIGTERM/SIGHUP/SIGINT cancel all active cells jobs, even those from ThreadPoolExecutor."""
    global _SIGNALS_INSTALLED
    if _SIGNALS_INSTALLED or threading.current_thread() is not threading.main_thread():
        return
    _SIGNALS_INSTALLED = True

    def _on_signal(signum, _frame):
        cancel_active_cells_jobs()
        raise SystemExit(128 + signum)

    for sig in (signal.SIGTERM, signal.SIGHUP):
        try:
            signal.signal(sig, _on_signal)
        except (ValueError, OSError):
            pass


def run_vm_job_cells(base_image, run_dir, cpus, memory, disk_size="80G", seed_iso=None, inputs_iso=None,
                     timeout=5400, keep=False, name="vm-job", cache_image=True, network="internet",
                     min_vcpus=None, avoid_production=None, outputs_dir=None, publish_cache=None,
                     priority=None):
    """Submit a uniform self-contained VM bundle to the fleet cells runner, stream job.log, and wait."""
    cli = cells_bin()
    run = Path(run_dir)
    bundle = run / "bundle"
    inputs_dir = bundle / "inputs"
    inputs_dir.mkdir(parents=True, exist_ok=True)
    disk_gb = int(str(disk_size).rstrip("Gg"))
    if isinstance(base_image, str) and base_image.startswith("cache:"):
        image_from = base_image
    elif cache_image:
        ref = ensure_cells_image(base_image, run.parent.parent / "images")
        image_from = f"cache:{ref}"
    else:
        img_name = Path(base_image).name
        _place_bundle_file(base_image, inputs_dir / img_name)
        image_from = f"inputs/{img_name}"
    seed_rel = None
    if seed_iso:
        _place_bundle_file(seed_iso, inputs_dir / "seed.iso")
        seed_rel = "inputs/seed.iso"
    inputs_rel = None
    if inputs_iso:
        _place_bundle_file(inputs_iso, inputs_dir / "inputs.iso")
        inputs_rel = "inputs/inputs.iso"
    write_job_toml(bundle, cpus, memory, disk_gb, image_from, seed_iso=seed_rel, inputs_iso=inputs_rel,
                   timeout=timeout, network=network, min_vcpus=min_vcpus,
                   avoid_production=avoid_production, outputs_enabled=bool(outputs_dir),
                   publish_cache=publish_cache, priority=priority)
    slug = re.sub(r"[^a-z0-9._-]+", "-", name.lower()).strip("._-") or "vm"
    job_id = f"haskoin-{slug[:34]}-{int(time.time())}-{uuid.uuid4().hex[:6]}"[:64].rstrip("._-")
    extra_desc = ""
    if publish_cache:
        extra_desc += f", publish={publish_cache}"
    if outputs_dir:
        extra_desc += ", outputs=yes"
    install_cells_signal_handlers()
    log(f"cells submit {job_id} (image={image_from}, vcpus={cpus}, mem={memory}G, net={network}{extra_desc})")
    proc = None
    cancelled = False

    def cancel_remote():
        nonlocal cancelled
        if cancelled:
            return
        cancelled = True
        subprocess.run([cli, "cancel", job_id], capture_output=True, text=True)

    t0 = time.monotonic()
    try:
        rc = 1
        for attempt in range(3):
            proc = subprocess.Popen(
                [cli, "submit", str(bundle), "--job-id", job_id, "--wait", "--follow"],
                stdin=subprocess.DEVNULL,
            )
            with _ACTIVE_LOCK:
                _ACTIVE_JOBS[job_id] = (cli, proc)
            try:
                rc = proc.wait()
            finally:
                with _ACTIVE_LOCK:
                    _ACTIVE_JOBS.pop(job_id, None)
            if rc != 255 or attempt == 2:
                break
            # Retry transient SSH transport failures (e.g. MaxStartups burst) with a fresh ID.
            time.sleep(2 + attempt * 3)
            job_id = f"haskoin-{slug[:34]}-{int(time.time())}-{uuid.uuid4().hex[:6]}"[:64].rstrip("._-")
        elapsed = round(time.monotonic() - t0)
        st = subprocess.run([cli, "status", job_id, "--json"], capture_output=True, text=True)
        if st.returncode == 0:
            try:
                info = json.loads(st.stdout)
                log(f"cells job {job_id}: state={info.get('state')} exit={info.get('exit_code')} "
                    f"host={info.get('host') or '-'} reason={info.get('reason') or '-'} wall={elapsed}s")
            except json.JSONDecodeError:
                pass
        if rc == 0 and outputs_dir:
            out_path = Path(outputs_dir)
            out_path.mkdir(parents=True, exist_ok=True)
            subprocess.run([cli, "outputs", job_id, str(out_path)], check=True)
        return 0 if rc == 0 else 1
    except (KeyboardInterrupt, SystemExit):
        cancel_remote()
        raise
    finally:
        with _ACTIVE_LOCK:
            _ACTIVE_JOBS.pop(job_id, None)
        if proc is not None and proc.poll() is None:
            cancel_remote()
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
        if keep:
            log(f"kept: {run}")
        else:
            shutil.rmtree(run, ignore_errors=True)


def run_vm_job(base_image, run_dir, cpus, memory, disk_size="80G", seed_iso=None, inputs_iso=None,
               timeout=5400, keep=False, name="vm-job", cache_image=True, network="internet",
               min_vcpus=None, avoid_production=None, outputs_dir=None, publish_cache=None,
               priority=None):
    """Boot a uniform, self-contained QEMU VM (via cells by default, or locally if HASKOIN_VM_BACKEND=local),
    stream job.log, and return 0 iff the guest reports CELLS_JOB_EXIT=0 (or HASKOIN_JOB_EXIT=0)."""
    if use_cells_backend():
        return run_vm_job_cells(
            base_image, run_dir, cpus, memory, disk_size=disk_size, seed_iso=seed_iso,
            inputs_iso=inputs_iso, timeout=timeout, keep=keep, name=name,
            cache_image=cache_image, network=network, min_vcpus=min_vcpus,
            avoid_production=avoid_production, outputs_dir=outputs_dir, publish_cache=publish_cache,
            priority=priority,
        )
    run = Path(run_dir)
    run.mkdir(parents=True, exist_ok=True)
    disk = run / "disk.qcow2"
    disk_gb = int(str(disk_size).rstrip("Gg"))
    subprocess.run(
        ["qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", str(base_image), str(disk), str(disk_size)],
        check=True,
    )
    write_job_toml(run, cpus, memory, disk_gb, str(base_image),
                   seed_iso=Path(seed_iso).name if seed_iso else None,
                   inputs_iso=Path(inputs_iso).name if inputs_iso else None,
                   timeout=timeout, network=network)
    job_log = run / "job.log"
    console_log = run / "console.log"
    err_log = run / "qemu.stderr"
    job_log.write_text("")
    cmd = [
        "qemu-system-x86_64", "-enable-kvm", "-cpu", "host",
        "-smp", str(cpus), "-m", f"{memory}G",
        "-drive", f"file={disk},if=virtio",
    ]
    if seed_iso:
        cmd += ["-drive", f"file={seed_iso},if=virtio,media=cdrom,readonly=on"]
    if inputs_iso:
        cmd += ["-drive", f"file={inputs_iso},if=virtio,media=cdrom,readonly=on"]
    nic = "none" if network == "none" else "user,model=virtio-net-pci"
    cmd += [
        "-device", "virtio-serial-pci",
        "-chardev", f"file,id=joblog,path={job_log}",
        "-device", "virtserialport,chardev=joblog,name=job.log",
        "-nic", nic,
        "-display", "none",
        "-serial", f"file:{console_log}",
    ]
    qemu = None
    try:
        with open(err_log, "w") as err:
            qemu = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stderr=err, preexec_fn=die_with_parent)
        deadline = time.monotonic() + timeout
        offset = 0
        with open(job_log, "r", errors="replace") as lf:
            while True:
                lf.seek(offset)
                chunk = lf.read()
                if chunk:
                    offset = lf.tell()
                    for line in chunk.splitlines():
                        if not re.match(r"^(?:CELLS|HASKOIN)_JOB_EXIT=", line):
                            log(line)
                if qemu.poll() is not None:
                    lf.seek(offset)
                    tail = lf.read()
                    if tail:
                        for line in tail.splitlines():
                            if not re.match(r"^(?:CELLS|HASKOIN)_JOB_EXIT=", line):
                                log(line)
                    break
                if time.monotonic() >= deadline:
                    log(f"FAIL: VM job {name} timed out after {timeout} s")
                    qemu.kill()
                    qemu.wait()
                    break
                time.sleep(0.5)
        text = job_log.read_text(errors="replace")
        matches = re.findall(r"^(?:CELLS|HASKOIN)_JOB_EXIT=(\d+)\s*$", text, re.M)
        if not matches and console_log.exists():
            matches = re.findall(r"^(?:CELLS|HASKOIN)_JOB_EXIT=(\d+)\s*$",
                                 console_log.read_text(errors="replace"), re.M)
        if matches:
            return int(matches[-1])
        log(f"FAIL: VM job {name} exited (qemu={qemu.returncode}) without CELLS_JOB_EXIT")
        qerr = err_log.read_text(errors="replace").strip()
        if qerr:
            log("== qemu.stderr ==\n" + qerr[-2000:])
        if console_log.exists():
            lines = console_log.read_text(errors="replace").splitlines()
            if lines:
                log("== console.log (tail) ==\n" + "\n".join(lines[-50:]))
        return 1
    finally:
        if qemu is not None and qemu.poll() is None:
            qemu.kill()
            qemu.wait()
        if keep:
            log(f"kept: {run}")
        else:
            shutil.rmtree(run, ignore_errors=True)
