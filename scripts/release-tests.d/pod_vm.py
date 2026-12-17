"""pod-vm and pod-valkey-vm: the Podman pod of docs/installing.md and
docs/pod.md, in a fresh virtual machine, from nothing to a deleted machine.

pod-vm ubuntu: for one user (rootless) on Ubuntu 26.04. pod-vm fedora: for
the machine (rootful) on the latest Fedora, SELinux enforcing. Each, in order:

  1. The image of this checkout (nix build .#image, on the host) loaded into
     the machine's Podman and tagged ghcr.io/jprupp/haskoin-store:3, as a
     pull would leave it; nothing is pulled from a registry.
  2. The Quadlet tarballs of btcreg and bchreg (nix build .#quadlet-tarballs)
     installed with podman quadlet install, as docs/installing.md says, and
     started; 101 blocks mined on each; both stores healthy at height 101;
     each node's P2P port and each store's HTTP port reached over IPv4 and
     IPv6. Regtest publishes on 127.0.0.1 only (spec 4.4), so the test adds
     a drop-in per pod that publishes both ports on [::1] too. For the
     machine (rootful), the tarball's pod is first put on Podman's bridge,
     as scripts/install-pod does (pasta is for a user only), and only IPv4
     is tried: the bridge has no IPv6.
  3. A reboot with nobody logged in (lingering for one user): both pods back
     by themselves, healthy at 101.
  4. podman auto-update to a second image (the same one with a label), then
     to a broken one (its entry point missing): the first is taken, the
     second rolled back, the stores healthy after each. A drop-in sets
     AutoUpdate=local so that no registry is asked.
  5. podman quadlet rm: the units gone, the volumes kept. On Fedora, no
     SELinux denial since the boot.

pod-valkey-vm: the outside Valkey of docs/fleet.md on Ubuntu 26.04, for one
user: Ubuntu's Valkey set up as step 1 of docs/installing.md, "An outside
Valkey or node" (a password, volatile-lru, no save, listening on every
address), then two stores of btcreg sharing it, each given the Valkey as
install-pod --outside gives it on the Quadlet path: valkey.container
deleted, the store's Environment=REDIS_URL line made a Secret= line, the
URL in a podman secret. The second pod is a copy of the first renamed
haskoin-btcregb, its ports moved by 10000, whose node is given the first's
blocks; both stores healthy at the same block. The containers reach the
machine's Valkey at host.containers.internal (pasta's 169.254.1.2, which
reaches what listens on the machine's own address).
"""

import json
import shlex
import subprocess
import time

from checks import Checks, log
from vm import DISTROS, Distro, Machine

NETS = ("btcreg", "bchreg")
# (P2P, HTTP, chain of the node's programs) of each regtest, from nix/networks
PORTS = {"btcreg": (18444, 3004, "btc"), "bchreg": (18544, 3005, "bch")}
# an address of nobody's on regtest, for both chains
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"

PACKAGES = {
    "fedora": "sudo dnf install podman passt curl",
    "ubuntu": "sudo apt-get install podman passt uidmap curl",
}


class PodVm:
    def __init__(self, mode, distro, repo, cache, keep, cpus, memory, prefix="pod"):
        self.mode = mode  # "user", "system" or "valkey"
        self.distro = distro if isinstance(distro, Distro) else DISTROS[distro]
        self.repo = repo
        self.keep = keep
        self.run = cache / "runs" / f"{prefix}-{mode}-{self.distro.key}-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = Machine(self.distro, cache, self.run, cpus, memory)
        self.root = mode == "system"
        self.checks = Checks(f"{prefix}-{mode} {self.distro.key}: {self.distro.name}", self.diagnostics)

    # -- the commands, as tester types them

    def podman(self, args):
        return ("sudo podman " if self.root else "podman ") + args

    def systemctl(self, args):
        return ("sudo systemctl " if self.root else "systemctl --user ") + args

    def sh(self, script, **kw):
        return self.vm.sh("tester", script, **kw)

    def main(self):
        c = self.checks
        try:
            c.run("build: the image and the Quadlet tarballs, on the host", self.build)
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("Podman from the distribution; lingering for one user", self.setup)
            c.run("the image loaded and tagged :3", self.load)
            if self.mode == "valkey":
                c.run("Valkey of the machine, with a password", self.valkey)
                c.run("two stores of btcreg on that Valkey, as docs/fleet.md says", self.fleet)
            else:
                c.run("btcreg and bchreg installed and started", self.install)
                c.run("101 blocks: healthy, P2P and HTTP over IPv4 and IPv6", self.healthy)
                c.run("reboot, nobody logged in: both pods back", self.after_reboot)
                c.run("auto-update to a second image, rollback from a broken one", self.updates)
                c.run("podman quadlet rm: the units gone, the volumes kept", self.remove)
                if self.distro.key == "fedora":
                    c.run("SELinux enforcing, no denial", self.selinux)
        finally:
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def build(self):
        out = self.run / "in"
        out.mkdir(parents=True)
        for name in ("image", "quadlet-tarballs"):
            subprocess.run(["nix", "build", f".#{name}", "--out-link", str(self.run / name)],
                           cwd=self.repo, check=True)
        with open(out / "image.tar", "wb") as f:
            subprocess.run([str(self.run / "image")], stdout=f, check=True)
        for net in NETS:
            src = self.run / "quadlet-tarballs" / f"haskoin-store-quadlet-{net}.tar.gz"
            (out / src.name).write_bytes(src.read_bytes())

    def machine(self):
        self.vm.make()
        self.vm.boot()
        self.vm.copy_in("tester", self.run / "in", "in")

    def setup(self):
        self.sh(PACKAGES[self.distro.key], timeout=1800)
        self.sh("podman --version")
        if not self.root:
            self.sh("sudo loginctl enable-linger $USER")

    def load(self):
        image = self.sh(self.podman("load -q -i in/image.tar"), echo=True).split()[-1]
        self.sh(self.podman(f"tag {image} ghcr.io/jprupp/haskoin-store:3"))

    def install_app(self, folder, name):
        """podman quadlet install of a folder, with --application where
        Podman asks for it (6 and later), as docs/installing.md says."""
        app = f"--application {name} " if self.vm.ok("tester", "podman quadlet install --help | "
                                                               "grep -q -- --application") else ""
        self.sh(self.podman(f"quadlet install {app}{folder}"))

    def install(self):
        for net in NETS:
            self.sh(f"tar -xzf in/haskoin-store-quadlet-{net}.tar.gz")
            if self.root:
                # the tarball's pod is for a user (pasta, which Podman allows
                # only rootless): for the machine, the edit that scripts/install-pod
                # makes, onto Podman's bridge
                pod = f"haskoin-store-quadlet-{net}/haskoin-{net}.pod"
                self.sh("sed -i -e '/^# The machine.s IPv4 and IPv6/,/^Network=pasta/d' "
                        "-e 's/^\\[Pod\\]$/&\\n# On Podman'\"'\"'s bridge network: written by install-pod for the whole machine./' "
                        + pod)
                self.sh(f"! grep -q pasta {pod}")
            self.install_app(f"haskoin-store-quadlet-{net}", f"haskoin-{net}")
        # the drop-ins of the test: IPv6 on [::1] (not on the bridge of a pod
        # of the machine, which has no IPv6), and no registry asked
        for net in NETS:
            p2p, api, _ = PORTS[net]
            if not self.root:
                self.drop_in(f"haskoin-{net}.pod.d/ipv6.conf",
                             f"[Pod]\nPublishPort=[::1]:{p2p}:{p2p}\nPublishPort=[::1]:{api}:3000\n")
            for part in ("node", "valkey", "store"):
                self.drop_in(f"haskoin-{net}-{part}.container.d/local.conf", "[Container]\nAutoUpdate=local\n")
        self.sh(self.systemctl("daemon-reload"))
        for net in NETS:
            self.sh(self.systemctl(f"start haskoin-{net}-pod"), timeout=1200)

    def drop_in(self, path, text):
        base = "/etc/containers/systemd" if self.root else "~/.config/containers/systemd"
        sudo = "sudo " if self.root else ""
        self.sh(f"{sudo}mkdir -p {base}/{path.rsplit('/', 1)[0]} && "
                f"printf %s {shlex.quote(text)} | {sudo}tee {base}/{path} > /dev/null")

    def mine(self, net, blocks):
        _, _, chain = PORTS[net]
        self.sh(self.podman(f"exec haskoin-{net}-node bitcoin-cli-{chain} -conf=/etc/haskoin/{net}/bitcoin.conf "
                            f"-datadir=/home/haskoin/.bitcoin generatetoaddress {blocks} {ADDRESS}"), echo=False)

    def height(self, port, host="127.0.0.1"):
        # parsed here, not in the machine: Fedora CoreOS has no Python
        out = self.sh(f"curl -sf --max-time 10 'http://{host}:{port}/block/best?notx=true'", check=False,
                      echo=False)
        try:
            height = json.loads(out)["height"]
        except (ValueError, KeyError, TypeError):
            return None
        return height if isinstance(height, int) else None

    def until(self, what, limit, test):
        deadline = time.monotonic() + limit
        while not test():
            if time.monotonic() > deadline:
                raise RuntimeError(f"after {limit} s: {what}")
            time.sleep(2)
        log(f"  {what}")

    def at(self, net, height, limit=600, host="127.0.0.1"):
        _, api, _ = PORTS[net]
        self.until(f"{net}: healthy at {height} ({host})", limit,
                   lambda: self.height(api, host) == height
                   and self.vm.ok("tester", f"curl -sf --max-time 10 http://{host}:{api}/health"))

    def healthy(self):
        for net in NETS:
            self.until(f"{net}: node answers", 600, lambda net=net: self.vm.ok("tester", self.podman(
                f"healthcheck run haskoin-{net}-node")))
            self.mine(net, 101)
            self.at(net, 101)
            p2p, _, _ = PORTS[net]
            hosts = ("127.0.0.1",) if self.root else ("127.0.0.1", "[::1]")
            if not self.root:
                self.at(net, 101, 60, "[::1]")
            for host in hosts:
                self.sh(f"timeout 5 bash -c 'exec 3<>/dev/tcp/{host.strip('[]')}/{p2p}'")

    def after_reboot(self):
        self.vm.reboot()
        for net in NETS:
            self.at(net, 101)

    def image_of(self, net):
        return self.sh(self.podman(f"container inspect -f '{{{{.Image}}}}' haskoin-{net}-store"), echo=False).strip()

    def updates(self):
        before = self.image_of("btcreg")
        self.sh("mkdir -p second broken && "
                "printf 'FROM ghcr.io/jprupp/haskoin-store:3\\nLABEL release-test=second\\n' > second/Containerfile && "
                "printf 'FROM ghcr.io/jprupp/haskoin-store:3\\nENTRYPOINT [\"/nothing\"]\\n' > broken/Containerfile")
        self.sh(self.podman("build -q -t ghcr.io/jprupp/haskoin-store:3 second"))
        self.sh(self.podman("auto-update"), timeout=1800)
        # the pods restart behind the command: wait for the stores before
        # asking which image they run
        for net in NETS:
            self.at(net, 101)
        second = self.image_of("btcreg")
        if second == before:
            raise RuntimeError("auto-update kept the first image")
        self.sh(self.podman("build -q -t ghcr.io/jprupp/haskoin-store:3 broken"))
        out = self.sh(self.podman("auto-update --format '{{.Unit}} {{.Updated}}'"), check=False, timeout=1800)
        if "rolled_back" not in out:
            raise RuntimeError("no rollback from the broken image")
        for net in NETS:
            self.at(net, 101)
            if self.image_of(net) != second:
                raise RuntimeError(f"{net}: the store does not run the second image after the rollback")

    def remove(self):
        for net in NETS:
            self.sh(self.systemctl(f"stop haskoin-{net}-pod"), timeout=900)
            # Podman 6 removes an application whole, with --recursive
            if self.vm.ok("tester", "podman quadlet rm --help | grep -q -- --recursive"):
                self.sh(self.podman(f"quadlet rm --recursive haskoin-{net}"))
            else:
                self.sh(self.podman(f"quadlet rm haskoin-{net}.pod haskoin-{net}-node.container "
                                    f"haskoin-{net}-valkey.container haskoin-{net}-store.container "
                                    f"haskoin-{net}-node.volume haskoin-{net}-store.volume "
                                    f"haskoin-{net}-sockets.volume"))
        self.sh(self.systemctl("daemon-reload"))
        if self.sh(self.podman("quadlet list --format '{{.Path}}'") + " | grep / || true", echo=True).strip():
            raise RuntimeError("Quadlet files left")
        volumes = self.sh(self.podman("volume ls -q"), echo=True).split()
        for net in NETS:
            for part in ("node", "store"):
                if f"haskoin-{net}-{part}" not in volumes:
                    raise RuntimeError(f"volume haskoin-{net}-{part} deleted")

    def selinux(self):
        self.sh("test \"$(getenforce)\" = Enforcing")
        out = self.sh("sudo ausearch -m avc -ts boot 2>&1 || true")
        if "denied" in out:
            raise RuntimeError("SELinux denials")

    # -- the outside Valkey

    def valkey(self):
        self.sh("sudo apt-get install -y valkey-server", timeout=900)
        self.sh("openssl rand -hex 32 > valkey.secret && chmod 600 valkey.secret && "
                "printf 'bind 0.0.0.0\\nrequirepass %s\\nmaxmemory 2gb\\n"
                "maxmemory-policy volatile-lru\\n"
                "save \"\"\\nappendonly no\\n' \"$(cat valkey.secret)\" "
                "| sudo tee -a /etc/valkey/valkey.conf > /dev/null && "
                "sudo systemctl restart valkey-server")

    def fleet(self):
        # the second pod: the first renamed, its host ports moved by 10000
        self.sh("tar -xzf in/haskoin-store-quadlet-btcreg.tar.gz && cd haskoin-store-quadlet-btcreg && "
                "rm haskoin-btcreg-valkey.container && mkdir ../b && "
                "for f in *; do perl -pe 's/haskoin-btcreg/haskoin-btcregb/g; "
                "s/^(PublishPort=127\\.0\\.0\\.1:)(\\d+)/$1.($2+10000)/e' "
                "\"$f\" > ../b/\"${f/haskoin-btcreg/haskoin-btcregb}\"; done && "
                "mv ../b ../haskoin-store-quadlet-btcregb")
        for name in ("btcreg", "btcregb"):
            self.sh(f"printf 'redis://:%s@host.containers.internal:6379' \"$(cat valkey.secret)\" | "
                    f"podman secret create haskoin-{name}-redis -")
            # as install-pod --outside does: the store's REDIS_URL from the secret
            self.sh(f"sed -i 's|^Environment=REDIS_URL=.*|Secret=haskoin-{name}-redis,type=env,target=REDIS_URL|' "
                    f"haskoin-store-quadlet-{name}/haskoin-{name}-store.container")
            self.install_app(f"haskoin-store-quadlet-{name}", f"haskoin-{name}")
        self.sh(self.systemctl("daemon-reload"))
        for name in ("btcreg", "btcregb"):
            self.sh(self.systemctl(f"start haskoin-{name}-pod"), timeout=1200)
        if self.vm.ok("tester", "podman container exists haskoin-btcreg-valkey"):
            raise RuntimeError("the pod's own Valkey runs")
        self.until("btcreg: node answers", 600,
                   lambda: self.vm.ok("tester", "podman healthcheck run haskoin-btcreg-node"))
        self.until("btcregb: node answers", 600,
                   lambda: self.vm.ok("tester", "podman healthcheck run haskoin-btcregb-node"))
        self.mine("btcreg", 101)
        # the second node takes the first's blocks by RPC: the pods do not
        # reach each other's loopback
        cli = ("podman exec haskoin-{} bitcoin-cli-btc -conf=/etc/haskoin/btcreg/bitcoin.conf "
               "-datadir=/home/haskoin/.bitcoin")
        a, b = cli.format("btcreg-node"), cli.format("btcregb-node")
        self.sh(f"for h in $(seq 1 101); do {b} submitblock \"$({a} getblock \"$({a} getblockhash $h)\" 0)\"; "
                "done", echo=False, timeout=900)
        for port in (3004, 13004):
            self.until(f"store at :{port} healthy at 101", 600,
                       lambda port=port: self.height(port) == 101
                       and self.vm.ok("tester", f"curl -sf --max-time 10 http://127.0.0.1:{port}/health"))
        self.sh("valkey-cli -a \"$(cat valkey.secret)\" --no-auth-warning dbsize")

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", "sudo journalctl --no-pager -n 150 || true")
