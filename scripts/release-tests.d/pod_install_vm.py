"""pod-install-vm: scripts/install-pod, the one-liner of docs/installing.md, run for real in a fresh virtual machine
with no Podman (spec 2026-12-17-installer-simplify, "Tests"). Nothing is loaded from the host: the script is
fetched with curl from its address on GitHub (--url, or the raw address of --ref, master by default), piped to bash,
and the image is pulled from ghcr.io with no login, so the package must be public and the script and its image must
have been pushed. The machine has no Podman: the installer installs it (Podman, pasta, and uidmap on Ubuntu) with
the machine's package manager, and the test checks that it did. The network is btcreg. Each run then checks:

  - the pod, healthy at 101 blocks mined (/health good at height 101);
  - getblockcount over 127.0.0.1:18443 with the RPC user and the password file (mode 600);
  - the passwords in no output of the script and in no line of the journal;
  - a second run says "unchanged" and restarts no unit;
  - --remove: no unit, no Quadlet file, no secret; the volumes and the data stay.

pod-install-vm ubuntu --mode user: for one user (user mode, Podman 5.7). The questions (networks, then the two
drives) are typed on a terminal (a pseudo-terminal of ssh, answered when each shows), the mode and the RPC user
are flags; the second run has no --mode at all, which must keep the user mode. Then the store moves to Ubuntu's
Valkey with a password, which is in the outside file ~/.config/haskoin-store/btcreg.env (--outside), and back to
the pod's own (--no-outside).

pod-install-vm tumbleweed: openSUSE Tumbleweed, the newest image, for the machine (system mode by default, the
Quadlet path: openSUSE has no packages of ours; Podman installed by zypper). The answers are flags with
--no-prompt. At the end, no SELinux denial since the boot (the journal, and auditd's log where it runs) if
SELinux enforces (and a note if it does not).
"""

import json
import os
import pty
import select
import shlex
import subprocess
import time

from checks import log
from pod_vm import PodVm
from vm import die_with_parent, free_port

NET = "btcreg"
RPC_USER = "rpctest"
RPC_PORT = 18443
IMAGE = "ghcr.io/jprupp/haskoin-store:3"
# what the installer installs, by the machine's package manager
INSTALLED = {
    "ubuntu": "dpkg -s podman passt uidmap",
    "ubuntu-latest": "dpkg -s podman passt uidmap",
    "tumbleweed": "rpm -q podman passt",
}
# the prompts of scripts/install-pod, as far as they are typed on: a part of each that no other has
NETWORKS = ("Which networks?", NET)
NODE_DRIVE = ("Drive for the node's block files", "")
STORE_DRIVE = ("Drive for the store's database", "")
PROMPTS = [NETWORKS, NODE_DRIVE, STORE_DRIVE]
HOST = "host.containers.internal"


class PodInstallVm(PodVm):
    def __init__(self, distro, repo, cache, keep, cpus, memory, url, mode=None, local=False):
        # Ubuntu is tried in user mode unless the mode is given; the installer's own default is system
        super().__init__(mode or ("user" if distro.startswith("ubuntu") else "system"), distro, repo, cache, keep,
                         cpus, memory, prefix="pod-install")
        self.url = url
        # local: the script is the checkout's own, served from this computer, as GitHub has not got it yet
        self.local = local
        self.server = None
        self.enforcing = False
        # everything the script printed, to look for the passwords in
        self.said = ""
        self.secrets = []
        self.secret_file = ("/etc/haskoin-store" if self.root else "$HOME/.config/haskoin-store") \
            + f"/{NET}-node-rpc.secret"

    # -- the commands

    def sudo(self):
        return "sudo " if self.root else ""

    def unit(self, what):
        return f"haskoin-{NET}-{what}.service"

    def one_liner(self, flags=""):
        return f"curl -fsSL {shlex.quote(self.url)} | bash" + (f" -s -- {flags}" if flags else "")

    def flags(self):
        """The flags of the first run. In user mode the questions are typed on a terminal; otherwise the answers
        are flags too, and nothing is asked."""
        if self.mode == "user":
            return f"--mode user --rpc-user {RPC_USER}"
        return f"--no-prompt --networks {NET} --rpc-user {RPC_USER}"

    def typed(self, script, answers, timeout=1800):
        """Runs script as tester on a terminal, and types each reply when its prompt shows, in order (a
        reply of a hidden prompt is a tuple's third item: it is typed after a pause, once the shell has
        turned the echo off). Returns the output; the exit status must be 0."""
        master, slave = pty.openpty()
        cmd = self.vm.ssh_cmd("tester", "bash -l -c " + shlex.quote(script))
        cmd[1:1] = ["-tt"]
        log(f"  tester$ {script}   (on a terminal)")
        p = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
        os.close(slave)
        out, pending, todo = "", "", list(answers)
        deadline = time.monotonic() + timeout
        try:
            while time.monotonic() < deadline:
                if not select.select([master], [], [], 1)[0]:
                    continue
                try:
                    data = os.read(master, 4096)
                except OSError:  # the other end is closed
                    break
                if not data:
                    break
                text = data.decode(errors="replace").replace("\r", "")
                out += text
                pending += text
                for line in text.splitlines():
                    log("  | " + line)
                if todo and todo[0][0] in pending:
                    prompt, reply, hidden = (todo.pop(0) + (False,))[:3]
                    time.sleep(1 if hidden else 0.3)
                    os.write(master, (reply + "\n").encode())
                    pending = ""
            else:
                raise RuntimeError(f"over {timeout} s: {script}")
            status = p.wait(timeout=60)
        finally:
            if p.poll() is None:
                p.kill()
            os.close(master)
        self.said += out
        if todo:
            raise RuntimeError(f"the script did not ask for: {[t[0] for t in todo]}")
        if status != 0:
            raise RuntimeError(f"exit {status}: {script}\n" + "\n".join(out.splitlines()[-20:]))
        return out

    def install_run(self, flags, answers):
        """One run of the one-liner: in user mode on a terminal, with the questions typed; else with flags."""
        if self.mode == "user":
            return self.typed(self.one_liner(flags), answers)
        out = self.sh(self.one_liner(flags), timeout=1800)
        self.said += out
        return out

    def ids(self):
        return self.sh("; ".join(self.systemctl(f"show -p InvocationID --value {self.unit(u)}")
                                 for u in ("pod", "node", "store")), echo=False).split()

    def secret(self, path):
        return self.sh(f"{self.sudo()}cat {path}", echo=False).rstrip("\n")

    # -- the steps

    def main(self):
        c = self.checks
        try:
            c.run("machine: image verified, disk, boot", self.machine)
            c.run("no Podman on the machine", self.setup)
            c.run("the one-liner installs Podman, pulls from ghcr.io, no login; the pod up", self.install)
            c.run("101 blocks: /health good at 101; RPC with the user and the password file", self.healthy)
            c.run("run again: unchanged, nothing restarted" + (", the mode kept" if self.mode == "user" else ""),
                  self.again)
            if self.mode == "user":
                c.run("the store moves to Ubuntu's Valkey (--outside, a file), and back (--no-outside)",
                      self.fleet_moves)
            else:
                c.run("a reboot: the pod is back", self.reboot)
            c.run("the passwords in no output and no journal", self.no_secrets)
            c.run("--remove: no unit, the volumes kept", self.remove)
            if self.enforcing:
                c.run("SELinux enforcing, no denial", self.selinux)
        finally:
            if self.server:
                self.server.terminate()
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def machine(self):
        self.vm.make()
        self.vm.boot()
        if self.local:
            site = self.run / "site"
            site.mkdir()
            (site / "install-pod").write_bytes((self.repo / "scripts" / "install-pod").read_bytes())
            port = free_port()
            self.server = subprocess.Popen(["python3", "-m", "http.server", str(port), "--bind", "127.0.0.1",
                                            "-d", str(site)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                           preexec_fn=die_with_parent)
            self.url = f"http://10.0.2.2:{port}/install-pod"
            log(f"  the script is the checkout's, served at {self.url}")
        self.enforcing = self.vm.ok("tester", "test \"$(cat /sys/fs/selinux/enforce 2> /dev/null)\" = 1")
        log(f"  SELinux enforcing: {self.enforcing}")

    def setup(self):
        if self.vm.ok("tester", "command -v podman"):
            raise RuntimeError("the machine has Podman already")
        self.sh("command -v curl && command -v openssl")

    def install(self):
        self.install_run(self.flags(), PROMPTS)
        # the installer installed it, with the machine's package manager
        self.sh("podman --version")
        self.sh(INSTALLED[self.distro.key])
        self.sh(self.podman("image exists " + IMAGE))
        # nobody logged in to ghcr.io: the pull needed none
        if self.vm.ok("tester", self.podman("login --get-login ghcr.io")):
            raise RuntimeError("the machine is logged in to ghcr.io")
        if self.mode == "user" and "yes" not in self.sh("loginctl show-user tester -p Linger --value"):
            raise RuntimeError("lingering is off after the script")

    def healthy(self):
        self.until("node answers", 600, lambda: self.vm.ok("tester", self.podman(
            f"healthcheck run haskoin-{NET}-node")))
        self.mine(NET, 101)
        self.at(NET, 101)
        file = self.secret(self.secret_file)
        self.secrets.append(file)
        mode = self.sh(f"{self.sudo()}stat -c %a {self.secret_file}", echo=False).strip()
        if mode != "600":
            raise RuntimeError(f"the password file has mode {mode}")
        out = self.sh(f"curl -sf --max-time 20 --user {RPC_USER}:\"$({self.sudo()}cat {self.secret_file})\" "
                      f"--data-binary '{{\"method\":\"getblockcount\"}}' http://127.0.0.1:{RPC_PORT}/", echo=False)
        if json.loads(out).get("result") != 101:
            raise RuntimeError(f"getblockcount answered {out}")
        log(f"  getblockcount over 127.0.0.1:{RPC_PORT}: 101")
        # the node refuses a wrong password
        if self.vm.ok("tester", f"curl -sf --max-time 20 --user {RPC_USER}:wrong --data-binary "
                                f"'{{\"method\":\"getblockcount\"}}' http://127.0.0.1:{RPC_PORT}/"):
            raise RuntimeError("the node's RPC answered a wrong password")

    def again(self):
        before = self.ids()
        if len(before) != 3 or len(set(before)) != 3:
            raise RuntimeError(f"the pod's units are not running: {before}")
        # no --mode and no --rpc-user: the mode and the RPC user are kept
        out = self.install_run("" if self.mode == "user" else f"--no-prompt --networks {NET}", PROMPTS)
        if f"{NET}: unchanged" not in out:
            raise RuntimeError('the run again did not say "unchanged"')
        if self.ids() != before:
            raise RuntimeError("a unit was restarted by the run again")
        if self.mode == "user" and self.vm.ok("tester", f"systemctl is-active --quiet {self.unit('pod')}"):
            raise RuntimeError("the run again put a system pod beside the user's")
        self.at(NET, 101, 60)

    def reboot(self):
        self.vm.reboot()
        self.until(f"{NET}: the pod is back", 900, lambda: self.vm.ok("tester", self.systemctl(
            f"is-active --quiet {self.unit('pod')}")))
        self.until("node answers", 600, lambda: self.vm.ok("tester", self.podman(
            f"healthcheck run haskoin-{NET}-node")))
        self.at(NET, 101, 900)

    def fleet_moves(self):
        self.valkey()
        password = self.sh("cat valkey.secret", echo=False).strip()
        self.secrets.append(password)
        env = f"$HOME/.config/haskoin-store/{NET}.env"
        # the outside file: mode 600, the address of this machine as the pod sees it
        self.sh(f"umask 077 && printf 'REDIS_URL=redis://:%s@{HOST}:6379\\n' \"$(cat valkey.secret)\" > {env} "
                f"&& chmod 600 {env}")
        self.install_run("--outside", PROMPTS)
        self.sh(self.podman(f"secret exists haskoin-{NET}-redis"))
        self.until("the pod's own Valkey is gone", 120, lambda: not self.vm.ok(
            "tester", self.podman(f"container exists haskoin-{NET}-valkey")))
        self.at(NET, 101)
        keys = self.sh("valkey-cli -a \"$(cat valkey.secret)\" --no-auth-warning dbsize", echo=False)
        if int(keys.split()[-1]) == 0:
            raise RuntimeError("the store wrote nothing to the machine's Valkey")
        log(f"  the machine's Valkey holds {keys.strip()} keys")
        self.install_run("--no-outside", PROMPTS)
        if self.vm.ok("tester", self.podman(f"secret exists haskoin-{NET}-redis")):
            raise RuntimeError("the Redis secret is still there")
        self.until("the pod's own Valkey is back", 120, lambda: self.vm.ok(
            "tester", self.podman(f"container exists haskoin-{NET}-valkey")))
        self.at(NET, 101)

    def no_secrets(self):
        for pw in self.secrets:
            if pw in self.said:
                raise RuntimeError("a password is in the output of the script")
        for path in [self.secret_file] + (["valkey.secret"] if self.mode == "user" else []):
            self.sh(f"! sudo journalctl --no-pager | grep -qF -- \"$({self.sudo()}cat {path})\"")

    def remove(self):
        flags = f"--remove --no-prompt --networks {NET}" + (" --mode user" if self.mode == "user" else "")
        out = self.sh(self.one_liner(flags), timeout=900)
        self.said += out
        if f"Removed: {NET}" not in out:
            raise RuntimeError("the script did not say that it removed the network")
        state = self.sh(self.systemctl(f"show -p LoadState --value {self.unit('pod')}"), echo=False).strip()
        if state != "not-found":
            raise RuntimeError(f"the pod's unit is {state}")
        if self.sh(self.podman("quadlet list --format '{{.Path}}'") + " | grep / || true", echo=True).strip():
            raise RuntimeError("Quadlet files left")
        if self.sh(self.podman("ps -q")).strip():
            raise RuntimeError("containers still run")
        self.sh(f"{self.sudo()}test ! -e {self.secret_file}")
        self.sh("! " + self.podman("secret ls -q") + " | grep -q .")
        volumes = self.sh(self.podman("volume ls -q"), echo=True).split()
        for part in ("node", "store"):
            if f"haskoin-{NET}-{part}" not in volumes:
                raise RuntimeError(f"volume haskoin-{NET}-{part} deleted")

    def selinux(self):
        # no getenforce on a minimal Tumbleweed: the kernel's own file, and the journal's
        self.sh("test \"$(cat /sys/fs/selinux/enforce)\" = 1")
        out = self.sh("sudo journalctl --no-pager -b -g 'avc: +denied' || true", echo=False)
        # where auditd runs (Tumbleweed), the denials go to its log, not the journal; ausearch reads its
        # standard input, not the log, when that is not a terminal: --input-logs
        if self.vm.ok("tester", "systemctl is-active --quiet auditd"):
            out += self.sh("sudo ausearch --input-logs -m AVC,USER_AVC -ts boot < /dev/null 2>&1 || true",
                           echo=False)
        denied = [line for line in out.splitlines() if "denied" in line]
        # known and harmless: systemd-sysctl may not stat the drop-in where netavark notes the forwarding it
        # has already turned on (Tumbleweed's policy)
        known = [d for d in denied if 'comm="systemd-sysctl"' in d and "/run/sysctl.d/10-netavark-" in d]
        for line in known[:3]:
            log("  known denial, harmless: " + line[:300])
        denied = [d for d in denied if d not in known]
        for line in denied[:20]:
            log("  denial: " + line[:300])
        if denied:
            raise RuntimeError(f"{len(denied)} SELinux denial(s) since the boot")

    def diagnostics(self):
        super().diagnostics()
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        j = self.sudo() + "journalctl " + ("" if self.root else "--user ") + "--no-pager"
        gen = ("sudo /usr/lib/systemd/system-generators/podman-system-generator --dryrun" if self.root
               else "/usr/lib/systemd/user-generators/podman-user-generator --user --dryrun")
        self.vm.sh("tester", self.podman("ps -a") + f"; {j} -n 100 -u 'haskoin-{NET}*' || true", check=False)
        # each unit's state and the jobs waiting: a unit stuck starting holds the ones ordered after it
        self.vm.sh("tester", self.systemctl(f"list-units --all --no-pager 'haskoin-{NET}*'") + "; "
                   + self.systemctl("list-jobs --no-pager") + "; "
                   + self.systemctl("status --no-pager -n 0 " + " ".join(
                       self.unit(u) for u in ("pod", "node", "valkey", "store"))) + " || true", check=False)
        for u in ("store", "valkey"):
            self.vm.sh("tester", f"{j} -n 30 -u {self.unit(u)} || true", check=False)
        self.vm.sh("tester", f"{gen} 2>&1 > /dev/null | tail -n 20 || true", check=False)
