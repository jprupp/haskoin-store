"""pod-layouts: two of the pod's three layouts for real (docs/installing.md,
"The three layouts of a pod"), for the machine (install --system), in a
fresh virtual machine of Ubuntu 26.04; the full layout is pod-system's.

The images are those that containers/pod/archive writes from HEAD (or
--images DIR, a folder of them), installed with containers/pod/install
--system --image from a copy of HEAD's source, as the pod packages do.

  1. Valkey of the distribution, on the machine, with a password of
     characters that a URL escapes (@ / : % and a space). It listens on
     the gateway of the pods' bridge, 10.89.88.1, where the pods reach the
     machine. Before any pod the bridge does not exist, and Valkey cannot
     start there; with net.ipv4.ip_nonlocal_bind=1 it can, as it must at
     every boot, when it starts before the pods.
  2. redis: the pod of bchreg with its node and store and the machine's
     Valkey (--redis redis://10.89.88.1:6379 --redis-auth FILE); 101
     blocks mined, /health 200 at 101; the store's keys in that Valkey,
     the pod's own Valkey not running.
  3. store: a plain node of Bitcoin Core on the machine, outside any pod
     (a unit of the machine running bitcoind of the btcreg image, on the
     machine's network, its RPC and ZeroMQ on 10.89.88.1); the pod of
     btcreg with the store alone, following it by its RPC (a password in
     a file, escaped too), its ZeroMQ and its blocks folder, with the same
     Valkey (database 1); 101 blocks mined, /health 200 at 101; neither
     node nor Valkey of the pod running.
  4. A reboot, nobody logged in: Valkey, the plain node and both pods back
     by themselves; a block more on each node, followed (height 102).
"""

import shlex
import shutil
import subprocess
import time

from checks import Checks, log
from vm import DISTROS, Machine

NETS = ("btcreg", "bchreg")
GATEWAY = "10.89.88.1"
# throwaway passwords of this run's machine, with the characters that a URL
# escapes; the Redis password holds a colon, so its file starts with one
REDIS_PW = "p@ss/w:rd %x"
NODE_PW = "n0de/p@ss %y"
NODE_RPC_PORT = 18443
ZMQ_PORT = 28332


class PodLayoutsVm:
    def __init__(self, repo, cache, keep, cpus, memory, images=None):
        self.distro = DISTROS["ubuntu"]
        self.repo = repo
        self.keep = keep
        self.images = images
        self.run = cache / "runs" / f"pod-layouts-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = Machine(self.distro, cache, self.run, cpus, memory)
        self.checks = Checks(f"pod-layouts: {self.distro.name}", self.diagnostics)

    def main(self):
        c = self.checks
        try:
            self.run.mkdir(parents=True)
            c.run("images of btcreg and bchreg (containers/pod/archive)", self.archives)
            c.run("machine: boot; Podman and Valkey of Ubuntu; the source and images copied in", self.machine)
            c.run("Valkey on 10.89.88.1: refused with no bridge, started with ip_nonlocal_bind", self.valkey)
            c.run("redis layout: bchreg's node and store, the machine's Valkey; /health 200", self.redis_layout)
            c.run("store layout: btcreg's store alone, a plain node of the machine; /health 200",
                  self.store_layout)
            c.run("reboot, nobody logged in: all back, a block more followed on each", self.after_reboot)
        finally:
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    # --- the host's side ---------------------------------------------------

    def archives(self):
        if self.images is not None:
            log(f"  the images of {self.images}")
            return
        self.images = self.run / "images"
        self.images.mkdir()
        subprocess.run([str(self.repo / "containers/pod/archive"), "--out", str(self.images), *NETS],
                       check=True)

    def machine(self):
        stage = self.run / "in"
        src = stage / "haskoin-store"
        src.mkdir(parents=True)
        archive = subprocess.Popen(["git", "-C", str(self.repo), "archive", "HEAD"], stdout=subprocess.PIPE)
        subprocess.run(["tar", "-x", "-C", str(src)], stdin=archive.stdout, check=True)
        if archive.wait() != 0:
            raise RuntimeError("git archive failed")
        for net in NETS:
            shutil.copy(self.images / f"haskoin-pod-{net}.tar.xz", stage)
        shutil.copy(self.repo / "scripts/release-tests.d/pod-probe.sh", stage / "pod-probe.sh")
        (stage / "redis.pw").write_text(f":{REDIS_PW}\n")
        (stage / "node-rpc.pw").write_text(f"haskoin-store:{NODE_PW}\n")
        self.vm.make()
        self.vm.boot()
        self.vm.copy_in("tester", stage, "in")
        self.vm.sh("tester", "chmod 600 in/*.pw")
        self.vm.sh("tester", "sudo apt-get install -y podman passt uidmap git curl valkey-server", timeout=1800)

    # --- the machine's side ------------------------------------------------

    def probe(self, *args, check=True):
        return self.vm.sh("tester", "sudo bash in/pod-probe.sh " + " ".join(args), check=check, echo=False)

    def until(self, what, limit, script):
        start = time.monotonic()
        while not self.vm.ok("tester", script):
            if time.monotonic() - start > limit:
                raise RuntimeError(f"{what}: not after {limit} s")
            time.sleep(2)
        return time.monotonic() - start

    def at_height(self, net, height, limit=300):
        self.until(f"{net}: /health", limit, f"sudo bash in/pod-probe.sh health {net}")
        start = time.monotonic()
        while True:
            got = self.probe("height", net, check=False).strip()
            if got == str(height):
                log(f"  {net}: /health 200 at {height}")
                return
            if time.monotonic() - start > limit:
                raise RuntimeError(f"{net}: the store at {got!r}, not {height}")
            time.sleep(2)

    def valkey_cli(self, command):
        # the password on the input, never on a command line
        return self.vm.sh("tester", f"printf '%s\\n' {shlex_quote('AUTH ' + quoted(REDIS_PW))} {command} "
                          f"| valkey-cli -h 127.0.0.1 2>&1 | tail -1", echo=False).strip()

    def valkey(self):
        conf = "/etc/valkey/valkey.conf"
        self.vm.sh("tester", f"sudo sed -i -e 's/^bind .*/bind 127.0.0.1 {GATEWAY}/' -e 's/^protected-mode .*/"
                   f"protected-mode yes/' {conf}")
        self.vm.sh("tester", f"echo {shlex_quote('requirepass ' + quoted(REDIS_PW))} | sudo tee -a {conf} > /dev/null")
        # no pod yet, so no bridge: Valkey cannot listen on its gateway
        self.vm.sh("tester", f"! ip -br addr show to {GATEWAY} | grep -q .")
        self.vm.sh("tester", "sudo systemctl restart valkey-server", check=False)
        time.sleep(3)
        if self.vm.ok("tester", "systemctl is-active -q valkey-server"):
            self.checks.note("Valkey started on 10.89.88.1 with no bridge and no ip_nonlocal_bind")
        else:
            log("  as expected: no bridge, no Valkey on its gateway")
            self.vm.sh("tester", "sudo journalctl --no-pager -n 3 -u valkey-server")
        self.vm.sh("tester", "echo net.ipv4.ip_nonlocal_bind=1 | sudo tee /etc/sysctl.d/90-haskoin-store.conf "
                   "&& sudo sysctl -q --system")
        self.vm.sh("tester", "sudo systemctl reset-failed valkey-server; sudo systemctl restart valkey-server "
                   "&& systemctl is-active valkey-server")
        if self.valkey_cli("PING") != "PONG":
            raise RuntimeError("Valkey does not answer with its password")

    def redis_layout(self):
        start = time.monotonic()
        self.vm.sh("tester", f"sudo in/haskoin-store/containers/pod/install --system --image "
                   f"in/haskoin-pod-bchreg.tar.xz --redis redis://{GATEWAY}:6379 --redis-auth in/redis.pw bchreg",
                   timeout=1800)
        log(f"  installed in {time.monotonic() - start:.0f} s")
        took = self.until("bchreg's node RPC", 600, "sudo bash in/pod-probe.sh mine bchreg 101")
        log(f"  the node answered {took:.0f} s after")
        self.at_height("bchreg", 101)
        self.vm.sh("tester", "sudo grep -c '%40' /etc/containers/systemd/haskoin-bchreg-store.container.d/"
                   "secrets.env")
        keys = self.valkey_cli("DBSIZE")
        if not keys.isdigit() or int(keys) == 0:
            raise RuntimeError(f"no key of the store in the machine's Valkey: {keys!r}")
        log(f"  {keys} keys in the machine's Valkey")
        self.not_running("bchreg", ["valkey"])

    def not_running(self, net, parts):
        for part in parts:
            if self.vm.ok("tester", f"sudo podman container exists haskoin-{net}-{part} && "
                          f"[ \"$(sudo podman inspect -f '{{{{.State.Running}}}}' haskoin-{net}-{part})\" = true ]"):
                raise RuntimeError(f"haskoin-{net}-{part} runs, in a layout that leaves it out")

    def plain_node(self):
        """bitcoind of the btcreg image on the machine's network, as a unit
        of the machine: its own data in /srv/plain-node, its RPC and
        ZeroMQ on the bridge's gateway."""
        image = self.vm.sh("tester", "sudo podman load -i in/haskoin-pod-btcreg.tar.xz 2> /dev/null | "
                           "sed -n 's/^Loaded image: //p' | head -1", echo=False).strip()
        rpcauth = self.vm.sh("tester", "python3 -I -c " + shlex_quote(
            "import hmac, secrets; s = secrets.token_hex(16); "
            f"print('haskoin-store:' + s + '$' + hmac.new(s.encode(), {NODE_PW!r}.encode(), 'sha256').hexdigest())"),
            echo=False).strip().splitlines()[-1]
        if not image:
            raise RuntimeError("podman load named no image")
        # a name of its own: the installer prunes the pods' images that it
        # no longer runs, a name of theirs with them
        self.vm.sh("tester", f"sudo podman tag {image} localhost/plain-node:test")
        image = "localhost/plain-node:test"
        # the node runs as haskoin-store (the pod of bchreg made the user),
        # whose store reads the node's files
        ids = self.vm.sh("tester", "echo $(id -u haskoin-store):$(id -g haskoin-store)", echo=False).strip()
        args = [
            "-regtest", "-datadir=/data", "-server", "-listen=0", "-disablewallet",
            "-coinstatsindex", "-printtoconsole",
            "-rpcbind=127.0.0.1", f"-rpcbind={GATEWAY}", "-rpcallowip=127.0.0.1", "-rpcallowip=10.89.88.0/24",
            f"-rpcauth={rpcauth}",
            f"-zmqpubhashblock=tcp://{GATEWAY}:{ZMQ_PORT}", f"-zmqpubsequence=tcp://{GATEWAY}:{ZMQ_PORT}",
        ]
        unit = "\n".join([
            "[Unit]",
            "Description=a plain node of regtest, outside the pods",
            "After=network-online.target",
            "Wants=network-online.target",
            "[Service]",
            f"ExecStart=/usr/bin/podman run --rm --replace --pull=never --name plain-node --network host --user {ids} "
            f"-v /srv/plain-node:/data {image} bitcoind " + " ".join(args).replace("$", "$$"),
            "ExecStop=/usr/bin/podman stop -t 60 plain-node",
            "Restart=always",
            "[Install]",
            "WantedBy=multi-user.target",
        ]) + "\n"
        (self.run / "unit").mkdir()
        (self.run / "unit" / "plain-node.service").write_text(unit)
        self.vm.copy_in("tester", self.run / "unit", "unit")
        self.vm.sh("tester", "sudo install -m 644 unit/plain-node.service /etc/systemd/system/ && "
                   f"sudo mkdir -p /srv/plain-node/regtest/blocks && sudo chown -R {ids} /srv/plain-node && "
                   "sudo systemctl daemon-reload && sudo systemctl enable --now plain-node")
        cookie = "/srv/plain-node/regtest/.cookie"
        self.until("the plain node's RPC", 300, f"sudo test -f {cookie}")
        mine = ("printf 'user = \"%s\"\\n' \"$(sudo cat /srv/plain-node/regtest/.cookie)\" | curl -sf "
                "--max-time 30 --config - --data-binary '{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":"
                "\"generatetoaddress\",\"params\":[COUNT,\"mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn\"]}' "
                f"http://127.0.0.1:{NODE_RPC_PORT}/ > /dev/null")
        self.mine_plain = lambda n: self.until("plain node: mined", 120, mine.replace("COUNT", str(n)))
        self.mine_plain(101)

    def store_layout(self):
        self.plain_node()
        start = time.monotonic()
        self.vm.sh("tester", f"sudo in/haskoin-store/containers/pod/install --system --image "
                   f"in/haskoin-pod-btcreg.tar.xz --redis redis://{GATEWAY}:6379/1 --redis-auth in/redis.pw "
                   f"--node-rpc http://{GATEWAY}:{NODE_RPC_PORT}/ --node-rpc-auth in/node-rpc.pw "
                   f"--node-blocks /srv/plain-node/regtest/blocks btcreg", timeout=1800)
        log(f"  installed in {time.monotonic() - start:.0f} s")
        self.at_height("btcreg", 101, 600)
        self.not_running("btcreg", ["node", "valkey"])

    def after_reboot(self):
        self.vm.reboot()
        for net in NETS:
            took = self.until(f"{net}: /health after the reboot", 600, f"sudo bash in/pod-probe.sh health {net}")
            log(f"  {net}: /health 200 {took:.0f} s after the machine answered")
        self.probe("mine", "bchreg", "1")
        self.mine_plain(1)
        for net in NETS:
            self.at_height(net, 102)

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", "sudo systemctl --no-pager status valkey-server plain-node 'haskoin-*' || true")
        self.vm.sh("checker", "sudo journalctl --no-pager -n 60 -u valkey-server -u plain-node "
                   + " ".join(f"-u haskoin-{n}-store -u haskoin-{n}-node" for n in NETS) + " || true")


def quoted(text):
    """text as one argument of Valkey's configuration and of its command line."""
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


shlex_quote = shlex.quote
