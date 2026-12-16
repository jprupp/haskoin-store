"""nix-install-vm: the recipe "Nix, on any Linux" of docs/installing.md, typed as written in a fresh virtual
machine, as the machine's ordinary user with sudo, on the network btcreg (the doc's "Another network" table and
its btcreg bitcoin.conf, PORT=3004, HOST=127.0.0.1).

THE COMMANDS BELOW MIRROR docs/installing.md AND MUST CHANGE WITH IT. What differs from the doc, and why:

  - `btc` is replaced by `btcreg` everywhere, the settings and the unit are the doc's btcreg ones, and
    `v3.0.0` is replaced by --ref (master by default; a published commit to test the binary cache). A ref
    that the cache does not serve compiles: it takes hours (the timeout is 3 h), hence 8 processors, 16 GB
    and an 80 GB disk;
  - the official installer is given --yes, as no one is at the keyboard to confirm; with Fedora's own packages
    it is not needed;
  - `journalctl -f` is run as `journalctl --no-pager -n 20`, as a follow never ends.

On Fedora, if a unit fails with 203/EXEC the doc's Troubleshooting lines (semanage, restorecon) are applied, and
the run says so in its notes. At the end, no SELinux denial since the recipe's last step.

Each step of the doc is one line of the summary. After step 3, Nix in the machine is asked where the store and the
node came from (nix path-info --sigs): each must carry the signature of the project's binary cache and must not be
marked as built there, or the check fails naming what was compiled (a note instead with --allow-compile, for a
ref that is not published, or when the cache cannot be reached: Nix then builds, as fallback = true
asks). Then, in order: 101 blocks and /health with "ok": true; a reboot (the doc promises
"now and at every boot"); the doc's removal.
"""

import json
import time

from checks import Checks, log
from vm import DISTROS, CommandFailed, Machine

NET = "btcreg"
PORT = 3004
DATADIR = f"/var/lib/haskoin-store/{NET}/.bitcoin"
BITCOIN_CLI = f"sudo -u haskoin-store /nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoin-cli -datadir={DATADIR}"
UNITS = [f"haskoin-{NET}-{part}" for part in ("store", "valkey", "node")]
HOURS = 3600

STEP1 = {
    # --yes: the installer asks for a confirmation on the terminal, and there is none
    "ubuntu": """sudo apt-get update
sudo apt-get install -y curl xz-utils jq
sh <(curl --proto '=https' --tlsv1.2 -L https://nixos.org/nix/install) --daemon --yes
""",
    "fedora": """sudo dnf install -y nix nix-daemon jq policycoreutils-python-utils
sudo semanage fcontext -a -t var_run_t '/nix/var/nix/daemon-socket(/.*)?'
sudo semanage fcontext -a -t bin_t '/nix/store/[^/]+/s?bin(/.*)?'
sudo semanage fcontext -a -t lib_t '/nix/store/[^/]+/lib(/.*)?'
sudo semanage fcontext -a -t etc_t '/nix/store/[^/]+/etc(/.*)?'
sudo semanage fcontext -a -t usr_t '/nix/store/[^/]+/share(/.*)?'
sudo restorecon -R /nix
sudo systemctl enable --now nix-daemon.socket
""",
}
STEP1["ubuntu-latest"] = STEP1["ubuntu"]

STEP2 = """sudo tee -a /etc/nix/nix.conf <<'EOF'
extra-experimental-features = nix-command flakes
extra-substituters = https://packages.haskoin.com/nix
extra-trusted-public-keys = packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=
fallback = true
EOF
sudo systemctl restart nix-daemon
"""

# one build a command, each with its own time
STEP3 = [
    ("haskoin-store", "haskoin-store", 3 * HOURS),
    ("haskoin-bitcoind", "bitcoind", HOURS),
    ("haskoin-valkey", "valkey", HOURS),
]
STEP3_COMMAND = """sudo -i nix build --no-link --profile /nix/var/nix/profiles/{profile} \\
  github:jprupp/haskoin-store/{ref}#{package}
"""
# the profiles of step 3 that must come from the project's binary cache (valkey comes from cache.nixos.org),
# and the name of the cache's key (nix/nix-cache)
FROM_CACHE = ["haskoin-store", "haskoin-bitcoind"]
CACHE_KEY_NAME = "packages.haskoin.com-1"
CACHE_URL = "https://packages.haskoin.com/nix"

STEP4 = """sudo useradd --system --user-group --home-dir /var/lib/haskoin-store \\
  --shell /usr/sbin/nologin haskoin-store
sudo install -d -m 0755 /var/lib/haskoin-store
sudo install -d -o haskoin-store -g haskoin-store -m 0750 \\
  /var/lib/haskoin-store/btcreg /var/lib/haskoin-store/btcreg/.bitcoin
"""

STEP5 = """sudo tee /var/lib/haskoin-store/btcreg/.bitcoin/bitcoin.conf <<'EOF'
regtest=1

[regtest]
server=1
listen=1
bind=127.0.0.1
port=18444
rpcport=18443
coinstatsindex=1
disablewallet=1
printtoconsole=1
zmqpubhashblock=unix:/run/haskoin-btcreg-node/zmq.sock
zmqpubsequence=unix:/run/haskoin-btcreg-node/zmq.sock
txindex=0
blockfilterindex=0
txospenderindex=0
peerbloomfilters=0
peerblockfilters=0
rest=0
natpmp=0
listenonion=0
i2pacceptincoming=0
cjdnsreachable=0
EOF
"""

STEP6 = """sudo install -d -m 0755 /etc/haskoin-store
sudo tee /etc/haskoin-store/btcreg-valkey.conf <<'EOF'
port 0
unixsocket /run/haskoin-btcreg-valkey/valkey.sock
unixsocketperm 700
protected-mode yes
supervised systemd
daemonize no
appendonly no
save ""
logfile ""
dir /tmp
maxmemory 2gb
maxmemory-policy volatile-lru
EOF
"""

STEP7 = """sudo tee /etc/systemd/system/haskoin-btcreg.target <<'EOF'
[Unit]
Description=haskoin-store on Bitcoin

[Install]
WantedBy=multi-user.target
EOF

sudo tee /etc/systemd/system/haskoin-btcreg-node.service <<'EOF'
[Unit]
Description=haskoin-store on Bitcoin: Bitcoin Core
PartOf=haskoin-btcreg.target
Wants=network-online.target
After=network-online.target

[Service]
User=haskoin-store
Group=haskoin-store
ExecStart=/nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoind -datadir=/var/lib/haskoin-store/btcreg/.bitcoin
RuntimeDirectory=haskoin-btcreg-node
RuntimeDirectoryMode=0750
TimeoutStopSec=600
Restart=on-failure
PrivateTmp=yes
ProtectSystem=full
ProtectHome=yes
NoNewPrivileges=yes
PrivateDevices=yes
MemoryDenyWriteExecute=yes

[Install]
WantedBy=haskoin-btcreg.target
EOF

sudo tee /etc/systemd/system/haskoin-btcreg-valkey.service <<'EOF'
[Unit]
Description=haskoin-store on Bitcoin: Valkey
PartOf=haskoin-btcreg.target

[Service]
Type=notify
User=haskoin-store
Group=haskoin-store
ExecStart=/nix/var/nix/profiles/haskoin-valkey/bin/valkey-server /etc/haskoin-store/btcreg-valkey.conf
RuntimeDirectory=haskoin-btcreg-valkey
RuntimeDirectoryMode=0750
Restart=on-failure
PrivateTmp=yes
ProtectSystem=full
ProtectHome=yes
NoNewPrivileges=yes
PrivateDevices=yes
MemoryDenyWriteExecute=yes

[Install]
WantedBy=haskoin-btcreg.target
EOF

sudo tee /etc/systemd/system/haskoin-btcreg-store.service <<'EOF'
[Unit]
Description=haskoin-store on Bitcoin: the store
PartOf=haskoin-btcreg.target
Wants=network-online.target
After=network-online.target haskoin-btcreg-node.service haskoin-btcreg-valkey.service

[Service]
User=haskoin-store
Group=haskoin-store
Environment=NET=btcreg
Environment=HOME=/var/lib/haskoin-store/btcreg
Environment=LANG=C.UTF-8
Environment=REDIS_URL=unix:/run/haskoin-btcreg-valkey/valkey.sock
Environment=PORT=3004
Environment=HOST=127.0.0.1
ExecStart=/nix/var/nix/profiles/haskoin-store/bin/haskoin-store
RuntimeDirectory=haskoin-btcreg
RuntimeDirectoryMode=0750
Restart=always
RestartSec=5
RestartPreventExitStatus=78
PrivateTmp=yes
ProtectSystem=full
ProtectHome=yes
NoNewPrivileges=yes
PrivateDevices=yes

[Install]
WantedBy=haskoin-btcreg.target
EOF
"""

STEP8 = """sudo systemctl daemon-reload
sudo systemctl enable --now haskoin-btcreg-node haskoin-btcreg-valkey haskoin-btcreg-store haskoin-btcreg.target
"""

# the doc's `journalctl -f` followed the log for ever
STEP9 = [
    "curl -s localhost:3004/health | jq",
    "sudo journalctl --no-pager -n 20 -u haskoin-btcreg-store",
    "sudo -u haskoin-store /nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoin-cli \\\n"
    "  -datadir=/var/lib/haskoin-store/btcreg/.bitcoin getblockchaininfo",
]

STEP10 = """sudo -u haskoin-store /nix/var/nix/profiles/haskoin-bitcoind/bin/bitcoin-cli \\
  -datadir=/var/lib/haskoin-store/btcreg/.bitcoin generatetoaddress 101 mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
curl -s localhost:3004/health | jq
"""

REMOVE = """sudo systemctl disable --now haskoin-btcreg-store haskoin-btcreg-valkey \\
  haskoin-btcreg-node haskoin-btcreg.target
sudo rm /etc/systemd/system/haskoin-btcreg-*.service /etc/systemd/system/haskoin-btcreg.target
sudo systemctl daemon-reload
sudo rm /nix/var/nix/profiles/haskoin-{store,bitcoind,valkey}*  # and haskoin-bitcoin-cash-node*
sudo -i nix-collect-garbage
"""

# step 3 on Fedora, and the doc's Troubleshooting
RELABEL = "sudo restorecon -R /nix/store"
SELINUX_FIX = "sudo restorecon -R /nix"


class NixInstallVm:
    def __init__(self, distro, repo, cache, keep, cpus, memory, ref, allow_compile=False):
        self.distro = DISTROS[distro]
        self.repo = repo
        self.keep = keep
        self.ref = ref
        self.allow_compile = allow_compile
        run = cache / "runs" / f"nix-install-{distro}-{time.strftime('%Y%m%d-%H%M%S')}"
        self.vm = Machine(self.distro, cache, run, cpus, memory)
        self.checks = Checks(f"nix-install {distro}: {self.distro.name}, {ref}", self.diagnostics)
        self.fedora = distro == "fedora"
        # when the recipe was done, for the SELinux check
        self.since = None

    def sh(self, script, **kw):
        return self.vm.sh("tester", script, **kw)

    def until(self, what, limit, test):
        deadline = time.monotonic() + limit
        while not test():
            if time.monotonic() > deadline:
                raise RuntimeError(f"after {limit} s: {what}")
            time.sleep(5)
        log(f"  {what}")

    def healthy(self):
        """Whether /health answers with "ok": true."""
        return self.vm.ok("tester", f"curl -s --max-time 10 localhost:{PORT}/health | "
                                    "jq -e '.ok == true' > /dev/null")

    # -- the steps

    def main(self):
        c = self.checks
        try:
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("1. install Nix", self.install_nix)
            c.run("2. flakes and the binary cache", lambda: self.sh(STEP2))
            c.run("3. the programs: nix build, one profile each", self.build)
            c.run("3. downloaded from the binary cache, not compiled", self.downloaded)
            c.run("4. the user and its folders", lambda: self.sh(STEP4))
            c.run("5. bitcoin.conf of btcreg", lambda: self.sh(STEP5))
            c.run("6. Valkey's settings", lambda: self.sh(STEP6))
            c.run("7. the systemd units", lambda: self.sh(STEP7))
            c.run("8. start them, now and at every boot", self.start)
            c.run("9. check that it runs", self.check)
            c.run("101 blocks: /health says ok", self.blocks)
            c.run("reboot: the services are back, /health ok", self.reboot)
            c.run("remove: no unit, the profiles gone, the data kept", self.remove)
            if self.fedora:
                c.run("SELinux enforcing, no denial", self.selinux)
        finally:
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def machine(self):
        self.vm.make()
        self.vm.boot()

    def install_nix(self):
        try:
            self.sh(STEP1[self.distro.key], timeout=HOURS)
        except CommandFailed:
            # why the daemon did not start, for the log
            self.sh("sudo systemctl status --no-pager nix-daemon.socket nix-daemon.service; "
                    "sudo journalctl --no-pager -n 40 -u nix-daemon.socket -u nix-daemon.service; "
                    "ls -ldZ /nix /nix/var /nix/var/nix /nix/var/nix/daemon-socket; "
                    "sudo ausearch -m avc -ts recent || true", check=False)
            raise
        # "open a new terminal": each command here is a new login shell
        self.sh("nix --version")

    def build(self):
        for profile, package, limit in STEP3:
            self.sh(STEP3_COMMAND.format(profile=profile, package=package, ref=self.ref), timeout=limit)
        if self.fedora:
            self.sh(RELABEL, timeout=1800)
        self.sh("ls -l /nix/var/nix/profiles/haskoin-*")

    def downloaded(self):
        """Whether the store and the node of step 3 came signed from the binary cache, not built here."""
        compiled = []
        for profile in FROM_CACHE:
            # "PATH<tab>[ultimate] SIGNATURE...": ultimate marks a path built on this machine
            line = self.sh(f"nix path-info --sigs \"$(readlink -f /nix/var/nix/profiles/{profile})\"").strip()
            path, _, sigs = line.partition("\t")
            words = sigs.split()
            if "ultimate" in words or not any(w.startswith(CACHE_KEY_NAME + ":") for w in words):
                compiled.append(f"{profile} ({path})")
        if compiled:
            text = "compiled, not downloaded from the binary cache: " + ", ".join(compiled)
            # a cache that cannot be reached means a build (fallback = true), not a failure
            if not self.vm.ok("tester", f"curl -fsS --max-time 30 -o /dev/null {CACHE_URL}/nix-cache-info"):
                self.checks.note(text + f" ({CACHE_URL} cannot be reached)")
                return
            if not self.allow_compile:
                raise RuntimeError(text)
            self.checks.note(text + " (--allow-compile)")

    def start(self):
        try:
            self.sh(STEP8)
        except CommandFailed:
            if not self.fedora:
                raise
            status = self.sh("sudo systemctl status --no-pager " + " ".join(UNITS) + " || true", echo=False)
            if "203/EXEC" not in status:
                raise
            # not a silent fix: the run says that the doc's Troubleshooting was needed
            self.checks.note("Fedora: the units failed with 203/EXEC; applied the Troubleshooting lines of "
                             "docs/installing.md (semanage fcontext, restorecon)")
            self.sh(SELINUX_FIX, timeout=1800)
            self.sh(STEP8)
        self.since = self.sh("date +%H:%M:%S", echo=False).strip()

    def check(self):
        self.until("the node answers", 300, lambda: self.vm.ok("tester", BITCOIN_CLI + " getblockchaininfo"))
        for command in STEP9:
            self.sh(command, check=command != STEP9[0])

    def blocks(self):
        self.sh(STEP10)
        self.until("/health says ok", 300, self.healthy)
        health = json.loads(self.sh(f"curl -s localhost:{PORT}/health", echo=False))
        if health.get("ok") is not True:
            raise RuntimeError(f"/health: {health}")

    def reboot(self):
        self.vm.reboot()
        self.sh("systemctl is-enabled haskoin-btcreg.target " + " ".join(f"{u}.service" for u in UNITS))
        self.until("the three services are active", 300,
                   lambda: self.vm.ok("tester", "systemctl is-active " + " ".join(f"{u}.service" for u in UNITS)))
        self.until("/health says ok again", 300, self.healthy)

    def remove(self):
        self.sh(REMOVE, timeout=1800)
        left = self.sh("systemctl list-units --all --no-legend 'haskoin*'; "
                       "systemctl list-unit-files --no-legend 'haskoin*'; "
                       "ls /etc/systemd/system | grep haskoin || true; "
                       "ls -d /nix/var/nix/profiles/haskoin* 2>/dev/null || true").strip()
        if left:
            raise RuntimeError(f"left after the removal:\n{left}")
        self.sh(f"sudo test -d /var/lib/haskoin-store/{NET}")

    def selinux(self):
        self.sh('test "$(getenforce)" = Enforcing')
        out = self.sh(f"sudo ausearch -m avc -ts {self.since} 2>&1 || true")
        if "denied" in out:
            raise RuntimeError("SELinux denials")

    def diagnostics(self):
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        log("\n== diagnostics")
        self.vm.sh("checker", "sudo systemctl status --no-pager 'haskoin*' || true; "
                              "sudo journalctl --no-pager -n 100 -u 'haskoin*' || true; "
                              "sudo journalctl --no-pager -n 30 -u nix-daemon || true", check=False)
