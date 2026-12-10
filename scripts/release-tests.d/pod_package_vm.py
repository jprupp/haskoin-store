"""pod-package-vm: the pod packages for real (docs/packaging.md, "The pod
packages"), in a fresh virtual machine, with containers/pod/setup as the
way in and out, on regtest (haskoin-store-pod-btcreg).

The packages are built by the machinery (packaging/build --only
haskoin-store-pod) in three revisions of one version, and published by
packaging/repo, signed by a throwaway key, in a repository that the host
serves to the machine:

  1  the image of btcreg that containers/pod/archive writes from HEAD
  2  that image with one label more: another image, for the upgrade
  3  an archive that Podman cannot load: the upgrade that fails

The repository holds revision 1 alone at first; 2 and 3 are published
later, as a release would be.

At a release (scripts/release-tests --release X.Y.Z WORK), revision 1 is
the release's own: its image and all its packages, as
release.d/packages/build left them, built again by nobody; 2 and 3 are
built with --release X.Y.Z, to follow it.

The full test (debian, ubuntu, fedora: the machines of Debian 13, Ubuntu
26.04 and Fedora 45), in order, each step timed:

  1. setup --repository URL btcreg, a copy of containers/pod/setup alone
     in the machine, piped into bash as `curl ... | bash` runs it: on
     Debian and Ubuntu the pod runs at once. On Fedora setup is first told
     --no-start: the pod is ready and off (the unit not started, not
     wanted at boot, the image loaded); then setup again, by default,
     starts it now and at every boot. 101 blocks mined: /health 200. Who runs which
     process is printed: the programs must run as haskoin-store. On
     Fedora, SELinux enforcing and no denial since the boot, after this
     step and each of the next.
  2. A reboot, nobody logged in: the pod is back, a block more is
     followed (height 102).
  3. Revision 2 published, and the package manager's upgrade: the pod
     runs the new image, the store is at the same height with no block
     mined, and Podman's events show the image loaded before the old pod's
     node stopped.
  4. Removal: the pod, its units and its image gone, its two volumes and
     the user kept. Installed again (on Fedora, started by hand: the
     drop-in of --start stays, an administrator's file): the store at the
     same height, with no block mined.
  5. Revision 3 published, and the upgrade fails: the package manager says
     so, and the pod runs on, on the same image, never restarted.
  6. setup --uninstall --data --remove-repository: nothing of the pods is
     left (no user, units, files of the packages, nor the repository).

The short test (forky, sid, stonking): step 1 alone, then the uninstall.

The direct way (fedora44, Fedora 44, for which no package is built):
setup builds and installs the pod with containers/pod/install --system,
from the source of this checkout's HEAD, as a copy fetched alone would
from its commit; /health 200; then setup --uninstall --data, nothing left.
"""

import json
import shutil
import subprocess
import time

from checks import Checks, log
from packages import ThrowawayKey, make_repo, targets_table
from vm import DISTROS, Machine

FULL = {"debian": "trixie", "ubuntu": "resolute", "fedora": "fedora45"}
SHORT = {"forky": "forky", "sid": "sid", "stonking": "stonking"}
DIRECT = {"fedora44"}
NET = "btcreg"
PACKAGE = f"haskoin-store-pod-{NET}"


class PodImages:
    """The three archives of btcreg, in folders of a work folder, and the
    id of the image of each of the first two. The first is written from
    HEAD, or copied from source, the images of a release."""

    def __init__(self, repo, work, source=None):
        self.repo = repo
        self.work = work
        self.source = source
        self.dirs = {n: work / f"images-{n}" for n in (1, 2, 3)}
        self.ids = {}

    def make(self):
        for d in self.dirs.values():
            d.mkdir(parents=True)
        if self.source is None:
            subprocess.run([str(self.repo / "containers/pod/archive"), "--out", str(self.dirs[1]),
                            "--nix-option", "cores", "8", NET], check=True)
        else:
            shutil.copy(self.source / f"haskoin-pod-{NET}.tar.xz", self.dirs[1])
        # a Podman of its own, in the work folder: no image of another's
        root = self.work / "podman"
        pm = ["podman", "--root", str(root / "storage"), "--runroot", str(root / "run")]
        try:
            first = self.load(pm, self.dirs[1])
            self.ids[1] = first
            # the same image, one label more: another id, the same labels else
            context = self.work / "context"
            context.mkdir()
            build = subprocess.run(pm + ["build", "--quiet", "--label", "org.haskoin.test=revision-2", "-f", "-",
                                         str(context)], input=f"FROM {first}\n", text=True, check=True,
                                   capture_output=True)
            second = build.stdout.strip().splitlines()[-1]
            name = f"localhost/haskoin-pod-{NET}:revision-2"
            subprocess.run(pm + ["tag", second, name], check=True)
            tar = self.work / "revision-2.tar"
            subprocess.run(pm + ["save", "--format", "docker-archive", "-o", str(tar), name], check=True)
            with open(self.dirs[2] / f"haskoin-pod-{NET}.tar.xz", "wb") as out:
                subprocess.run(["xz", "-6", "-T0", "-c", str(tar)], stdout=out, check=True)
            tar.unlink()
            self.ids[2] = subprocess.run(pm + ["image", "inspect", "--format", "{{.Id}}", name], check=True,
                                         capture_output=True, text=True).stdout.strip()
        finally:
            subprocess.run(pm + ["system", "reset", "--force"], capture_output=True)
            shutil.rmtree(root, ignore_errors=True)
        # xz of bytes that are no archive of Podman's
        with open(self.dirs[3] / f"haskoin-pod-{NET}.tar.xz", "wb") as out:
            subprocess.run(["xz", "-c"], input=b"not an image\n" * 1000, stdout=out, check=True)
        log(f"  images: revision 1 {self.ids[1][:12]}, revision 2 {self.ids[2][:12]}, revision 3 broken")

    @staticmethod
    def load(pm, folder):
        with open(folder / f"haskoin-pod-{NET}.tar.xz", "rb") as f:
            out = subprocess.run(pm + ["load", "--quiet"], stdin=f, check=True, capture_output=True, text=True)
        name = out.stdout.strip().split("Loaded image: ")[-1]
        return subprocess.run(pm + ["image", "inspect", "--format", "{{.Id}}", name], check=True,
                              capture_output=True, text=True).stdout.strip()


def prepare(repo, work, targets, release=None):
    """The three images and the three revisions of the packages, for the
    targets, in work: what the runs of several machines may share
    (pod-package-vm --prepare DIR, then --prepared DIR), so that the builds
    are done once, and before any machine starts. With a release (version,
    packages, images: what release.d/packages/build left), revision 1 is
    the release's own packages and image, and is not built."""
    images = PodImages(repo, work, release.images if release else None)
    images.make()
    (work / "ids.json").write_text(json.dumps(images.ids))
    for n in (1, 2, 3):
        if release and n == 1:
            (work / "build-1").symlink_to(release.packages)
            continue
        version = ["--release", release.version] if release else []
        subprocess.run([str(repo / "packaging/build"), "--work", str(work / f"build-{n}"), "--revision", str(n),
                        *version, "--only", "haskoin-store-pod", "--pod-images", str(images.dirs[n]),
                        "--pod-networks", NET, *targets], check=True)
    return images


class PodPackageVm:
    def __init__(self, distro, repo, cache, keep, cpus, memory, max_jobs=1, prepared=None):
        if distro not in FULL and distro not in SHORT and distro not in DIRECT:
            raise SystemExit("pod-package-vm: " + ", ".join([*FULL, *SHORT, *sorted(DIRECT)]))
        self.key_name = distro
        self.distro = DISTROS[distro]
        self.target = FULL.get(distro) or SHORT.get(distro)
        self.repo = repo
        self.keep = keep
        self.max_jobs = max_jobs
        self.run = cache / "runs" / f"pod-package-vm-{distro}-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = Machine(self.distro, cache, self.run, cpus, memory)
        self.dnf = distro.startswith("fedora")
        self.checks = Checks(f"pod-package-vm {distro}: {self.distro.name}", self.diagnostics)
        self.server = None
        self.key = None
        self.url = None
        self.versions = {}
        self.prepared = prepared
        self.work = prepared or self.run / "work"
        self.ids = {}

    # --- the host's side ---------------------------------------------------

    def main(self):
        c = self.checks
        try:
            self.run.mkdir(parents=True)
            if self.key_name in DIRECT:
                c.run("machine: image verified, disk, boot; setup copied in", self.machine)
                c.run("setup, the direct way: built and installed, /health 200", self.direct)
                c.run("setup --uninstall --data: nothing left", self.uninstall, False)
            else:
                c.run("images: revision 1 from HEAD, 2 another image, 3 broken; three revisions of the "
                      "packages, by packaging/build", self.images)
                c.run("packages: one of each revision for the target", self.build)
                c.run("repository: revision 1, signed by a throwaway key, served", self.publish, 1)
                c.run("machine: image verified, disk, boot; setup copied in", self.machine)
                c.run("setup: the package installed; the pod up, /health 200", self.install)
                if self.key_name in FULL:
                    c.run("reboot, nobody logged in: back, a block more followed", self.after_reboot)
                    c.run("upgrade to revision 2: the new image, the same data, loaded first", self.upgrade)
                    c.run("removal keeps the data; installed again, the data found", self.remove_and_again)
                    c.run("upgrade to revision 3, which fails: the old pod runs on", self.failed_upgrade)
                c.run("setup --uninstall --data --remove-repository: nothing left", self.uninstall, True)
        finally:
            if self.key:
                self.key.close()
            if self.server:
                self.server.shutdown()
            self.vm.destroy(self.keep)
            shutil.rmtree(self.run / "work", ignore_errors=True)
        log(c.summary())
        return 1 if c.failed else 0

    def images(self):
        if self.prepared is None:
            prepare(self.repo, self.work, [self.target])
        else:
            log(f"  prepared in {self.prepared}")
        self.ids = {int(n): i for n, i in json.loads((self.work / "ids.json").read_text()).items()}

    def build(self):
        family = targets_table(self.repo)[self.target]["family"]
        folder = self.target if family == "fedora" else "pod-apt"
        for n in (1, 2, 3):
            files = sorted(p.name for p in (self.work / f"build-{n}" / "packages" / folder).glob(f"{PACKAGE}[-_]*"))
            if len(files) != 1:
                raise RuntimeError(f"revision {n}: {files}")
            self.versions[n] = files[0]
            log(f"  revision {n}: {files[0]} ({family})")

    def publish(self, upto):
        """The repository with the revisions up to upto: packaging/repo adds
        each build's packages to what the folder holds."""
        if self.key is None:
            from packages import Quiet  # noqa: F401  (the server's handler)
            self.key = ThrowawayKey()
            self.url = self.serve()
        make_repo(self.repo, self.work / f"build-{upto}", self.run / "repo", self.url, self.key)

    def serve(self):
        import functools
        import http.server
        import threading
        from packages import Quiet
        (self.run / "repo").mkdir(exist_ok=True)
        handler = functools.partial(Quiet, directory=str(self.run / "repo"))
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return f"http://10.0.2.2:{self.server.server_address[1]}"

    def machine(self):
        stage = self.run / "in"
        stage.mkdir()
        shutil.copy(self.repo / "containers/pod/setup", stage / "setup")
        shutil.copy(self.repo / "scripts/release-tests.d/pod-probe.sh", stage / "pod-probe.sh")
        if self.key_name in DIRECT:
            # the source of HEAD, as setup alone would fetch it from its
            # commit: here a git archive, made a repository with no commit
            src = stage / "haskoin-store"
            src.mkdir()
            archive = subprocess.Popen(["git", "-C", str(self.repo), "archive", "HEAD"], stdout=subprocess.PIPE)
            subprocess.run(["tar", "-x", "-C", str(src)], stdin=archive.stdout, check=True)
            if archive.wait() != 0:
                raise RuntimeError("git archive failed")
        self.vm.make()
        self.vm.boot()
        self.vm.copy_in("tester", stage, "in")

    # --- the machine's side ------------------------------------------------

    def probe(self, *args, check=True):
        return self.vm.sh("tester", "sudo bash in/pod-probe.sh " + " ".join(args), check=check, echo=False)

    def until(self, what, limit, *args):
        start = time.monotonic()
        while not self.vm.ok("tester", "sudo bash in/pod-probe.sh " + " ".join(args)):
            if time.monotonic() - start > limit:
                raise RuntimeError(f"{what}: not after {limit} s")
            time.sleep(2)
        return time.monotonic() - start

    def at_height(self, height, limit=120):
        self.until(f"/health at height {height}", limit, "health", NET)
        start = time.monotonic()
        while True:
            got = self.probe("height", NET, check=False).strip()
            if got == str(height):
                return
            if time.monotonic() - start > limit:
                raise RuntimeError(f"the store at {got!r}, not {height}")
            time.sleep(2)

    def install(self):
        start = time.monotonic()
        # as docs/installing.md has it: as an ordinary user, piped into
        # bash as from curl, setup calling sudo itself
        setup = f"cat in/setup | bash -s -- --repository {self.url}"
        first = f"{setup} --no-start {NET}" if self.dnf else f"{setup} {NET}"
        self.vm.sh("tester", first, timeout=1800)
        log(f"  setup took {time.monotonic() - start:.0f} s")
        if self.dnf:
            # Fedora: ready, and off: not started, not wanted at boot
            active = self.vm.sh("tester", f"systemctl is-active haskoin-{NET} || true", echo=False).strip()
            wants = f"test -e /run/systemd/generator/multi-user.target.wants/haskoin-{NET}.service"
            wanted = self.vm.ok("tester", wants)
            if active == "active" or wanted:
                raise RuntimeError(f"on Fedora the pod is {active}, wanted at boot: {wanted}")
            if not self.probe("images").strip():
                raise RuntimeError("no image loaded")
            # setup again, by default: started, and wanted at boot
            self.vm.sh("tester", f"{setup} {NET}", timeout=1800)
            if not self.vm.ok("tester", wants):
                raise RuntimeError("after setup without --no-start, the pod is not wanted at boot")
        took = self.until("the node's RPC", 600, "mine", NET, "101")
        log(f"  the node answered {took:.0f} s after")
        self.at_height(101, 600)
        log(f"  /health 200 at 101, {time.monotonic() - start:.0f} s after setup began")
        self.system_checks("after the install")

    def system_checks(self, when):
        """The pod's programs run as haskoin-store, Podman's own processes
        as root; the units are the system's, from Quadlet; no lingering
        user. On Fedora, SELinux enforcing and no denial since the boot."""
        self.vm.sh("tester", "sudo bash in/pod-probe.sh processes")
        self.probe("owners")
        if when == "after the install":
            self.vm.sh("tester", "sudo bash in/pod-probe.sh firewall")
        self.vm.sh("tester", f"systemctl show -p SourcePath -p UnitFileState haskoin-{NET}.service")
        if self.dnf:
            self.vm.sh("tester", f"sudo bash in/pod-probe.sh selinux  # {when}")

    def after_reboot(self):
        self.vm.reboot()
        took = self.until("/health after the reboot", 600, "health", NET)
        log(f"  /health 200 {took:.0f} s after the machine answered")
        self.probe("mine", NET, "1")
        self.at_height(102)
        self.system_checks("after the reboot")

    def upgrade_cmd(self):
        if self.dnf:
            return f"sudo dnf upgrade -y --refresh {PACKAGE}"
        return f"sudo apt-get update && sudo apt-get install -y --only-upgrade {PACKAGE}"

    def upgrade(self):
        before = self.probe("image", NET).strip()
        if before != self.ids[1]:
            raise RuntimeError(f"the pod runs {before}, not revision 1's image")
        since = self.vm.sh("tester", "date +%s", echo=False).strip()
        self.publish(2)
        start = time.monotonic()
        self.vm.sh("tester", self.upgrade_cmd(), timeout=1800)
        log(f"  the upgrade took {time.monotonic() - start:.0f} s")
        self.until("/health after the upgrade", 600, "health", NET)
        after = self.probe("image", NET).strip()
        if after != self.ids[2]:
            raise RuntimeError(f"the pod runs {after}, not revision 2's image {self.ids[2]}")
        self.at_height(102)
        events = self.vm.sh("tester", "sudo bash in/pod-probe.sh events " + since, echo=False)
        rows = [line.split() + [""] for line in events.splitlines() if line.strip()]
        # a podman load is the event loadfromarchive (or load, in other versions)
        loaded = [int(r[0]) for r in rows if r[1] == "image" and r[2] in ("loadfromarchive", "load", "loaded")]
        stopped = [int(r[0]) for r in rows
                   if r[1] == "container" and r[3] == f"haskoin-{NET}-node" and r[2] in ("died", "stop")]
        if not loaded or not stopped:
            raise RuntimeError(f"Podman's events lack the load or the stop:\n{events}")
        if min(loaded) >= min(stopped):
            raise RuntimeError(f"the old node stopped before the new image was in:\n{events}")
        log(f"  the image was in {(min(stopped) - min(loaded)) / 1e9:.1f} s before the old node stopped")
        self.system_checks("after the upgrade")

    def remove_and_again(self):
        remove = f"sudo dnf remove -y {PACKAGE}" if self.dnf else f"sudo apt-get remove -y {PACKAGE}"
        self.vm.sh("tester", remove, timeout=900)
        volumes = set(self.probe("volumes").split())
        if volumes != {f"haskoin-{NET}-node", f"haskoin-{NET}-store"}:
            raise RuntimeError(f"the volumes after the removal: {volumes}")
        if self.probe("images").strip():
            raise RuntimeError("an image is left")
        left = self.probe("left")
        if f"haskoin-{NET}.service" in left:
            raise RuntimeError(f"the unit is left:\n{left}")
        install = f"sudo dnf install -y {PACKAGE}" if self.dnf else f"sudo apt-get install -y {PACKAGE}"
        self.vm.sh("tester", install, timeout=1800)
        if self.dnf:
            # Fedora's install starts nothing; the drop-in of --start stays,
            # so the pod comes back at boot, and is started here by hand
            self.vm.sh("tester", f"sudo systemctl start haskoin-{NET}")
        self.at_height(102, 600)

    def failed_upgrade(self):
        image = self.probe("image", NET).strip()
        started = self.probe("started", NET).strip()
        self.publish(3)
        out = self.vm.sh("tester", self.upgrade_cmd() + "; echo status=$?", check=False, timeout=1800)
        status = out.strip().splitlines()[-1]
        log(f"  the package manager ended with {status}")
        if self.dnf:
            # rpm reports a failed %post, and keeps the package installed
            if "scriptlet" not in out.lower() and status == "status=0":
                raise RuntimeError("dnf showed no failure")
        elif status == "status=0":
            raise RuntimeError("apt showed no failure")
        if self.probe("image", NET).strip() != image:
            raise RuntimeError("the pod's image changed")
        if self.probe("started", NET).strip() != started:
            raise RuntimeError("the pod was restarted")
        self.at_height(102)
        self.vm.sh("tester", "dpkg -l 'haskoin-store-pod-*' || true" if not self.dnf
                   else "rpm -q haskoin-store-pod-btcreg || true")

    def uninstall(self, packaged):
        if packaged:
            setup = f"bash in/setup --uninstall --yes --data --remove-repository --repository {self.url}"
        else:
            setup = "./in/haskoin-store/containers/pod/setup --uninstall --yes --data"
        self.vm.sh("tester", f"{setup} {NET}" if packaged else f"sudo {setup} {NET}", timeout=1800)
        left = self.probe("left").strip()
        if packaged:
            files = "/etc/apt/sources.list.d/haskoin-store.sources /etc/yum.repos.d/haskoin-store.repo"
            left += self.vm.sh("tester", f"ls {files} 2> /dev/null || true", echo=False).strip()
        if left:
            raise RuntimeError(f"left on the machine:\n{left}")
        if self.dnf:
            self.vm.sh("tester", "sudo bash in/pod-probe.sh selinux  # after the uninstall")

    def direct(self):
        packages = ("sudo dnf install -y podman passt git curl" if self.dnf
                    else "sudo apt-get install -y podman passt uidmap git curl")
        self.vm.sh("tester", packages, timeout=1800)
        # setup from a checkout runs that checkout's installer
        self.vm.sh("tester", "cd in/haskoin-store && git init -q && git add -A")
        start = time.monotonic()
        self.vm.sh("tester", f"sudo ./in/haskoin-store/containers/pod/setup --yes {NET} -- --no-cache "
                   f"--nix-option max-jobs {self.max_jobs}", timeout=3 * 3600)
        log(f"  setup, the direct way, took {time.monotonic() - start:.0f} s")
        self.until("the node's RPC", 600, "mine", NET, "101")
        self.at_height(101, 600)
        self.system_checks("after the install")

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", f"sudo systemctl --no-pager status haskoin-{NET} || true")
        self.vm.sh("checker", f"sudo journalctl --no-pager -n 80 -u haskoin-{NET}-node -u haskoin-{NET}-store "
                   f"-u haskoin-{NET}-valkey || true")
        self.vm.sh("checker", "sudo journalctl --no-pager -n 120 _TRANSPORT=journal + _TRANSPORT=syslog "
                   "+ _TRANSPORT=stdout || true")
