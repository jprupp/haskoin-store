# Packages for Debian, Ubuntu and Fedora

How to install the pod of [installing.md](installing.md#the-installer) as `.deb` and `.rpm` packages, from the
repositories at `packages.haskoin.com`, and how to run, change, remove and purge it. For Debian, Ubuntu and Fedora on
x86-64, where the installer uses these packages. Other distributions, Fedora CoreOS and openSUSE MicroOS get
Podman's files from the installer instead ([installing.md](installing.md#the-installer)).

## In short

- `apt install haskoin-store-btc` or `dnf install haskoin-store-btc` installs the whole pod of Bitcoin: the store,
  its Valkey, its node and the image that holds them. Debian and Ubuntu start it and start it at boot. Fedora does
  neither until you say so ([Fedora](#fedora)).
- A pod is made of small systemd services, one for each part. Every package has the name of its service.
- **`apt purge` deletes the data**, for good, and the cascade below can reach every network on the machine. Read
  [Purging](#removing-and-purging) before you type it. `apt remove` and `dnf remove` keep the data.
- The packaged pod does not update itself: `apt upgrade` or `dnf upgrade` does.

## Words used here

| Word | What it means here |
| --- | --- |
| **network** (`NET`) | A chain: `btc`, `bch`, `btctest4`, `bchtest4`, `btcreg` or `bchreg`. Each has its own pod, ports and volumes. |
| **pod** | Containers that Podman runs together. They share one network address, so each reaches the others on `127.0.0.1`. |
| **Quadlet file** | A small file (`.pod`, `.container`, `.volume`, `.image`) from which Podman makes a systemd service. |
| **drop-in** | A file `NAME.conf` in a folder `UNIT.d/` that adds to or overrides a unit. Yours live in `/etc/containers/systemd/`; the packages' are in `/usr/share/containers/systemd/`. |
| **the image** | The one container image that holds the store, Bitcoin Core, Bitcoin Cash Node (BCHN) and Valkey: the same as `ghcr.io/jprupp/haskoin-store`. |
| **recommends** | A weak dependency. APT and DNF install it by default; you may leave it out or remove it later. |
| **remove, purge** | `apt remove` takes a package's files away. `apt purge` also takes its settings and, here, its data. Fedora has no purge. |
| **release, pre-release** | A release (`3.0.0`) is in the main repository. A pre-release (`3.0.1~20261220.101500.abc12345`) is newer and less tested, and is in a repository of its own that you add on purpose. |

## The packages

Nineteen packages: one image, and three for each of the six networks.

| Package | Holds | Needs | Recommends |
| --- | --- | --- | --- |
| `haskoin-store-container` | the image (82 MB) and the script that applies each run of the package manager | Podman 5.4 or newer, systemd | |
| `haskoin-store-NET` | the pod, the store's container and its two volumes | `haskoin-store-container` | the next two |
| `haskoin-store-valkey-NET` | Valkey's container, and the drop-in that points the store at it | `haskoin-store-NET` | |
| `haskoin-store-bitcoind-NET` | the node's container and volume (BCHN on `bch`, `bchtest4` and `bchreg`), and its drop-ins | `haskoin-store-NET` | |

Every package needs the others at exactly its own version, so an upgrade moves them all together.

| Part of `btc` | Service | Container | Volume |
| --- | --- | --- | --- |
| the pod | `haskoin-store-btc-pod.service` | `haskoin-store-btc-pod` | |
| the store | `haskoin-store-btc.service` | `haskoin-store-btc` | `haskoin-store-btc`, `haskoin-store-btc-sockets` |
| Valkey | `haskoin-store-valkey-btc.service` | `haskoin-store-valkey-btc` | |
| the node | `haskoin-store-bitcoind-btc.service` | `haskoin-store-bitcoind-btc` | `haskoin-store-bitcoind-btc` |

Ports, health, logs and the settings of the node are those of [pod.md](pod.md), with these names. Only the names
differ from the installer's pod on other systems (`haskoin-btc-store` and the like). The two never share a name, a
container or a volume. Both want the same ports, so one network runs in one of the two ways at a time.

## Install

### Debian and Ubuntu

Debian 13 (trixie), Debian testing and unstable (forky, sid), Ubuntu 26.04 (resolute) and 26.10 (stonking).

1. **Add the repository.** One file, made for your release, holds it and its key:

   ```sh
   . /etc/os-release && sudo curl -fsSLo /etc/apt/sources.list.d/haskoin-store.sources \
     "https://packages.haskoin.com/keys/$ID-$VERSION_CODENAME.sources"
   ```

2. **Install the network's package:**

   ```sh
   sudo apt update && sudo apt install haskoin-store-btc
   ```

   The pod starts at once, without waiting for the node, and starts again at every boot. A node takes minutes to
   be ready (days to download the chain); the store tries again every five seconds until it is.

3. **Check:** `curl -s localhost:3000/health`, and the log with `sudo journalctl -f -u haskoin-store-btc`.

Debian unstable calls itself `forky` in `/etc/os-release` and gets that file; the packages of `forky` and `sid` are
the same.

### Fedora

Fedora 45 and Rawhide.

1. **Add the repository:**

   ```sh
   sudo curl -fsSLo /etc/yum.repos.d/haskoin-store.repo https://packages.haskoin.com/keys/haskoin-store.repo
   ```

2. **Install the network's package.** DNF asks once to trust the key: check that it is the one below. A plain
   `dnf install` starts nothing and enables nothing:

   ```sh
   sudo dnf install haskoin-store-btc
   ```

3. **Start the pod, now and at every boot:**

   ```sh
   sudo mkdir -p /etc/containers/systemd/haskoin-store-btc.pod.d
   printf '[Install]\nWantedBy=multi-user.target\n' | \
     sudo tee /etc/containers/systemd/haskoin-store-btc.pod.d/10-boot.conf
   sudo systemctl daemon-reload && sudo systemctl start haskoin-store-btc-pod
   ```

4. **Check:** `curl -s localhost:3000/health`, and the log with `sudo journalctl -f -u haskoin-store-btc`.

### The key

The key is `https://packages.haskoin.com/keys/haskoin-store.asc`, a copy of `packaging/haskoin-store.asc` of this
repository; the `.sources` files of Debian and Ubuntu hold the same key. Its fingerprint:

```
41C5 E633 E172 F5F2 BB14  0A42 1220 3B59 9D72 65D7
```

Check it with `curl -fsSL https://packages.haskoin.com/keys/haskoin-store.asc | gpg --show-keys --with-fingerprint`.

### The installer does this for you

`install-pod`, in system mode (its default) on one of these distributions, writes the same repository file,
installs the packages and, on Fedora, starts the pod ([installing.md](installing.md#the-installer)).

### Turning off the start at boot (Debian and Ubuntu)

`systemctl disable` cannot do it, since the packaged drop-in `10-boot.conf` holds the `[Install]` lines. A file of
the same name, empty, in `/etc` hides it:

```sh
sudo install -D -m 644 /dev/null /etc/containers/systemd/haskoin-store-btc.pod.d/10-boot.conf
sudo systemctl daemon-reload
```

An install of that package then starts nothing. Delete the file to turn the start back on.

### Pre-releases (opt in)

A pre-release is built from a commit that is not released yet. It is **not tested as a release is**. You add its
repository on purpose, once, beside the first:

```sh
. /etc/os-release && sudo curl -fsSLo /etc/apt/sources.list.d/haskoin-store-pre.sources \
  "https://packages.haskoin.com/keys/$ID-$VERSION_CODENAME-pre.sources"
sudo apt update && sudo apt install haskoin-store-btc
```

```sh
# Fedora
sudo curl -fsSLo /etc/yum.repos.d/haskoin-store-pre.repo https://packages.haskoin.com/keys/haskoin-store-pre.repo
sudo dnf install haskoin-store-btc
```

With both repositories the package manager takes the highest version, which is the newest pre-release. To leave,
delete the file (and `sudo apt update`, or `sudo dnf clean all`). What is installed stays until a release newer
than it comes out. `install-pod --pre-release` writes this file too; without the flag it never does.

If no release is published yet, the first repository answers 404: add the pre-release file alone.

### The old pod packages

Older packages called `haskoin-store-pod-*` want the same ports. Installing `haskoin-store-container` removes them:
APT removes them, and DNF replaces them. Their volumes stay.

On Debian and Ubuntu, a package that was removed and not purged stays in state `rc`. See which with
`dpkg -l 'haskoin-store-pod-*'`. **Do not purge them.** Their old purge script force-deletes the volumes
`haskoin-NET-node` and `haskoin-NET-store`, and the folders `haskoin-NET.*.d` and `haskoin-NET-*.d` of
`/etc/containers/systemd/`. Those are the names of the installer's pod: `apt purge '~c'` or
`apt autoremove --purge` would delete the chain and the settings of a running pod. To clear them safely, delete the
script first, and dpkg purges them without running it:

```sh
sudo rm /var/lib/dpkg/info/haskoin-store-pod-NET.postrm    # each package in state rc
```

The package scripts and `install-pod` print this warning once when they find such a package.

## Running it

```sh
systemctl status haskoin-store-btc-pod             # the pod
sudo systemctl stop haskoin-store-btc-pod          # stop all its parts
sudo systemctl start haskoin-store-btc-pod
sudo journalctl -f -u haskoin-store-btc            # the store (-u haskoin-store-bitcoind-btc for the node)
sudo podman ps --pod                               # the containers and the node's health
curl -s localhost:3000/health | jq
```

Use `systemctl` and `journalctl` with `sudo`: the pod is the machine's, run by root's Podman.

A package manager run that adds, upgrades or removes one of our packages reloads systemd once at its end, and
restarts the pods of the networks it touched, once each. Pods that were stopped stay stopped. Adding the node's
package to a running pod restarts that pod once, so that the node's ports join it. Removing any package of a
network stops that network's pod first; if the store's package is still there, the pod starts again without the
part removed.

### Upgrading, and going back

```sh
sudo apt update && sudo apt upgrade      # Fedora: sudo dnf upgrade
```

Each running pod restarts once, on the new image. The old image is removed. A new store that cannot read the old
database builds it again from the node (`REPLACE_OLD_DATABASE=true`, as in the installer's pod): the
node keeps its chain, and `/health` says not ready until it is done. 4.0.0 is such a release for a pod of 3.x: the
upgrade to it deletes the database without asking and builds the new one, hours on Bitcoin.

To go back, install the earlier version of all our packages at once:

```sh
# every package of ours that is installed:
sudo apt install haskoin-store-container=2.2.0-1 haskoin-store-btc=2.2.0-1 ...
```

(Fedora: `sudo dnf downgrade ...` with the same list.) Each package needs the others at one version, so name them
all.

**From 4.0.0 to an earlier version, delete the store's database first**, for each network. The older store does not
know that database and does not refuse it: it would build its own beside it
([installing.md](installing.md#going-back-to-a-version-before-400)). Before the command above:

```sh
sudo systemctl stop haskoin-store-btc-pod
sudo podman volume rm haskoin-store-btc
```

and after it, `sudo systemctl start haskoin-store-btc-pod`.

### Staying on a version

To keep the version that you have, 3.x for example, while the rest of the system is upgraded, hold every package of
ours that is installed, of all networks:

```sh
sudo apt-mark hold haskoin-store-container haskoin-store-btc haskoin-store-valkey-btc haskoin-store-bitcoind-btc
```

```sh
# Fedora
sudo dnf versionlock add haskoin-store-container haskoin-store-btc haskoin-store-valkey-btc haskoin-store-bitcoind-btc
```

`sudo apt-mark unhold ...` or `sudo dnf versionlock delete ...`, with the same list, lets them upgrade again.

## Another Valkey, another node

The pod's own Valkey and node are the packages `haskoin-store-valkey-NET` and `haskoin-store-bitcoind-NET`. To use a
Valkey or a node that you run yourself, set them up as
[installing.md, "An outside Valkey or node"](installing.md#an-outside-valkey-or-node) says, then run
`install-pod --outside`: it reads `/etc/haskoin-store/NET.env`, writes the secrets and drop-ins below, and leaves
out or removes the pod's own Valkey or node package. `--no-outside` brings them back. A Valkey or node on the same
machine is at `host.containers.internal`.

By hand, leave those packages out (`apt install --no-install-recommends haskoin-store-btc`; Fedora:
`dnf install --setopt=install_weak_deps=False haskoin-store-btc`) or remove them, and write:

- **For a Valkey**, a Podman secret `haskoin-store-btc-redis` that holds `redis://:PASSWORD@HOST:6379`, made with
  `sudo podman secret create haskoin-store-btc-redis FILE`, and this drop-in:

  ```ini
  # /etc/containers/systemd/haskoin-store-btc.container.d/valkey.conf
  [Container]
  Secret=haskoin-store-btc-redis,type=env,target=REDIS_URL
  ```

- **For a node**, a secret `haskoin-store-btc-node-rpc` that holds `http://USER:PASSWORD@HOST:8332/`, and:

  ```ini
  # /etc/containers/systemd/haskoin-store-btc.container.d/node.conf
  [Unit]
  RequiresMountsFor=/srv/haskoin/btc/blocks
  [Container]
  Secret=haskoin-store-btc-node-rpc,type=env,target=NODE_RPC
  Environment=NODE_BLOCKS=/srv/haskoin/btc/blocks
  Volume=/srv/haskoin/btc/blocks:/srv/haskoin/btc/blocks:ro
  ```

Then `sudo systemctl daemon-reload && sudo systemctl restart haskoin-store-btc-pod`.

**Moving a network that has run to another node.** The store's database names the place of each block in its
node's block files, so the store refuses to start on another node's files. Delete its database first, then load the
drop-in; the store syncs again from the new node. `install-pod --outside` stops the store and prints the commands:

```sh
sudo systemctl stop haskoin-store-btc-pod
sudo podman volume rm haskoin-store-btc
sudo systemctl daemon-reload
sudo systemctl start haskoin-store-btc-pod
```

`install-pod --rpc-user NAME` gives the pod's own node an RPC user (password in
`/etc/haskoin-store/packages/NET-node-rpc.secret`).

**A drop-in folder with a short name reaches more units.** Quadlet reads `haskoin-.container.d/` for every unit
whose name starts with `haskoin-`: the packaged ones and the installer's Quadlet files alike. A drop-in meant for
one pod may reach the other. Name the folder after the unit.

## Removing and purging

**Removing** stops the network's pod and takes our files away. The data stays, in Podman volumes, and so do your
drop-ins and secrets. Removing the image package removes the image too.

```sh
sudo apt remove haskoin-store-btc          # Fedora: sudo dnf remove haskoin-store-btc
```

The Valkey and node packages of that network go with it, since they need it. To drop the image only,
`apt remove haskoin-store-container` also removes the pods' packages and keeps the data. Install the packages again
and the pod finds its volumes.

On Fedora, the volumes are deleted by hand:

```sh
sudo podman volume rm haskoin-store-btc haskoin-store-btc-sockets haskoin-store-bitcoind-btc
```

**Warning: `apt purge` deletes the data, and nothing brings it back.** Purging `haskoin-store-btc` also purges the
Valkey and node packages of that network. It deletes the store's database and the node's copy of the chain: for
`btc`, about 2 TB and days of syncing. `apt purge` of a package that was removed earlier does the same, and so does
`apt purge '~c'`. **Purging `haskoin-store-container`, or `podman`, purges every network on the machine.** If you
have the old `haskoin-store-pod-*` packages in state `rc`, `apt purge '~c'` also runs their old purge script,
which force-deletes the volumes of a pod installed by the script ([above](#the-old-pod-packages)). To keep the
data, use `apt remove`.

```sh
sudo apt purge haskoin-store-btc
```

What each purge deletes (the purge of a package deletes the volumes whose `.volume` file it holds, and no others):

| Package purged | Volumes deleted | Also deleted |
| --- | --- | --- |
| `haskoin-store-NET` | `haskoin-store-NET` (the store's database), `haskoin-store-NET-sockets` | your drop-in folders of the pod and the store's container in `/etc/containers/systemd/`; the Podman secrets `haskoin-store-NET-redis` and `haskoin-store-NET-node-rpc` |
| `haskoin-store-bitcoind-NET` | `haskoin-store-bitcoind-NET` (the node's data: the chain) | the drop-in folder of the node's container; the RPC password file `/etc/haskoin-store/packages/NET-node-rpc.secret` |
| `haskoin-store-valkey-NET` | none: Valkey keeps its data in memory | the drop-in folder of Valkey's container |
| `haskoin-store-container` | none | nothing, **but the cascade below** |
| `podman` | none | nothing, **but the cascade below** |

- **The cascade.** Every `haskoin-store-NET` needs `haskoin-store-container`, which needs `podman`. APT purges the
  packages that need a package before the package itself, so a purge of either deletes every chain and every
  database on the machine.
- **Purging the node's package alone** deletes the chain and nothing else. The pod runs again without a node, and
  the store says so and tries every five seconds.
- **To delete the store's database and keep the chain:** `sudo apt remove haskoin-store-btc`, then
  `sudo podman volume rm haskoin-store-btc`, then install again.
- A purge runs a plain `podman volume rm`, never `--force`. If a container of yours uses a volume, or Podman cannot
  run (a chroot), the purge deletes nothing, names each volume it left with the command to delete it, and ends
  well.
- It touches root's Podman only, only the names above, and never a volume of the installer's pod
  (`haskoin-NET-*`).

`install-pod --remove` is always a plain removal, and prints this warning and the purge command.

## For maintainers

The packages, the repositories and the hooks are made by scripts of `packaging/`, all Bash. Nothing is compiled:
the files come from a commit (`git archive`), never from the working tree.

| Script | What it does |
| --- | --- |
| `packaging/targets` | The list of distributions that have a repository, one line each: Debian trixie, forky, sid; Ubuntu resolute, stonking; Fedora 45 and Rawhide (46). A new release of a distribution is one line there and one in `scripts/install-pod`; the check `install-pod-targets` keeps the two equal. |
| `packaging/version` | The version of a build: `X.Y.Z-1` for a release; `X.Y.Z~DATE.TIME.COMMIT8-1` for a pre-release, which sorts below `X.Y.Z`. `package.yaml` moves to the next version after a release, so a pre-release made then sorts above the release. That is why pre-releases have repositories of their own. |
| `packaging/build` | Makes the nineteen `.deb` and the nineteen `.rpm` files in containers of Debian and Fedora. One set serves every target. |
| `packaging/repo` | Puts the packages in the signed APT and DNF repositories of a folder on this computer (the site folder), and signs each `.rpm`. Published files never change under their name. |
| `packaging/publish` | Sends the site folder to the server, packages first and the signed top files last, then reads them back from the public address. The same command again sends what is missing. |
| `packaging/check` | The fast tests that need Podman and no build of the store. Long: run it as a job. |

The repository has `debian/`, `ubuntu/`, `fedora/`, `fedora-pre/` and `keys/`. The APT pre-release suites are
`dists/trixie-pre` and the like, in the same trees as the main ones, and share their `pool/`. A main suite holds
versions without a `~`, a `-pre` suite only versions with one. For Fedora, `rawhide` is a symbolic link to `46`,
moved by hand when Fedora branches (in `fedora/` and in `fedora-pre/`, since DNF's `$releasever` is `rawhide`
there). Each published version adds about 0.35 GB.

**The hooks.** `haskell-release` runs `release.d/before-tag/60-packages` (builds, signs, tests, checks that
publishing can work; publishes nothing) and `release.d/after-upload/60-packages` (publishes the release). The
settings are in `~/.config/haskoin-store/release.env` on this computer. [release.d/README.md](../release.d/README.md)
lists them and says what to do when a hook stops: the same command again goes on from the hook that failed.

**A pre-release by hand,** on Jean-Pierre's word only: every pre-release reaches everyone who opted in.

```sh
packaging/build --commit COMMIT --out DIR
packaging/publish --key KEY --site SITE --to ADDRESS --url https://packages.haskoin.com --channel pre --add DIR
```

It goes to the `-pre` suites and `fedora-pre/` only. `packaging/publish --help` says what each option is.

**Tests.** [testing.md](testing.md#8-the-tests-before-a-release) lists them.
