# A fleet on Ubuntu 26.04

For an operator who wants several stores of one network to answer as one service behind a load balancer, on servers
of Ubuntu 26.04. Two ways:

1. **[Each store with its own node](#1-each-store-with-its-own-node)**, on a machine of its own, all sharing one
   Valkey.
2. **[Several stores sharing one node](#2-several-stores-sharing-one-node)** and its block files, over NFS: the
   chain is downloaded, checked and kept once.

The design of a fleet is in [one-fleet.md](one-fleet.md).

## In short

- Every store of a fleet is given the same Valkey (`REDIS_URL`). That is all that makes them a fleet.
- A store needs three things of its node: its RPC, its ZeroMQ messages and its block files. On the node's machine
  it finds them by itself. On another machine it is told: `NODE_RPC` with a user and a password, ZeroMQ on an
  address of the node that it reaches, and the node's `blocks` folder mounted read only over NFS (`NODE_BLOCKS`).
- RPC, ZeroMQ, Valkey and NFS are not encrypted here: they go over a private network or a tunnel, open only to the
  machines that need them.
- Each machine of a store runs the network's Podman pod ([pod.md](pod.md)) with its Valkey left out, and in
  case 2 its node too.

## Words used here

- **fleet**: stores of one network that share one Valkey (or Redis), and so agree on the block that they answer
  from and on the mempool ([Configuration, "Redis: the fleet"](configuration.md#redis-the-fleet)).
- **node**: Bitcoin Core (or Bitcoin Cash Node), which downloads and checks the chain. A store follows one node.
- **RPC**: the node's JSON-RPC over plain HTTP, by which the store asks for the chain and the mempool and sends
  transactions.
- **ZeroMQ**: the messages that the node publishes on a TCP port when it takes a block or a transaction.
- **NFS**: a folder of one machine (the server) mounted on others (the clients) as if it were theirs. **Exported**
  is what the server offers, **mounted** what a client attaches.
- **load balancer**: the server in front of the stores that sends each request to one of them: nginx below.

## The machines

The addresses are those of the examples, `192.0.2.0/24`: put yours in their place. They are the addresses of a
private network between the machines, never addresses on the internet.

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

- **The RPC is plain HTTP, and its password is sent with every request.** Whoever reads it on the network can call
  the node as the store does. The node below lets the store's user call only the methods that the store needs
  (`rpcwhitelist`, [README, "The node's RPC methods"](../README.md#the-nodes-rpc-methods)); among them is
  `sendrawtransaction`, so the password still sends transactions.
- **ZeroMQ has no password**, and **Valkey's password, like the RPC's, crosses the network in clear**; whoever
  writes to Valkey can make every store answer wrongly.
- **NFS, as set up here, trusts the address of the client**: it checks no user, and serves the node's files to the
  stores' addresses only, read only.

So these four go over a network that only your machines are on: a private network of your provider, a VLAN, or a
tunnel such as WireGuard (`wireguard-tools` in Ubuntu's archive) when the machines are apart. The firewall opens
each port to the addresses of the table and to no other. Only the node's peer port and the balancer face the
internet.

## The stores

Each machine of a store runs the Podman pod of the network, installed as [installing.md](installing.md#podman)
says, here for the whole machine (`sudo`) and the network `btc`. A fleet's stores share one Valkey that is not
the pod's own, so before `podman quadlet install`, delete the pod's Valkey from the unpacked folder:

```sh
curl -sL https://github.com/jprupp/haskoin-store/releases/latest/download/haskoin-store-quadlet-btc.tar.gz | tar -xz
rm haskoin-store-quadlet-btc/haskoin-btc-valkey.container
```

The store is given the Valkey's URL, with its password, in a Podman secret, which no unit file shows, and a
drop-in that hands the secret to the store as `REDIS_URL`:

```sh
printf 'redis://:%s@192.0.2.10:6379' "$(sudo cat /etc/haskoin-store/valkey.secret)" \
  | sudo podman secret create haskoin-btc-redis -
sudo mkdir -p /etc/containers/systemd/haskoin-btc-store.container.d
printf '[Container]\nSecret=haskoin-btc-redis,type=env,target=REDIS_URL\n' \
  | sudo tee /etc/containers/systemd/haskoin-btc-store.container.d/redis.conf > /dev/null
sudo systemctl daemon-reload
sudo systemctl restart haskoin-btc-pod
```

`scripts/install-pod --mode system --networks btc --redis-host 192.0.2.10 --redis-password-file FILE` does all
of this, the deletion of the Valkey file included. The secret's value wins over the unit's own `REDIS_URL`.
A Valkey on the store's own machine is reached at
`host.containers.internal`, the machine's address as the pod sees it, not at `127.0.0.1`, which is the pod's own:
Valkey must then listen on the machine's address too, with its password, as below. Settings of the store that
case 2 adds, `NODE_RPC` and `NODE_BLOCKS`, go the same way.

The node's machine of case 2 needs Bitcoin Core, which you procure yourself, and the node's settings are those
below. Download the project's release from bitcoincore.org and check it against its SHA-256 and signatures.
Below, the network is Bitcoin, `btc`. For a test network, put the option of the network first in the node's
configuration.

## 1. Each store with its own node

Each machine of a store gets the node and the store as above, as one machine alone would. Only the Valkey is
shared:

**On the machine of the Valkey** (`node` in the table, or one of its own), Valkey listens on its private address
too, with a password, evicts only the xpub cache when it is full and keeps nothing on disk ([Configuration, "Redis: the
fleet"](configuration.md#redis-the-fleet) says why, and how much memory to give it):

```sh
sudo apt-get install -y valkey-server
sudo mkdir -p /etc/haskoin-store
openssl rand -hex 32 | sudo tee /etc/haskoin-store/valkey.secret > /dev/null
sudo chmod 600 /etc/haskoin-store/valkey.secret
sudo tee -a /etc/valkey/valkey.conf > /dev/null <<EOF
bind 127.0.0.1 192.0.2.10
requirepass $(sudo cat /etc/haskoin-store/valkey.secret)
maxmemory 2gb
maxmemory-policy volatile-lru
save ""
appendonly no
EOF
sudo systemctl restart valkey-server
```

The password is in `/etc/haskoin-store/valkey.secret`, readable by root alone. Copy that file to the same place on
each machine of a store (with `scp`, through a root shell).

**On each machine of a store**, the pod without its Valkey, and the secret and drop-in of
[The stores](#the-stores). On the machine of the Valkey, a store of its own uses
`redis://:PASSWORD@host.containers.internal:6379` the same way.
Then the balancer ([below](#the-balancer)), and the fleet is done.

## 2. Several stores sharing one node

One machine runs the node; the stores of the others read its block files over NFS and talk to it over the network.
A store on the node's machine is set up as those of the others, the export naming its own address too.

NFS 4.2 (`nfs-kernel-server`, `nfs-common`, in Ubuntu's archive) needs one TCP port, 2049. Its read-only export and
its mapping of every client to one user (`all_squash`) let the stores read the node's files and write nothing.

### On the node's machine

**The node** listens for the RPC and publishes ZeroMQ on its private address as well as on its loopback, lets the
stores' user of the RPC call the store's methods alone, and keeps the cookie for the store and `bitcoin-cli` of its
own machine:

```sh
pw=$(openssl rand -hex 32)
salt=$(openssl rand -hex 16)
hash=$(printf %s "$pw" | openssl dgst -sha256 -hmac "$salt" -r | cut -d ' ' -f 1)
printf %s "$pw" | sudo tee /etc/haskoin-store/node-rpc.secret > /dev/null
sudo chmod 600 /etc/haskoin-store/node-rpc.secret
methods=$(paste -sd, <<'LIST'
getbestblockhash
getblockchaininfo
getblockhash
getblockheader
getchainstates
getindexinfo
getmempoolentry
getnetworkinfo
getrawmempool
getrawtransaction
getrpcinfo
gettxoutsetinfo
getzmqnotifications
sendrawtransaction
LIST
)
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
# the node reads an option on one line only, hence the list joined above
rpcwhitelist=haskoin-store:$methods
rpcwhitelistdefault=0
zmqpubhashblock=tcp://192.0.2.10:28332
zmqpubsequence=tcp://192.0.2.10:28332
EOF
sudo systemctl restart bitcoin.service   # the unit of your own node
```

- **ZeroMQ on the private address, not on `0.0.0.0`.** The store connects to the address that the node names, and
  takes one on every interface for its own loopback ([README, "The node"](../README.md#the-node)): a store of
  another machine would never hear the node. A store on the node's machine reaches the private address too.
- **`rpcwhitelist`** is the line of the README for Bitcoin Core; it cannot be split. With `rpcwhitelistdefault=0`,
  the cookie of the node's own machine may still call everything.
- **The password** is in `/etc/haskoin-store/node-rpc.secret`, readable by root alone: copy it, as the Valkey's, to
  each machine of a store. The node keeps only its hash (`rpcauth`).

**Valkey** as in case 1, [above](#1-each-store-with-its-own-node), on this machine.

**The NFS export.** The node's `blocks` folder, read only, to the stores' addresses alone, every client user mapped
to the user of the node, `bitcoin`, which alone may read the files (Bitcoin Core makes them readable by their owner
only). Version 4.2 alone, which needs no other port:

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

The folder must exist, so the node must have started once. Each store's address is named with its options; a range
(`192.0.2.0/24(...)`) is shorter, and lets any machine of the range read the chain.

Every user of a store's machine is the node's user to this export: any of them may read the node's `blocks`
folder, block index included, and none may write. Keep the store's machine to the store.

### On each machine of a store

The store's machine runs no node. It mounts the node's `blocks` folder, read only:

```sh
sudo apt-get install -y nfs-common
sudo mkdir -p /srv/haskoin/btc-blocks
echo '192.0.2.10:/var/lib/bitcoin/blocks /srv/haskoin/btc-blocks nfs4 ro,vers=4.2,_netdev 0 0' \
  | sudo tee -a /etc/fstab > /dev/null
sudo systemctl daemon-reload
sudo mount /srv/haskoin/btc-blocks
ls /srv/haskoin/btc-blocks
```

The pod of a store's machine has no node: delete `haskoin-btc-node.container` too, before the install. The store
is told where the node and its files are: the RPC, with the password copied from the node's machine, in a second
secret, and the blocks folder in a drop-in that mounts it and makes the store wait for the mount, so that it never
starts on an empty folder:

```sh
printf 'http://haskoin-store:%s@192.0.2.10:8332/' "$(sudo cat /etc/haskoin-store/node-rpc.secret)" \
  | sudo podman secret create haskoin-btc-node-rpc -
sudo tee /etc/containers/systemd/haskoin-btc-store.container.d/node.conf > /dev/null <<'END'
[Unit]
RequiresMountsFor=/srv/haskoin/btc-blocks

[Container]
Secret=haskoin-btc-node-rpc,type=env,target=NODE_RPC
Environment=NODE_BLOCKS=/srv/haskoin/btc-blocks
Volume=/srv/haskoin/btc-blocks:/srv/haskoin/btc-blocks:ro
END
sudo systemctl daemon-reload
sudo systemctl restart haskoin-btc-pod
```

The store reads the node's files where they are: it never writes there, and keeps no copy. Its database records the
folder at its first start, and a later start on another folder is refused.

### What a store of another machine sees

The store of the other machine answers at a new block as fast as the store of the node's own machine, and takes the
next block after a restart of the node. Keep the default mount options (`hard`, attributes cached for 3 to 60
seconds, checked again at each open) and add none of `nocto`, `actimeo`, `acregmin`, `acdirmin` or `lookupcache`:
with a longer cache the store stops at the first block that its cached view of a file does not hold ("The node's
files do not hold block ... yet", `/health` failing) until the cache runs out. With `hard`, a read of the mount
waits for a lost NFS server to come back instead of failing.

## The balancer

nginx from Ubuntu's archive, on a machine of its own, sends each request to one of the stores. It is set up as in
this: round robin, a store that refuses or fails passed over,
the stream of events and the WebSocket passed through and kept open:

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

Each store listens on every address of its machine, at port 3000 (`HOST`, `PORT`): its firewall lets
the balancer alone reach it. On the internet, nginx serves HTTPS (`listen 443 ssl`, with a certificate, for example
from Let's Encrypt with Ubuntu's `certbot`), and limits each client (`limit_req`, `limit_conn`): the store does not
tell clients apart ([Monitoring, "Overload"](monitoring.md#overload)). Open-source nginx does not ask `/health` on
a timer; it learns from the answers, which is enough because a store answers 503 where it must not answer for the
fleet. A balancer that checks `/health` (HAProxy, a
cloud's) sends nothing to a store before it is ready.

## How it is checked

`scripts/release-tests pod-valkey-vm` ([testing.md](testing.md)) runs two stores of one network on one Valkey,
set up as [The stores](#the-stores) says. Case 2 as a whole, and the balancer, are not run.
