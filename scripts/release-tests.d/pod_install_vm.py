"""pod-install-vm: scripts/install-pod, the one-liner of docs/installing.md, run for real in a fresh virtual machine
(spec 2026-12-16-pod-installer, "Tests"). Nothing is loaded from the host: the script is fetched with curl from
its address on GitHub (--url, or the raw address of --ref, master by default), piped to bash, and the image is
pulled from ghcr.io with no login, so the package must be public and the script and its image must have been
pushed. The network is btcreg. Each run then checks:

  - the pod, healthy at 101 blocks mined (/health good at height 101);
  - getblockcount over 127.0.0.1:18443 with the RPC user and the password file (mode 600);
  - the passwords in no output of the script and in no line of the journal;
  - a second run says "unchanged" and restarts no unit;
  - --remove: no unit, no Quadlet file, no secret; the volumes and the data stay.

pod-install-vm ubuntu: for one user (user mode, Podman 5.7). The answers are typed on a terminal (a pseudo-terminal
of ssh, answered when each prompt shows), the second run with Enter to keep what is there. Then the store moves
to Ubuntu's Valkey with a password (typed on the hidden prompt) and back to the pod's own.

pod-install-vm fedora: for the machine (system mode, Podman 6, SELinux enforcing). The answers are flags with
--no-prompt. At the end, no SELinux denial since the boot.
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

NET = "btcreg"
RPC_USER = "rpctest"
RPC_PORT = 18443
IMAGE = "ghcr.io/jprupp/haskoin-store:3"
PACKAGES = {
    "fedora": "sudo dnf install podman passt curl openssl",
    "ubuntu": "sudo apt-get install podman passt uidmap curl openssl",
    "ubuntu-latest": "sudo apt-get install podman passt uidmap curl openssl",
}
# the prompts of scripts/install-pod, as far as they are typed on: a part of each that no other has
MODE = ("[system/user]", "user")
NETWORKS = ("Which networks?", NET)
RPC_ASK = "[y/n]"
REDIS_ASK = "[own/outside]"


class PodInstallVm(PodVm):
    def __init__(self, distro, repo, cache, keep, cpus, memory, url, mode=None):
        super().__init__(mode or ("system" if distro == "fedora" else "user"), distro, repo, cache, keep, cpus, memory,
                         prefix="pod-install")
        self.url = url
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
        """The answers of the Fedora run, as flags."""
        return f"--no-prompt --mode system --networks {NET} --rpc-user {RPC_USER}"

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

    def install_run(self, answers):
        """One run of the one-liner: typed on Ubuntu (the answers are a list), with flags on Fedora."""
        if self.mode == "user":
            return self.typed(self.one_liner(), answers)
        out = self.sh(self.one_liner(self.flags()), timeout=1800)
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
            c.run("Podman from the distribution", self.setup)
            c.run("the one-liner: pulled from ghcr.io, no login; the pod up", self.install)
            c.run("101 blocks: /health good at 101; RPC with the user and the password file", self.healthy)
            c.run("run again: unchanged, nothing restarted", self.again)
            if self.mode == "user":
                c.run("the store moves to Ubuntu's Valkey with a password, and back", self.fleet_moves)
            c.run("the passwords in no output and no journal", self.no_secrets)
            c.run("--remove: no unit, the volumes kept", self.remove)
            if self.distro.key == "fedora":
                c.run("SELinux enforcing, no denial", self.selinux)
        finally:
            self.vm.destroy(self.keep)
        log(c.summary())
        return 1 if c.failed else 0

    def machine(self):
        self.vm.make()
        self.vm.boot()

    def setup(self):
        self.sh(PACKAGES[self.distro.key], timeout=1800)
        self.sh("podman --version")

    def install(self):
        if self.vm.ok("tester", self.podman("image exists " + IMAGE)):
            raise RuntimeError("the machine has the image already")
        answers = [MODE, NETWORKS, (RPC_ASK, "y"), ("The user's name", RPC_USER), (REDIS_ASK, "own")]
        self.install_run(answers)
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
        out = self.install_run([MODE, NETWORKS, (RPC_ASK, ""), (REDIS_ASK, "")])
        if f"{NET}: unchanged" not in out:
            raise RuntimeError('the run again did not say "unchanged"')
        if self.ids() != before:
            raise RuntimeError("a unit was restarted by the run again")
        self.at(NET, 101, 60)

    def fleet_moves(self):
        self.valkey()
        host = "host.containers.internal"
        password = self.sh("cat valkey.secret", echo=False).strip()
        self.secrets.append(password)
        self.typed(self.one_liner(), [MODE, NETWORKS, (RPC_ASK, ""), (REDIS_ASK, "outside"),
                                      ("Its host name or address:", host), ("Its port", ""),
                                      ("Its password (not shown):", password, True)])
        self.sh(self.podman(f"secret exists haskoin-{NET}-redis"))
        self.until("the pod's own Valkey is gone", 120, lambda: not self.vm.ok(
            "tester", self.podman(f"container exists haskoin-{NET}-valkey")))
        self.at(NET, 101)
        keys = self.sh("valkey-cli -a \"$(cat valkey.secret)\" --no-auth-warning dbsize", echo=False)
        if int(keys.split()[-1]) == 0:
            raise RuntimeError("the store wrote nothing to the machine's Valkey")
        log(f"  the machine's Valkey holds {keys.strip()} keys")
        self.typed(self.one_liner(), [MODE, NETWORKS, (RPC_ASK, ""), (REDIS_ASK, "own")])
        if self.vm.ok("tester", self.podman(f"secret exists haskoin-{NET}-redis")):
            raise RuntimeError("the Redis secret is still there")
        self.until("the pod's own Valkey is back", 120, lambda: self.vm.ok(
            "tester", self.podman(f"container exists haskoin-{NET}-valkey")))
        self.sh(f"test ! -e $HOME/.config/containers/systemd/haskoin-{NET}-store.container.d/redis.conf")
        self.at(NET, 101)

    def no_secrets(self):
        for pw in self.secrets:
            if pw in self.said:
                raise RuntimeError("a password is in the output of the script")
        for path in [self.secret_file] + (["valkey.secret"] if self.mode == "user" else []):
            self.sh(f"! sudo journalctl --no-pager | grep -qF -- \"$({self.sudo()}cat {path})\"")

    def remove(self):
        out = self.sh(self.one_liner(f"--remove --no-prompt --mode {self.mode} --networks {NET}"), timeout=900)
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

    def diagnostics(self):
        super().diagnostics()
        if self.vm.qemu is None or self.vm.qemu.poll() is not None:
            return
        self.vm.sh("tester", self.podman("ps -a") + "; " + self.sudo() + "journalctl "
                   + ("" if self.root else "--user ") + f"--no-pager -n 100 -u 'haskoin-{NET}*' || true",
                   check=False)
