# The script of the test nixos-pod (nixos-pod.nix), run by NixOS's test
# driver, which defines machine; nixos-pod.nix puts CACHE_FILE before it.
# Each step prints what it proved.
import json
import re

API = "http://127.0.0.1:3004"
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
CLI = "bitcoin-cli -conf=/etc/haskoin/bitcoin.conf -datadir=/data"
DATA = "/var/lib/containers/storage/volumes"


def as_pods(command):
    """A command of the pods: root's, whose Podman runs them."""
    return command


def pods(command):
    return machine.succeed(as_pods(command))


def node(command):
    return pods(f"podman exec haskoin-btcreg-node {CLI} {command}")


def height():
    return json.loads(machine.succeed(f"curl -sf {API}/block/best"))["height"]


def healthy_at(h):
    machine.wait_until_succeeds(f"curl -sf -o /dev/null {API}/health", timeout=600)
    machine.wait_until_succeeds(f"curl -sf {API}/block/best | jq -e '.height == {h}'", timeout=300)


def store_image():
    """The image that the running store's container runs, and :latest."""
    running = pods("podman inspect --format '{{.Image}}' haskoin-btcreg-store").strip()
    latest = pods("podman image inspect --format '{{.Id}}' localhost/haskoin-pod-btcreg:latest").strip()
    return running, latest


def journal_since(cursor, unit):
    return machine.succeed(f"journalctl --after-cursor='{cursor}' -o cat -u {unit}")


def cursor():
    out = machine.succeed("journalctl -n 0 --show-cursor -q")
    found = re.search(r"cursor: (\S+)", out)
    assert found, out
    return found.group(1)


def cache_settings():
    """The address and key of the binary cache, from containers/pod/nix-cache."""
    fields = {}
    with open(CACHE_FILE) as f:
        for line in f:
            words = line.split()
            if len(words) == 2 and words[0] in ("url", "key"):
                fields[words[0]] = words[1]
    return fields["url"], fields["key"]


def nix_setting(conf, name):
    """The words of the setting name in the text of a nix.conf."""
    for line in conf.splitlines():
        words = line.split()
        if len(words) > 1 and words[0] == name and words[1] == "=":
            return words[2:]
    return []


machine.start()

with subtest("the binary cache reaches nix.conf only with binaryCache.enable"):
    url, key = cache_settings()
    off = machine.succeed("cat /etc/nix/nix.conf")
    on = machine.succeed("cat /run/current-system/specialisation/cache/etc/nix/nix.conf")
    assert url not in off and key not in off, off
    assert url in nix_setting(on, "substituters"), on
    assert "https://cache.nixos.org/" in nix_setting(on, "substituters"), on
    assert key in nix_setting(on, "trusted-public-keys"), on
    print("the binary cache: in nix.conf with binaryCache.enable, cache.nixos.org kept; absent without")

with subtest("the module gives a running pod"):
    machine.wait_for_unit("haskoin-btcreg-image.service")
    machine.wait_for_unit("haskoin-btcreg.service")
    machine.wait_until_succeeds(as_pods(f"podman exec haskoin-btcreg-node {CLI} getblockcount"), timeout=300)
    node(f"generatetoaddress 101 {ADDRESS}")
    healthy_at(101)
    node(f"generatetoaddress 1 {ADDRESS}")
    healthy_at(102)
    # the programs of the containers run as haskoin-store, Podman's
    # monitor of each container (conmon) as root, as Podman runs a system
    # service; no pasta: the pod is on Podman's bridge
    processes = machine.succeed("ps -eo user:32=,args=").splitlines()
    print("\n".join(p for p in processes if any(w in p for w in ("bitcoind", "haskoin-store", "valkey",
                                                                    "conmon", "catatonit", "pasta"))))
    for program, owner in [("bitcoind", "haskoin-store"), ("haskoin-store", "haskoin-store"),
                           ("valkey-server", "haskoin-store"), ("conmon", "root")]:
        owners = sorted({p.split()[0] for p in processes
                         if len(p.split()) > 1 and p.split()[1].rsplit("/", 1)[-1].startswith(program)})
        assert owners == [owner], f"{program} runs as {owners}: {processes}"
    assert not [p for p in processes if "pasta" in p or "passt" in p], processes
    # the units are the system's, the pod's service named after the pod
    machine.succeed("systemctl cat haskoin-btcreg-node.service")
    machine.succeed("systemctl cat haskoin-btcreg.service | grep -q 'podman pod create'")
    # three ports, on 127.0.0.1 only; Valkey and ZeroMQ not at all. On the
    # bridge no process listens on them: netavark's rules of the firewall
    # forward them (printed)
    ports = sorted(machine.succeed("podman port haskoin-btcreg-infra").split("\n"))
    expected = ["", "18443/tcp -> 127.0.0.1:18443", "18444/tcp -> 127.0.0.1:18444", "3000/tcp -> 127.0.0.1:3004"]
    assert ports == expected, ports
    print(machine.succeed("nft list ruleset | grep -E 'table|dnat' || iptables -t nat -S | grep -i dnat || true"))
    # the node's RPC through its published port, from the machine, with the
    # cookie: the node lets the bridge's gateway in
    cookie = f"{DATA}/haskoin-btcreg-node/_data/regtest/.cookie"
    count = machine.succeed(f"curl -sf --user \"$(cat {cookie})\" --data-binary "
                            "'{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"getblockcount\",\"params\":[]}' "
                            "http://127.0.0.1:18443/")
    assert json.loads(count)["result"] == 102, count
    print(machine.succeed(f"stat -c '%U %u %n' {cookie} {DATA}/haskoin-btcreg-store/_data"))
    print("pod of root's Podman, programs as haskoin-store, healthy at 102")

with subtest("a reboot brings it back"):
    machine.shutdown()
    machine.start()
    machine.wait_for_unit("haskoin-btcreg.service")
    healthy_at(102)
    loaded = machine.succeed("journalctl -b -o cat -u haskoin-btcreg-image.service")
    assert "is in Podman already" in loaded, loaded
    print("back after a reboot, at 102, with no image loaded")

with subtest("a rebuild with another store swaps the image and keeps the data"):
    before, _ = store_image()
    mark = cursor()
    machine.succeed("/run/booted-system/specialisation/changed/bin/switch-to-configuration test")
    machine.wait_until_succeeds(as_pods("podman inspect haskoin-btcreg-store"), timeout=300)

    def swapped(_):
        # the store's container is gone for a moment while the pod restarts
        status, running = machine.execute(as_pods("podman inspect --format '{{.Image}}' haskoin-btcreg-store"))
        latest = pods("podman image inspect --format '{{.Id}}' localhost/haskoin-pod-btcreg:latest").strip()
        return status == 0 and running.strip() == latest != before

    retry(swapped, timeout_seconds=300)
    healthy_at(102)
    # the new image is the changed store's (the image has no shell or ls)
    pods("podman image inspect --format '{{.Id}}' localhost/haskoin-pod-btcreg:latest")
    pods("podman cp haskoin-btcreg-store:/changed - > /dev/null")
    image_log = journal_since(mark, "haskoin-btcreg-image.service")
    assert "Loading the image" in image_log, image_log
    # the image was in before the pod stopped: the restart comes after the load
    order = machine.succeed(
        f"journalctl --after-cursor='{mark}' -o cat -u haskoin-btcreg-image.service -u haskoin-btcreg.service"
    )
    restart_at = order.index("Restarting the pod haskoin-btcreg")
    # systemd's line, by the unit's name or its description ("Stopped
    # haskoin-store on Bitcoin regtest: the pod.")
    stopping = re.search(r"Stopp(ing|ed) (haskoin-btcreg\.service|haskoin-store on )", order)
    assert stopping, order
    stop_at = stopping.start()
    assert restart_at < stop_at, order
    print("new image, loaded while the pod ran; the pod back at 102")

with subtest("removing the module's lines stops the pod and keeps the data"):
    machine.succeed("/run/booted-system/specialisation/removed/bin/switch-to-configuration test")
    machine.fail("systemctl is-active haskoin-btcreg.service")
    machine.fail("pgrep -x bitcoind")
    machine.fail("pgrep -x haskoin-store")
    machine.succeed(f"test -d {DATA}/haskoin-btcreg-node/_data/regtest/blocks")
    machine.succeed(f"test -d {DATA}/haskoin-btcreg-store/_data")
    print(machine.succeed("getent passwd haskoin-store || echo 'no user haskoin-store'"))
    print("the pod stopped, its data kept")
    # the data, deleted as docs/nixos.md says
    machine.succeed("podman volume rm haskoin-btcreg-node haskoin-btcreg-store")
    machine.succeed("podman image rm --force localhost/haskoin-pod-btcreg:latest")
    machine.fail(f"test -e {DATA}/haskoin-btcreg-node")
    print("the data deleted")
