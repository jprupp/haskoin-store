# A fleet on Ubuntu 26.04

How to install several stores of one network that answer as one service
behind a load balancer, on servers of Ubuntu 26.04, in two ways:

1. **[Each store with its own node](#1-each-store-with-its-own-node)**, on
   a machine of its own, all of them sharing one Valkey.
2. **[Several stores sharing one node](#2-several-stores-sharing-one-node)**
   and its block files, over NFS: the chain is downloaded, checked and
   kept once.

The toy of [examples/fleet-pod](../examples/fleet-pod/README.md) shows
the same on one machine, in one pod. The design of a fleet is in
[one-fleet.md](one-fleet.md).

## In short

- Every store of a fleet is given the same Valkey (`REDIS_URL`). That is
  all that makes them a fleet.
- A store needs three things of its node: its RPC, its ZeroMQ messages
  and its block files. On the node's machine it finds them by itself. On
  another machine it is told where they are: `NODE_RPC` with a user and
  a password, ZeroMQ on an address of the node that it reaches, and the
  node's `blocks` folder mounted read only over NFS (`NODE_BLOCKS`).
- RPC, ZeroMQ, Valkey and NFS are not encrypted here: they go over a
  private network or a tunnel, open only to the machines that need them.
- **Proved** in two virtual machines of Ubuntu 26.04 joined by a private
  link, by `scripts/release-tests fleet-vm` ([What was
  proved](#what-was-proved)): case 2, with a store on the node's machine
  and one on the other over NFS, both of one fleet behind nginx, with
  settings alone once one fault of the store's was fixed (a password of
  Valkey with no user). Case 1 is the README's install on each machine, with
  the same Valkey block; it was not run as such.

## Words used here

- **fleet**: stores of one network that share one Valkey (or Redis), and
  so agree on the block that they answer from and on the mempool
  ([README, "Redis: the fleet"](../README.md#redis-the-fleet)).
- **node**: Bitcoin Core (or Bitcoin Cash Node), which downloads and
  checks the chain. A store follows one node.
- **RPC**: the node's JSON-RPC, requests over plain HTTP, by which the
  store asks the node for its chain and its mempool, and sends
  transactions.
- **ZeroMQ**: the messages that the node publishes when it takes a block
  or a transaction, on a TCP port; the store subscribes to them.
- **NFS**: the Network File System of Linux, a folder of one machine (the
  server) mounted on others (the clients) as if it were theirs.
  **Exported** is what the server offers, **mounted** what a client
  attaches.
- **load balancer**: the server in front of the stores that sends each
  request to one of them: nginx below.

## The machines

The addresses are those of the examples, `192.0.2.0/24`: put yours in
their place. They are the addresses of a private network between the
machines, never addresses on the internet.

| Machine | Address | Runs |
| --- | --- | --- |
| `node` | 192.0.2.10 | Bitcoin Core, Valkey, the NFS server, and a store if you like (case 2) |
| `store1`, `store2`... | 192.0.2.21, 192.0.2.22... | a store each: with its own node in case 1, alone in case 2 |
| `balancer` | 192.0.2.5 | nginx |

What is open, and to whom (TCP; the ports of Bitcoin on its main network):

| Port | On | Open to | What |
| --- | --- | --- | --- |
| 8333 | each node | the internet | the node's peers: its only port that faces the internet |
| 6379 | `node` (the Valkey) | every store | Valkey, with a password |
| 8332 | `node` | the stores of case 2 | the node's RPC, with a password |
| 28332 | `node` | the stores of case 2 | the node's ZeroMQ |
| 2049 | `node` | the stores of case 2 | NFS 4.2, read only |
| 3000 | each store | the balancer | the store's API |
| 80, 443 | `balancer` | the clients | nginx |

### Security, in plain words

- **The RPC is plain HTTP, and its password is sent with every
  request.** Whoever reads it on the network can call the node as the
  store does. The node below lets the store's user call only the
  methods that the store needs (`rpcwhitelist`, [README, "The node's
  RPC methods"](../README.md#the-nodes-rpc-methods)); among them is
  `sendrawtransaction`, so the password still sends transactions. Any
  other user of the RPC can do anything to the node.
- **ZeroMQ has no password at all**, and **Valkey's password, like the
  RPC's, crosses the network in clear**; whoever writes to Valkey can
  make every store answer wrongly.
- **NFS, as set up here, trusts the address of the client**: it checks
  no user, and serves the node's files to the stores' addresses only,
  read only.

So these four go over a network that only your machines are on: a
private network of your provider, a VLAN, or a tunnel such as WireGuard
(in Ubuntu's kernel; `wireguard-tools` in its archive) when the machines
are apart. Each port is opened, by the firewall, to the addresses of the
table and to no other. Only the node's peer port and the balancer face
the internet.

## The stores

Each machine of a store gets the store from Nix, `haskoin-store-static`, one
file with no libraries to match
([nix.md, "The static build"](nix.md#the-static-build)), linked as
`/usr/bin/haskoin-store`, and the files of
[examples/fleet-units](../examples/fleet-units): the unit
`haskoin-store@NET`, run by the user `bitcoin`, which reads the store's
settings in `/etc/haskoin-store/NET/store.env`; its data is in
`/var/lib/haskoin/NET/`. The two other files, `sysusers.d` and
`tmpfiles.d`, make the user and the folders:

```sh
sudo install -D -m 0644 examples/fleet-units/haskoin-store.sysusers /usr/lib/sysusers.d/haskoin-store.conf
sudo install -D -m 0644 examples/fleet-units/haskoin-store.tmpfiles /usr/lib/tmpfiles.d/haskoin-store.conf
sudo install -D -m 0644 'examples/fleet-units/haskoin-store@.service' /usr/lib/systemd/system/haskoin-store@.service
sudo systemd-sysusers haskoin-store.conf
sudo systemd-tmpfiles --create haskoin-store.conf
```

The node's machine needs Bitcoin Core, which you procure yourself: we
build no package of it. Ubuntu 26.04 has none of its own, so take the
project's release from bitcoincore.org, checked against its SHA-256 and
signatures as [installing.md](installing.md) does ("The node"), with
`bitcoind` and `bitcoin-cli` in `/usr/bin`. The node is yours; the same
folder of examples has a unit for it, `bitcoin.service`, and the folder
of its data, `/var/lib/bitcoin` (the user `bitcoin` is the store's), and
the guide puts the settings in `/etc/bitcoin/bitcoin.conf` below:

```sh
sudo install -D -m 0644 examples/fleet-units/bitcoin.tmpfiles /usr/lib/tmpfiles.d/bitcoin.conf
sudo install -D -m 0644 examples/fleet-units/bitcoin.service /usr/lib/systemd/system/bitcoin.service
sudo systemd-tmpfiles --create bitcoin.conf
sudo install -d /etc/bitcoin
```

A machine of a store alone runs no node.

Below, the network is Bitcoin, `btc`. For a test network, see "Another
network" in [installing.md](installing.md).

## 1. Each store with its own node

Each machine of a store gets the node and the store as above, as one
machine alone would. Only the Valkey is shared:

**On the machine of the Valkey** (`node` in the table, or one of its
own), Valkey listens on its private address too, with a password, never
evicts the store's keys and keeps nothing on disk ([README, "Redis: the
fleet"](../README.md#redis-the-fleet) says why, and how much memory to
give it):

<!-- fleet-vm: node -->
```sh
sudo apt-get install -y valkey-server
openssl rand -hex 32 | sudo tee /etc/haskoin-store/valkey.secret > /dev/null
sudo chmod 600 /etc/haskoin-store/valkey.secret
sudo tee -a /etc/valkey/valkey.conf > /dev/null <<EOF
bind 127.0.0.1 192.0.2.10
requirepass $(sudo cat /etc/haskoin-store/valkey.secret)
maxmemory-policy noeviction
save ""
appendonly no
EOF
sudo systemctl restart valkey-server
```

The password is in `/etc/haskoin-store/valkey.secret`, readable by root
alone. Copy that file to the same place on each machine of a store
(with `scp`, through a root shell).

**On each machine of a store**, the store is given that Valkey:

<!-- fleet-vm: both -->
```sh
printf 'REDIS_URL=redis://:%s@192.0.2.10:6379\n' "$(sudo cat /etc/haskoin-store/valkey.secret)" \
  | sudo tee -a /etc/haskoin-store/btc/store.env > /dev/null
sudo chmod 600 /etc/haskoin-store/btc/store.env
```

On the machine of the Valkey, a store of its own reaches it at
`redis://:PASSWORD@127.0.0.1:6379` the same way. Then the balancer
([below](#the-balancer)), and the fleet is done.

## 2. Several stores sharing one node

One machine runs the node; the stores of the others read its block files
over NFS and talk to it over the network. A store may run on the node's
machine too, as the README installs it: it finds the node by itself.

### Why NFS 4.2

NFS is in Ubuntu's archive (`nfs-kernel-server`, `nfs-common`) and in
its kernel, and version 4.2 needs one TCP port, 2049, for everything.
Its read-only export and its mapping of every client to one user
(`all_squash`) give the stores exactly what they need: read the node's
files, write nothing. The others looked at: **SMB** (Samba) maps users
and caches files in ways made for desktops, and Linux reads it through a
client that is less used on servers; **sshfs** encrypts, but runs in
user space, one process a mount, and its cache of attributes is the same
problem as NFS's, with fewer controls; **CephFS** and **GlusterFS** are
clusters of storage, many daemons to run for one folder; a **block
device** shared by iSCSI or NBD cannot be mounted by a second machine
while the node writes it; **object storage** has no files that grow.

### On the node's machine

**The node** listens for the RPC and publishes ZeroMQ on its private
address as well as on its loopback, lets the stores' user of the RPC
call the store's methods alone, and keeps the cookie for the store and
`bitcoin-cli` of its own machine:

<!-- fleet-vm: node -->
```sh
pw=$(openssl rand -hex 32)
salt=$(openssl rand -hex 16)
hash=$(printf %s "$pw" | openssl dgst -sha256 -hmac "$salt" -r | cut -d ' ' -f 1)
printf %s "$pw" | sudo tee /etc/haskoin-store/node-rpc.secret > /dev/null
sudo chmod 600 /etc/haskoin-store/node-rpc.secret
sudo tee /etc/bitcoin/bitcoin.conf > /dev/null <<EOF
datadir=/var/lib/bitcoin
coinstatsindex=1
disablewallet=1
listenonion=0
natpmp=0
[main]
rpcbind=127.0.0.1
rpcbind=192.0.2.10
rpcallowip=127.0.0.1
rpcallowip=192.0.2.0/24
rpcauth=haskoin-store:$salt\$$hash
# on one line: the node reads an option on one line only
rpcwhitelist=haskoin-store:getbestblockhash,getblockchaininfo,getblockhash,getblockheader,getchainstates,getindexinfo,getmempoolentry,getnetworkinfo,getrawmempool,getrawtransaction,getrpcinfo,gettxoutsetinfo,getzmqnotifications,sendrawtransaction
rpcwhitelistdefault=0
zmqpubhashblock=tcp://192.0.2.10:28332
zmqpubsequence=tcp://192.0.2.10:28332
EOF
sudo systemctl restart bitcoin.service
```

- **ZeroMQ on the private address, not on `0.0.0.0`.** The store
  connects to the address that the node names, and takes one on every
  interface for its own loopback ([README, "The
  node"](../README.md#the-node)): a store of another machine would never
  hear the node. A store on the node's machine reaches the private
  address too.
- **`rpcwhitelist`** is the line of the README for Bitcoin Core; it
  cannot be split. With `rpcwhitelistdefault=0`, the cookie of the
  node's own machine may still call everything.
- **The password** is in `/etc/haskoin-store/node-rpc.secret`, readable
  by root alone: copy it, as the Valkey's, to each machine of a store.
  The node keeps only its hash (`rpcauth`).

**Valkey** as in case 1, [above](#1-each-store-with-its-own-node), on
this machine.

**The NFS export.** The node's `blocks` folder, read only, to the
stores' addresses alone, every client user mapped to the user of the
node, `bitcoin`, which alone may read the files (Bitcoin Core makes them
readable by their owner only). Version 4.2 alone, which needs no other
port:

<!-- fleet-vm: node -->
```sh
sudo apt-get install -y nfs-kernel-server
sudo nfsconf --set nfsd vers3 n
sudo mkdir -p /etc/exports.d
u=$(id -u bitcoin)
g=$(id -g bitcoin)
o="ro,all_squash,anonuid=$u,anongid=$g,no_subtree_check,sec=sys"
echo "/var/lib/bitcoin/blocks 192.0.2.21($o) 192.0.2.22($o)" \
  | sudo tee /etc/exports.d/haskoin.exports > /dev/null
sudo systemctl restart nfs-server
sudo exportfs -v
```

The folder must exist, so the node must have started once. Each store's
address is named with its options; a range (`192.0.2.0/24(...)`) is
shorter, and lets any machine of the range read the chain.

Every user of a store's machine is the node's user to this export: any
of them may read the node's `blocks` folder through the mount, its block
index included, and none may write. The chain is public, but a store's
machine is better kept to the store.

### On each machine of a store

The store's machine runs no node. It mounts the node's `blocks`
folder, read only:

<!-- fleet-vm: store -->
```sh
sudo apt-get install -y nfs-common
sudo mkdir -p /srv/haskoin/btc-blocks
echo '192.0.2.10:/var/lib/bitcoin/blocks /srv/haskoin/btc-blocks nfs4 ro,vers=4.2,_netdev 0 0' \
  | sudo tee -a /etc/fstab > /dev/null
sudo systemctl daemon-reload
sudo mount /srv/haskoin/btc-blocks
ls /srv/haskoin/btc-blocks
```

The store is told where the node and its files are, with the password
copied from the node's machine. The unit waits for the mount, so that
the store never starts on an empty folder:

<!-- fleet-vm: store -->
```sh
printf 'NODE_RPC=http://haskoin-store:%s@192.0.2.10:8332/\nNODE_BLOCKS=/srv/haskoin/btc-blocks\n' \
  "$(sudo cat /etc/haskoin-store/node-rpc.secret)" | sudo tee -a /etc/haskoin-store/btc/store.env > /dev/null
sudo chmod 600 /etc/haskoin-store/btc/store.env
sudo mkdir -p /etc/systemd/system/haskoin-store@btc.service.d
printf '[Unit]\nRequiresMountsFor=/srv/haskoin/btc-blocks\n' \
  | sudo tee /etc/systemd/system/haskoin-store@btc.service.d/node-files.conf > /dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now haskoin-store@btc
```

The store reads the node's files where they are: it never writes there,
and keeps no copy. Its database records the folder at its first start,
and a later start on another folder is refused.

### What a store of another machine sees

Measured in the two machines of [What was proved](#what-was-proved), on
regtest, with the mount above (Ubuntu's options for NFS 4.2: `hard`,
attributes cached for 3 to 60 seconds, checked again at each open):

- **A new block.** The store of the other machine answers at the new
  height within a tenth of a second of the node, as fast as the store of
  the node's own machine (the figures are in [What was
  proved](#what-was-proved)). The node's files were made small
  (`fastprune`, 64 kB), so that blocks went into a file that grows and
  then into a new file: the store read both through the mount at once.
- **Mount options that break it.** With `nocto,actimeo=60,lookupcache=all`
  (no check at each open, attributes kept for a minute), the store of
  the other machine stopped at the first block that its cached view of
  the file did not hold: "The node's files do not hold block ... yet",
  `/health` failing, and took the block a minute later, when the cache
  ran out. Add none of `nocto`, `actimeo`, `acregmin`, `acdirmin` or
  `lookupcache` to the mount: the defaults are the ones that were
  measured.
- **A restart of the node.** Both stores said "The node started again",
  checked where the node's files hold every block of their chain (792
  blocks, a quarter of a second through the mount), were healthy again,
  and took the next block.
- **Not tried:** a loss of the NFS server, or of the network between the
  machines. With `hard` (the default, nfs(5)), a read of the mount waits
  for the server to come back instead of failing; what the store says
  meanwhile was not measured.

## The balancer

nginx from Ubuntu's archive, on a machine of its own, sends each request
to one of the stores. It is set up as in the toy, whose README says why
each line is there ([examples/fleet-pod, "The
choices"](../examples/fleet-pod/README.md#the-choices)): round robin, a
store that refuses or fails passed over, the stream of events and the
WebSocket passed through and kept open:

<!-- fleet-vm: node -->
```sh
sudo apt-get install -y nginx
sudo tee /etc/nginx/conf.d/haskoin-store.conf > /dev/null <<'EOF'
upstream haskoin_stores {
  zone haskoin_stores 64k;
  server 192.0.2.10:3000 max_fails=3 fail_timeout=5s;
  server 192.0.2.21:3000 max_fails=3 fail_timeout=5s;
  server 192.0.2.22:3000 max_fails=3 fail_timeout=5s;
  keepalive 16;
  keepalive_timeout 20s;
}
map $http_upgrade $haskoin_connection {
  default upgrade;
  "" "";
}
server {
  listen 80;
  proxy_http_version 1.1;
  proxy_set_header Host $host;
  proxy_set_header Upgrade $http_upgrade;
  proxy_set_header Connection $haskoin_connection;
  proxy_connect_timeout 2s;
  proxy_next_upstream error timeout http_502 http_503 http_504 http_429;
  add_header X-Haskoin-Store $upstream_addr always;
  location / {
    proxy_pass http://haskoin_stores;
  }
  location /events {
    proxy_pass http://haskoin_stores;
    proxy_buffering off;
    proxy_read_timeout 1d;
    proxy_send_timeout 1d;
  }
}
EOF
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t
sudo systemctl reload nginx
```

Each store listens on every address of its machine, at port 3000
(`HOST`, `PORT` in `store.env`): its firewall lets the balancer alone
reach it. On the internet, nginx serves HTTPS (`listen 443 ssl`, with a
certificate, for example from Let's Encrypt with Ubuntu's `certbot`),
and limits each client (`limit_req`, `limit_conn`): the store does not
tell clients apart ([README, "Overload"](../README.md#overload)).
Open-source nginx does not ask `/health` on a timer; it learns from the
answers, which is enough because a store answers 503 where it must not
answer for the fleet (the toy's README, "A store that is unhealthy or
stopped"). A balancer that checks `/health` (HAProxy, a cloud's) sends
nothing to a store before it is ready.

## What was proved

`scripts/release-tests fleet-vm` ([testing.md](testing.md#fleet-vm-one-node-shared-by-two-machines))
types every block of this guide marked for it (the HTML comments
`fleet-vm: node`, `store`, `both` before them) in two fresh virtual
machines of Ubuntu 26.04, on regtest:

- **`node`**, 192.0.2.10: Bitcoin Core, Valkey, the NFS server, nginx,
  and store A, which finds the node by itself.
- **`store`**, 192.0.2.21: store B alone, which reaches the node only
  over a link between the two machines (a network card of each, joined
  by QEMU, apart from the network that QEMU gives each machine): RPC with
  the password, ZeroMQ, Valkey and NFS on the node's private address,
  never on a loopback. The store's machine has no node and no node's
  folder; root there cannot write into the mount.

A script of the test (`scripts/release-tests.d/fleet-package.sh`) puts in
place what the guide starts from: the store built by the flake, the files
of `examples/fleet-units`, and Bitcoin Core 32.1 from the project's
archive, as the guide says to procure it. The guide's blocks then run as
written, with the changes for regtest that the test's header lists.

On 9 December 2026 it passed in 5 min 25 s: both stores at the node's
height and healthy after 101 blocks, with one keeper between them; nginx
gave every request to both, and with store B stopped answered 30 of 30,
some of them after it found store B refused; 151 blocks mined one at a
time, through the first block file into a new one, each answered by
store B within 0.038 s and by store A within 0.058 s of the node; after
a restart of the node, both took the next block.

Found on the way, and fixed: a store could not join a Valkey with a
password given as `redis://:PASSWORD@...`, the form of the README (the
store's library of Redis sent an empty user name, which Valkey refuses;
CHANGELOG, "Fixed"); and Ubuntu has no `/etc/exports.d` until something
makes it. Tried by hand in the same machines, not by the test: the mount
options that break the store, and the restart of the node with the
figures [above](#what-a-store-of-another-machine-sees).
