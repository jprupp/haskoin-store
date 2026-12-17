"""The commands of the old recipe "Nix, on any Linux" of docs/installing.md, on the network btcreg (PORT=3004,
HOST=127.0.0.1): nine hand-typed steps that scripts/install-native replaced (spec installer-simplify, § 3). The
test that typed them, nix-install-vm, is replaced by native-vm (native_vm.py); what stays here is text that two
older tests still build on, nix-probe-vm (the probe of Fedora's Nix) and stack-install-vm (the Stack recipe, whose
steps 6 to 11 are these with other paths). Nothing here runs a machine.

`btc` is replaced by `btcreg` everywhere: the settings and the unit are the btcreg ones.
"""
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
