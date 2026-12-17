# The script of the test nixos-native (nixos-native.nix), run by NixOS's
# test driver, which defines machine; nixos-native.nix puts EXTERNAL_CONF
# before it. Each step prints what it proved.

API = "http://127.0.0.1:3004"
ADDRESS = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
HOME = "/var/lib/haskoin-store/btcreg"
CLI = f"sudo -u haskoin-store bitcoin-cli -datadir={HOME}/.bitcoin"
EXTERNAL_CLI = f"sudo -u haskoin-store bitcoin-cli -conf={EXTERNAL_CONF} -datadir=/var/lib/external-node"
UNITS = ["haskoin-btcreg-node", "haskoin-btcreg-valkey", "haskoin-btcreg-store"]


def healthy_at(h):
    machine.wait_until_succeeds(f"curl -sf -o /dev/null {API}/health", timeout=600)
    machine.wait_until_succeeds(f"curl -sf {API}/block/best | jq -e '.height == {h}'", timeout=300)


def switch(name):
    machine.succeed(f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test")


def active(unit):
    return machine.execute(f"systemctl is-active {unit}")[0] == 0


machine.start()

with subtest("the module gives the node, Valkey and the store, as services"):
    machine.wait_for_unit("haskoin-btcreg.target")
    for unit in UNITS:
        machine.wait_for_unit(f"{unit}.service")
    machine.wait_until_succeeds(f"{CLI} getblockcount", timeout=300)
    machine.succeed(f"{CLI} generatetoaddress 101 {ADDRESS}")
    healthy_at(101)
    machine.succeed(f"{CLI} generatetoaddress 1 {ADDRESS}")
    healthy_at(102)
    processes = machine.succeed("ps -eo user:32=,comm=").splitlines()
    for program in ["bitcoind", "valkey-server", "haskoin-store"]:
        owners = sorted({p.split()[0] for p in processes if p.split()[-1].startswith(program[:15])})
        assert owners == ["haskoin-store"], f"{program} runs as {owners}: {processes}"
    # what listens on TCP: the API, the node's RPC and its peers' port,
    # all on 127.0.0.1 (regtest); Valkey and ZeroMQ on sockets only
    listening = machine.succeed("ss -Htlnp | grep -E 'bitcoind|valkey|haskoin' | awk '{print $4}' | sort")
    print(listening)
    # (the node's RPC binds both loopbacks, as Core does by default)
    assert sorted(listening.split()) == ["127.0.0.1:18443", "127.0.0.1:18444", "127.0.0.1:3004",
                                         "[::1]:18443"], listening
    machine.succeed("test -S /run/haskoin-btcreg-valkey/valkey.sock")
    machine.succeed("test -S /run/haskoin-btcreg-node/zmq.sock")
    # the target stops and starts the three
    # the target is ordered with none of its units: its stop returns at
    # once, and the units stop behind it, the node last (the store is After
    # the node, so it stops first); wait for each to be down
    machine.succeed("systemctl stop haskoin-btcreg.target")
    for unit in UNITS:
        machine.wait_until_fails(f"systemctl is-active {unit}", timeout=300)
    machine.succeed("systemctl start haskoin-btcreg.target")
    healthy_at(102)
    print("node, Valkey and store as haskoin-store, healthy at 102; the target stops and starts them")

with subtest("a reboot brings it back"):
    machine.shutdown()
    machine.start()
    machine.wait_for_unit("haskoin-btcreg-store.service")
    healthy_at(102)
    print("back after a reboot, at 102")

with subtest("layout 2: a Redis elsewhere, no Valkey of the module"):
    switch("redis")
    machine.wait_for_unit("redis-elsewhere.service")
    assert not active("haskoin-btcreg-valkey"), "the module's Valkey runs"
    machine.wait_until_succeeds("systemctl show -p Environment haskoin-btcreg-store | grep -q 127.0.0.1:6379")
    healthy_at(102)
    keys = int(machine.succeed("valkey-cli -p 6379 dbsize").strip())
    assert keys > 0, keys
    print(f"healthy at 102 on the other Valkey, which holds {keys} keys")

with subtest("layout 3: the store alone, its node elsewhere"):
    # the store's database follows another chain than this node's: built
    # again, as a store moved to another node would be
    machine.succeed("systemctl stop haskoin-btcreg-store")
    machine.succeed(f"rm -rf {HOME}/.haskoin-store")
    machine.succeed("valkey-cli -p 6379 flushall")
    switch("alone")
    assert not active("haskoin-btcreg-node"), "the module's node runs"
    assert not active("haskoin-btcreg-valkey"), "the module's Valkey runs"
    machine.wait_until_succeeds(f"{EXTERNAL_CLI} getblockcount", timeout=300)
    machine.succeed(f"{EXTERNAL_CLI} generatetoaddress 105 {ADDRESS}")
    healthy_at(105)
    print("the store alone, healthy at 105 on the node elsewhere")

with subtest("removing the module's lines stops it and keeps the data"):
    switch("removed")
    for unit in UNITS:
        assert not active(unit), unit
    machine.fail("pgrep -x haskoin-store")
    machine.succeed(f"test -d {HOME}/.bitcoin/regtest/blocks")
    machine.succeed(f"test -d {HOME}/.haskoin-store")
    print("stopped, its data kept")
