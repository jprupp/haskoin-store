"""package-vm TARGET: the distribution packages (docs/packages.md) in a fresh virtual machine of one target of
packaging/targets, from the base image to a deleted machine (spec "Tests", slow part). The packages are built
here from the checked-out commit with packaging/build and served by packaging/repo's repository, signed with a
throwaway key, over HTTP from this computer (the machine reaches it at 10.0.2.2). Nothing comes from groot or
from a registry. The image of the packages is the checkout's own (nix build .#image).

Three versions of one release are built: 3.0.0-1 (the image of the checkout), -2 and -3 (the same image with a
label, so that the pods have a new image to restart on). A pre-release sorts below its release, so the upgrade
of step 6 goes to the next revisions of the release, not to a pre-release; the -pre suites are packages-install's.

The steps, as the spec numbers them:
  1 btcreg by the recipe of docs/packages.md; bchreg by scripts/install-pod (system mode, the test variables)
  2 Debian, Ubuntu: both pods run; Fedora: bchreg runs, btcreg is not wanted by anything, and runs after the
    boot drop-in, a daemon-reload and a start
  3 both stores healthy at 101 blocks; P2P and API over IPv4 (the bridge of a pod of the machine has no IPv6)
  4 the image in Podman is the checkout's, by its ID
  5 a reboot: both pods are back
  6 an upgrade by the package manager, and one by the script: each pod restarts once on the new image; the old
    image is gone; the blocks are still there
  7 outside Valkey and node: the distribution's Valkey with a password; a node run by hand from the image
  8 the script's --remove of bchreg: packages gone, the volumes stay
  9 Debian, Ubuntu: purges, as the spec's table says
 10 Fedora: dnf remove leaves the volumes; podman volume rm deletes them
 11 Fedora: SELinux enforcing throughout, no denial
"""

import json
import re
import shlex
import subprocess
import tarfile
import time

from checks import Checks, log
from package_bases import distro_of
from pod_vm import PodVm
from vm import die_with_parent, free_port

NETS = ("btcreg", "bchreg")
RPC_USER = "rpctest"
PW_FILE = "/etc/haskoin-store/packages/{net}-node-rpc.secret"


def config_digest(archive):
    """The ID of the image in an oci-archive: the digest of its config blob."""
    with tarfile.open(archive) as t:
        index = json.load(t.extractfile("index.json"))
        manifest = json.load(t.extractfile("blobs/sha256/" + index["manifests"][0]["digest"].split(":")[1]))
        return manifest["config"]["digest"].split(":")[1]


def run(cmd, **kw):
    log("  host$ " + " ".join(shlex.quote(str(c)) for c in cmd))
    return subprocess.run([str(c) for c in cmd], check=True, **kw)


class PackageVm(PodVm):
    def __init__(self, target, repo, cache, keep, cpus, memory, stop_after=None):
        super().__init__("system", distro_of(target), repo, cache, keep, cpus, memory, prefix="package")
        self.target = target
        self.fedora = self.distro.key in ("fedora45", "rawhide")
        self.family = "fedora" if self.fedora else ("ubuntu" if self.distro.key in ("resolute", "stonking")
                                                    else "debian")
        self.stop_after = stop_after
        self.site = self.run / "site"
        self.port = free_port()
        self.url = f"http://10.0.2.2:{self.port}"
        self.versions = {}
        self.tags = {}
        self.ids = {}
        self.server = None
        self.pm = "dnf" if self.fedora else "apt-get"
        # what the script printed
        self.said = ""

    # -- names

    def pkg(self, part, net):
        return {"store": f"haskoin-store-{net}", "node": f"haskoin-store-bitcoind-{net}",
                "valkey": f"haskoin-store-valkey-{net}", "image": "haskoin-store-container"}[part]

    def pod(self, net):
        return f"haskoin-store-{net}-pod.service"

    def volumes(self, net):
        return {"store": [f"haskoin-store-{net}", f"haskoin-store-{net}-sockets"],
                "node": [f"haskoin-store-bitcoind-{net}"]}

    def have_volume(self, name):
        return name in self.sh(self.podman("volume ls -q"), echo=False).split()

    def installed(self, package):
        probe = f"rpm -q {package}" if self.fedora else \
            f"dpkg-query -W -f '${{Status}}' {package} | grep -q '^install ok installed'"
        return self.vm.ok("tester", probe)

    def running(self, net):
        return self.vm.ok("tester", self.systemctl(f"is-active --quiet {self.pod(net)}"))

    # -- the host: the packages and the repository

    def build(self):
        sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=self.repo, check=True, capture_output=True,
                             text=True).stdout.strip()
        pk = self.repo / "packaging"
        x = subprocess.run(["git", "show", f"{sha}:package.yaml"], cwd=self.repo, check=True, capture_output=True,
                           text=True).stdout
        x = re.search(r"^version: *(\S+)", x, re.M).group(1)
        out = self.run / "build"
        out.mkdir(parents=True)
        for n in (1, 2, 3):
            v = run([pk / "version", "--commit", sha, "--release", x, "--revision", n], capture_output=True,
                    text=True, cwd=self.repo).stdout.strip()
            self.versions[n] = v
            self.tags[n] = run([pk / "version", "--tag", v], capture_output=True, text=True).stdout.strip()
        # the image of the checkout, named as packaging/build wants it
        stream = subprocess.run(["nix", "build", "--no-link", "--print-out-paths", ".#image"], cwd=self.repo,
                                check=True, capture_output=True, text=True).stdout.strip()
        with open(out / "stream.tar", "wb") as f:
            subprocess.run([stream], stdout=f, check=True)
        first = out / "image-1.tar"
        run(["skopeo", "copy", "--quiet", "--format", "oci", f"docker-archive:{out / 'stream.tar'}",
             f"oci-archive:{first}:localhost/haskoin-store:{self.tags[1]}"])
        (out / "stream.tar").unlink()
        self.ids[1] = config_digest(first)
        # the next revisions: the same image with a label, so that each has an image of its own
        # (relative: buildah reads a FROM oci-archive: path inside the build context, never an absolute one)
        for n in (2, 3):
            (out / f"Containerfile.{n}").write_text(f"FROM oci-archive:{first.name}\nLABEL release-test=revision-{n}\n")
            tmp = f"localhost/dp-vm-image:{n}"
            run(["podman", "build", "-q", "--format", "oci", "-t", tmp, "-f", out / f"Containerfile.{n}", out])
            archive = out / f"image-{n}.tar"
            run(["skopeo", "copy", "--quiet", "--format", "oci", f"containers-storage:{tmp}",
                 f"oci-archive:{archive}:localhost/haskoin-store:{self.tags[n]}"])
            run(["podman", "rmi", tmp])
            self.ids[n] = config_digest(archive)
        for n in (1, 2, 3):
            run([pk / "build", "--commit", sha, "--release", x, "--revision", n, "--image", out / f"image-{n}.tar",
                 "--out", out / f"p{n}", "--prefix", f"dp-vm-build{n}"])
        # the repository: a throwaway key, never the real one
        home = self.run / "gnupg"
        home.mkdir(mode=0o700)
        env = {"GNUPGHOME": str(home), "PATH": "/usr/bin:/bin"}
        subprocess.run(["gpg", "--batch", "--quiet", "--passphrase", "", "--quick-generate-key",
                        "package-vm throwaway <throwaway@example.org>", "ed25519", "sign", "never"], check=True,
                       env=env, stderr=subprocess.DEVNULL)
        key = self.run / "throwaway.key"
        with open(key, "wb") as f:
            subprocess.run(["gpg", "--batch", "--armor", "--export-secret-keys", "throwaway@example.org"],
                           check=True, env=env, stdout=f, stderr=subprocess.DEVNULL)
        key.chmod(0o600)
        subprocess.run(["gpgconf", "--kill", "all"], env=env)
        self.key = key
        self.site.mkdir()
        self.add_to_repo(1)
        # the script, served from here as the one-liner serves it from GitHub
        (self.site / "test").mkdir()
        (self.site / "test" / "install-pod").write_bytes((self.repo / "scripts" / "install-pod").read_bytes())
        self.server = subprocess.Popen(["python3", "-m", "http.server", str(self.port), "--bind", "127.0.0.1",
                                        "-d", str(self.site)], stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL, preexec_fn=die_with_parent)

    def add_to_repo(self, n):
        run([self.repo / "packaging" / "repo", "--key", self.key, "--other-key", "--site", self.site, "--channel",
             "release", "--add", self.run / "build" / f"p{n}", "--url", self.url],
            env={"PATH": "/usr/bin:/bin:" + str(__import__("os").environ["HOME"]) + "/.nix-profile/bin",
                 "HOME": str(__import__("os").environ["HOME"]), "PACKAGING_REPO_PREFIX": "dp-vm-repo"})

    # -- the machine

    def machine(self):
        self.vm.make()
        self.vm.boot()
        self.sh(f"curl -fsS {self.url}/keys/haskoin-store.asc | head -1")

    def recipe(self):
        """The recipe of docs/packages.md, with the address of this repository for packages.haskoin.com."""
        if self.fedora:
            return (f"sudo curl -fsSLo /etc/yum.repos.d/haskoin-store.repo {self.url}/keys/haskoin-store.repo && "
                    "sudo dnf install -y haskoin-store-btcreg")
        return (f"sudo install -d /etc/apt/keyrings && "
                f"sudo curl -fsSLo /etc/apt/keyrings/haskoin-store.asc {self.url}/keys/haskoin-store.asc && "
                f"sudo curl -fsSLo /etc/apt/sources.list.d/haskoin-store.sources "
                f"{self.url}/keys/{self.family}.sources && "
                ". /etc/os-release && sudo sed -i \"s/^Suites: .*/Suites: $VERSION_CODENAME/\" "
                "/etc/apt/sources.list.d/haskoin-store.sources && "
                "sudo apt-get update && sudo apt-get install -y haskoin-store-btcreg")

    def script(self, flags):
        """scripts/install-pod as the one-liner runs it, from this computer, with the test variables."""
        self.sh(f"curl -fsS -o install-pod {self.url}/test/install-pod && "
                f"curl -fsS -o packages.key {self.url}/keys/haskoin-store.asc", echo=False)
        out = self.sh(f"HASKOIN_PACKAGES_URL={self.url} HASKOIN_PACKAGES_KEY=$PWD/packages.key "
                      f"bash install-pod --no-prompt --mode system {flags}", timeout=3600)
        self.said += out
        return out

    def install(self):
        self.sh(self.recipe(), timeout=3600)
        self.script("--networks bchreg")
        for net in NETS:
            if not self.installed(self.pkg("store", net)):
                raise RuntimeError(f"{self.pkg('store', net)} is not installed")

    def start(self):
        if not self.fedora:
            for net in NETS:
                self.until(f"{net}: the pod runs, with no command", 600, lambda net=net: self.running(net))
            return
        self.until("bchreg: the pod runs, the script started it", 600, lambda: self.running("bchreg"))
        if self.running("btcreg"):
            raise RuntimeError("btcreg runs after a plain dnf install")
        wanted = lambda net: self.sh(self.systemctl(f"show -p WantedBy --value {self.pod(net)}"), echo=False).strip()
        if wanted("btcreg") or "multi-user.target" not in wanted("bchreg"):
            raise RuntimeError(f"wanted by: btcreg '{wanted('btcreg')}', bchreg '{wanted('bchreg')}'")
        self.sh("sudo mkdir -p /etc/containers/systemd/haskoin-store-btcreg.pod.d && "
                "printf '[Install]\\nWantedBy=multi-user.target\\n' | "
                "sudo tee /etc/containers/systemd/haskoin-store-btcreg.pod.d/10-boot.conf > /dev/null && "
                "sudo systemctl daemon-reload && sudo systemctl start haskoin-store-btcreg-pod")
        self.until("btcreg: the pod runs after the three lines", 600, lambda: self.running("btcreg"))

    def mine(self, net, blocks):
        node = self.pkg("node", net)
        chain = {"btcreg": "btc", "bchreg": "bch"}[net]
        self.sh(self.podman(f"exec {node} bitcoin-cli-{chain} -conf=/etc/haskoin/{net}/bitcoin.conf "
                            f"-datadir=/home/haskoin/.bitcoin generatetoaddress {blocks} "
                            "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"), echo=False)

    def healthy(self):
        # IPv4 only: a pod of the machine is on Podman's bridge network, which is IPv4 only, and the kernel cannot
        # forward [::1] into a container; a PublishPort= on [::1] gets no rule from netavark (checked, Podman 6.2)
        from pod_vm import PORTS
        for net in NETS:
            self.until(f"{net}: node answers", 900, lambda net=net: self.vm.ok(
                "tester", self.podman(f"healthcheck run {self.pkg('node', net)}")))
            self.mine(net, 101)
            self.at(net, 101)
            self.sh(f"timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/{PORTS[net][0]}'")
        self.checks.note("IPv4 only: a pod of the machine is on Podman's bridge, which is IPv4 only")

    def image_is_ours(self, n=1):
        tag = f"localhost/haskoin-store:{self.tags[n]}"
        got = self.sh(self.podman(f"image inspect -f '{{{{.Id}}}}' {tag}"), echo=False).strip()
        if got != self.ids[n]:
            raise RuntimeError(f"{tag} has ID {got}, the checkout's image {self.ids[n]}")
        for net in NETS:
            used = self.sh(self.podman(f"container inspect -f '{{{{.ImageName}}}}' {self.pkg('store', net)}"),
                           echo=False).strip()
            if tag not in used:
                raise RuntimeError(f"{net}'s store runs {used}, not {tag}")

    def after_reboot(self):
        self.vm.reboot()
        for net in NETS:
            self.until(f"{net}: the pod is back", 600, lambda net=net: self.running(net))
            self.at(net, 101)

    def restarts_since(self, net, since):
        out = self.sh(f"sudo journalctl --no-pager -o cat --since {shlex.quote(since)} -u {self.pod(net)}",
                      echo=False)
        return len(re.findall(r"^Started ", out, re.M))

    def upgrade_to(self, n, how):
        before = {net: self.sh(self.systemctl(f"show -p InvocationID --value {self.pod(net)}"), echo=False).strip()
                  for net in NETS}
        since = self.sh("date '+%Y-%m-%d %H:%M:%S'", echo=False).strip()
        self.add_to_repo(n)
        if how == "package manager":
            self.sh("sudo apt-get update && sudo apt-get upgrade -y" if not self.fedora
                    else "sudo dnf upgrade -y --refresh", timeout=3600)
        else:
            self.script("--networks bchreg")
            self.sh("sudo apt-get install -y --only-upgrade haskoin-store-btcreg haskoin-store-container"
                    if not self.fedora else "sudo dnf upgrade -y --refresh haskoin-store-btcreg",
                    timeout=3600)
        for net in NETS:
            self.until(f"{net}: back on the new image", 900, lambda net=net: self.sh(
                self.systemctl(f"show -p InvocationID --value {self.pod(net)}"), echo=False).strip()
                != before[net] and self.running(net))
            if (count := self.restarts_since(net, since)) != 1:
                raise RuntimeError(f"{net}: the pod started {count} times, not once, in the upgrade")
        # an active pod unit is only its infra container: the store's starts after its node is healthy
        for net in NETS:
            self.at(net, 101)
        self.image_is_ours(n)
        old = f"localhost/haskoin-store:{self.tags[n - 1]}"
        self.until("the old image is gone", 300, lambda: not self.vm.ok("tester", self.podman(f"image exists {old}")))

    def upgrades(self):
        self.upgrade_to(2, "package manager")
        self.upgrade_to(3, "script")

    # -- outside Valkey and node

    def outside(self):
        for net in ("btcreg",):
            since = self.sh("date '+%Y-%m-%d %H:%M:%S'", echo=False).strip()
            self.sh(self.pm_cmd("remove", self.pkg("valkey", net), self.pkg("node", net)), timeout=1800)
            # refresh starts the pod again without them (spec 5); with no node configured yet the store
            # stops, and with it the pod on Podman 5, until the drop-ins below are in (docs/packages.md)
            self.until(f"{net}: the pod started again, without them", 300,
                       lambda: self.restarts_since(net, since) >= 1)
            self.until(f"{net}: the store says it has no node", 300, lambda: "No node was given" in self.sh(
                f"sudo journalctl --no-pager -o cat --since {shlex.quote(since)} -u {self.pkg('store', net)}",
                echo=False))
        gateway = self.sh(self.podman("network inspect podman -f '{{(index .Subnets 0).Gateway}}'"),
                          echo=False).strip()
        self.sh(self.pm_cmd("install", "valkey" if self.fedora else "valkey-server"), timeout=1800)
        conf = "/etc/valkey/valkey.conf"
        self.sh("sudo openssl rand -hex 32 | sudo tee /root/valkey.secret > /dev/null && "
                f"printf 'bind 127.0.0.1 -{gateway}\\nrequirepass %s\\nmaxmemory 2gb\\nmaxmemory-policy volatile-lru\\n"
                "save \"\"\\nappendonly no\\n' \"$(sudo cat /root/valkey.secret)\" | "
                f"sudo tee -a {conf} > /dev/null && sudo systemctl restart "
                f"{'valkey' if self.fedora else 'valkey-server'}")
        self.firewall(6379, 18443, 28332)
        folder = "/srv/haskoin"
        self.sh(f"sudo mkdir -p {folder}/node && sudo chown 1001:1001 {folder}/node")
        if self.fedora:
            self.sh("sudo dnf install -y policycoreutils-python-utils && "
                    f"sudo semanage fcontext -a -t container_ro_file_t '{folder}(/.*)?' && "
                    f"sudo restorecon -R {folder}")
        pw = self.sh("openssl rand -hex 32", echo=False).strip()
        salt = self.sh("openssl rand -hex 16", echo=False).strip()
        digest = self.sh(f"printf %s {pw} | openssl dgst -sha256 -hmac {salt} -r | cut -d ' ' -f 1",
                         echo=False).strip()
        conf = (f"regtest=1\\nserver=1\\ndisablewallet=0\\nlisten=0\\nlistenonion=0\\n[regtest]\\n"
                f"rpcbind={gateway}\\nrpcbind=127.0.0.1\\nrpcallowip=127.0.0.1\\nrpcallowip=10.0.0.0/8\\n"
                f"rpcauth={RPC_USER}:{salt}${digest}\\nzmqpubhashblock=tcp://{gateway}:28332\\n"
                f"zmqpubsequence=tcp://{gateway}:28332\\n")
        self.sh(f"printf '{conf}' | sudo tee {folder}/node/bitcoin.conf > /dev/null && sudo chown 1001:1001 "
                f"{folder}/node/bitcoin.conf")
        image = f"localhost/haskoin-store:{self.tags[3]}"
        self.sh(self.podman(f"run -d --name dp-node --network host --security-opt label=disable --user 1001:1001 "
                            f"-v {folder}/node:/data {image} bitcoind-btc -conf=/data/bitcoin.conf -datadir=/data"))
        cli = (f"sudo podman exec dp-node bitcoin-cli-btc -regtest -datadir=/data -conf=/data/bitcoin.conf -rpcconnect=127.0.0.1 -rpcuser={RPC_USER} "
               f"-rpcpassword={pw} ")
        self.until("the hand-run node answers", 300, lambda: self.vm.ok("tester", cli + "getblockcount"))
        self.sh(cli + "-named createwallet wallet_name=w descriptors=true", check=False, echo=False)
        self.sh(cli + "generatetoaddress 101 mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn", echo=False)
        # the drop-ins of docs/packages.md: the node's RPC in a secret, its blocks mounted read only
        blocks = f"{folder}/node/regtest/blocks"
        self.sh(f"printf 'http://{RPC_USER}:%s@host.containers.internal:18443/' {pw} | "
                "sudo podman secret create --replace haskoin-store-btcreg-node-rpc - && "
                "printf 'redis://:%s@host.containers.internal:6379' "
                "\"$(sudo cat /root/valkey.secret)\" | sudo podman secret create --replace "
                "haskoin-store-btcreg-redis -")
        self.sh("sudo mkdir -p /etc/containers/systemd/haskoin-store-btcreg.container.d && "
                "printf %s " + shlex.quote(
                    "[Unit]\nRequiresMountsFor=" + blocks + "\n[Container]\n"
                    "Secret=haskoin-store-btcreg-node-rpc,type=env,target=NODE_RPC\n"
                    "Secret=haskoin-store-btcreg-redis,type=env,target=REDIS_URL\n"
                    f"Environment=NODE_BLOCKS={blocks}\nVolume={blocks}:{blocks}:ro\n")
                + " | sudo tee /etc/containers/systemd/haskoin-store-btcreg.container.d/outside.conf > /dev/null")
        # another node: the store's database names its node's block files, so it starts afresh (docs/packages.md)
        self.sh(self.systemctl(f"stop {self.pod('btcreg')}") + " && " + self.podman("volume rm haskoin-store-btcreg"),
                timeout=900)
        self.sh("sudo systemctl daemon-reload && " + self.systemctl(f"start {self.pod('btcreg')}"), timeout=900)
        self.at("btcreg", 101, 900)
        if self.vm.ok("tester", self.podman(f"exec {self.pkg('store', 'btcreg')} touch {blocks}/dp-write")):
            raise RuntimeError("the store wrote to the node's block folder")
        keys = self.sh("sudo valkey-cli -a \"$(sudo cat /root/valkey.secret)\" --no-auth-warning dbsize",
                       echo=False)
        if int(keys.split()[-1]) == 0:
            raise RuntimeError("the store wrote nothing to the machine's Valkey")
        # back to the packaged node and Valkey
        self.sh("sudo podman rm -f dp-node; sudo rm -f /etc/containers/systemd/haskoin-store-btcreg.container.d/"
                "outside.conf; sudo podman secret rm haskoin-store-btcreg-node-rpc haskoin-store-btcreg-redis; "
                "sudo rm -rf /srv/haskoin")

    def firewall(self, *ports):
        if self.vm.ok("tester", "systemctl is-active --quiet firewalld"):
            self.sh("sudo firewall-cmd --zone=podman --add-port=" + " --add-port=".join(f"{p}/tcp" for p in ports))

    def pm_cmd(self, action, *packages):
        return f"sudo {self.pm} {action} -y {' '.join(packages)}"

    # -- removal and purge

    def remove_script(self):
        out = self.script("--remove --networks bchreg")
        if "bchreg" not in out:
            raise RuntimeError("the script did not name bchreg on removal")
        for part in ("store", "node", "valkey"):
            if self.installed(self.pkg(part, "bchreg")):
                raise RuntimeError(f"{self.pkg(part, 'bchreg')} is still installed")
        for name in sum(self.volumes("bchreg").values(), []):
            if not self.have_volume(name):
                raise RuntimeError(f"volume {name} was deleted by --remove")

    def whole_again(self):
        self.sh(self.pm_cmd("install", *(self.pkg(p, "btcreg") for p in ("store", "valkey", "node"))), timeout=3600)
        self.until("btcreg: the pod runs, whole", 900, lambda: self.running("btcreg"))
        self.until("btcreg: its node answers", 900, lambda: self.vm.ok(
            "tester", self.podman(f"healthcheck run {self.pkg('node', 'btcreg')}")))

    def purges(self):
        self.whole_again()
        for name in sum(self.volumes("btcreg").values(), []):
            if not self.have_volume(name):
                raise RuntimeError(f"volume {name} is missing before the purges")
        self.sh("sudo apt-get purge -y " + self.pkg("node", "btcreg"), timeout=1800)
        if self.have_volume(self.volumes("btcreg")["node"][0]):
            raise RuntimeError("the node's volume is still there after its purge")
        for name in self.volumes("btcreg")["store"]:
            if not self.have_volume(name):
                raise RuntimeError(f"volume {name}: the node's purge deleted it")
        self.until("the pod runs without a node", 300, lambda: self.running("btcreg"))
        self.sh("sudo apt-get purge -y " + self.pkg("store", "btcreg"), timeout=1800)
        for name in sum(self.volumes("btcreg").values(), []):
            if self.have_volume(name):
                raise RuntimeError(f"volume {name} is still there after the purge of btcreg")
        for name in self.volumes("bchreg")["store"] + self.volumes("bchreg")["node"]:
            if not self.have_volume(name):
                raise RuntimeError(f"volume {name} of bchreg is gone before its purge")
        self.sh("sudo apt-get purge -y " + " ".join(self.pkg(p, "bchreg") for p in ("store", "node", "valkey")),
                timeout=1800)
        for name in sum(self.volumes("bchreg").values(), []):
            if self.have_volume(name):
                raise RuntimeError(f"volume {name} is still there after the purge of bchreg")

    def fedora_remove(self):
        self.whole_again()
        self.sh(self.pm_cmd("remove", *(self.pkg(p, "btcreg") for p in ("store", "valkey", "node"))), timeout=1800)
        for name in sum(self.volumes("btcreg").values(), []):
            if not self.have_volume(name):
                raise RuntimeError(f"volume {name} deleted by dnf remove")
        for net in NETS:
            names = sum(self.volumes(net).values(), [])
            self.sh(self.podman("volume rm " + " ".join(names)))
            if any(self.have_volume(n) for n in names):
                raise RuntimeError(f"podman volume rm left a volume of {net}")

    # -- the run

    def main(self):
        c = self.checks
        steps = [
            ("host: the packages and the signed repository, served on 127.0.0.1", self.build),
            ("machine: image verified, disk, boot", self.machine),
            ("1: btcreg by the recipe, bchreg by the script", self.install),
            ("2: which pods run, and which would at boot", self.start),
            ("3: healthy at 101 blocks, P2P and API over IPv4", self.healthy),
            ("4: the image is the checkout's", self.image_is_ours),
            ("5: a reboot: both pods back", self.after_reboot),
            ("6: upgrades: the package manager, then the script", self.upgrades),
            ("7: outside Valkey and node", self.outside),
            ("8: the script's --remove of bchreg", self.remove_script),
        ]
        steps += [("9: purges", self.purges)] if not self.fedora else [("10: dnf remove, then podman volume rm",
                                                                       self.fedora_remove)]
        if self.fedora:
            steps.append(("11: SELinux enforcing, no denial", self.selinux))
        try:
            for i, (name, fn) in enumerate(steps):
                c.run(name, fn)
                if self.stop_after is not None and i + 1 >= self.stop_after:
                    c.note(f"stopped after {i + 1} steps (--stop-after)")
                    break
        finally:
            if self.server:
                self.server.terminate()
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("tester", "sudo podman ps -a; sudo journalctl --no-pager -n 120 -u 'haskoin-store-*' || true",
                   check=False)
