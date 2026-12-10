# The pod on NixOS, and the machine's own Nix

On most systems the pod of haskoin-store is installed by a script,
`containers/pod/install`, which builds its image with Nix in a container
and writes systemd units into the folders of the machine
([containers.md](containers.md), "The pod"). NixOS works another way: the
whole system is described in one configuration, and `nixos-rebuild`
builds it and puts it in place. A script may not write units there, and
the machine already has Nix. This page says how the same pod runs on
NixOS, from a few lines of that configuration, and how the installer
uses the machine's Nix elsewhere.

## In short

1. The flake exports a **NixOS module**, `nixosModules.default`. With
   `services.haskoin-store-pod.networks.btc = { };` in the configuration,
   `nixos-rebuild switch` gives the pod that `install --system` gives on
   other systems: the same image, the same three containers, the same
   ports, a pod of root's Podman on its bridge, run by the machine's
   systemd, its programs running as the system user `haskoin-store`,
   started at boot and controlled with `systemctl`.
2. The image is built by the rebuild, in the machine's own Nix store: no
   container of Nix and no second store. A unit loads it into root's
   Podman while the old pod runs, then restarts the pod on it.
3. The units are the installer's own, written from the same templates
   by `install --units`: one description of the pod, which the tests of
   the units check.
4. An upgrade is `nix flake update haskoin-store` and a rebuild. Removing
   the lines and rebuilding stops the pod; its data stays in root's
   Podman's volumes until someone deletes it.
5. Elsewhere, `containers/pod/install --host-nix` builds with the
   machine's Nix instead of a container. The images are the same, to the
   byte. The binary cache works only if the machine's Nix trusts the user
   or an administrator added the cache.
6. `scripts/release-tests nixos-pod` proves the module in a machine of
   NixOS 26.11 that NixOS's own test framework makes.
7. `binaryCache.enable = true;` adds the project's binary cache to the
   machine's Nix; off, the module leaves Nix's settings alone. ARM
   (aarch64) is allowed and untested.

## Words used here

- **NixOS module**: a file of options and of what they set, which a NixOS
  configuration imports. Each service of NixOS is one.
- **Rebuild**: `nixos-rebuild switch`, which builds the new system in the
  Nix store, then switches the running machine to it: it starts, stops
  and restarts the units that changed.
- **The machine's Nix**: the Nix installed on the machine, with its daemon
  and its store `/nix/store`, as on every NixOS. The installer's own Nix
  runs in a container, with its store in a Podman volume.
- **A trusted user**: a user whom the daemon of the machine's Nix lets
  change any setting, root and the users of `trusted-users`. Others may
  not add a binary cache.
- **Quadlet**: Podman's generator of systemd units, which turns the
  `.pod`, `.container` and `.volume` files of the pod into services.

## The lines

In a configuration that is a flake (`/etc/nixos/flake.nix`), the store's
flake is an input, and its module is imported:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    haskoin-store.url = "github:jprupp/haskoin-store/v3.0.0";
  };
  outputs = { nixpkgs, haskoin-store, ... }: {
    nixosConfigurations.mymachine = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";   # or "aarch64-linux", allowed and untested (below)
      modules = [
        ./configuration.nix
        haskoin-store.nixosModules.default
        { services.haskoin-store-pod.networks.btc = { }; }
      ];
    };
  };
}
```

Then `sudo nixos-rebuild switch`. Several networks are several lines:
`networks.bch = { };` beside it. The store's flake keeps its own nixpkgs:
the image is built with the nixpkgs that the store's release pins, not
the system's, so its packages are those of the binary cache. Do not
write `inputs.nixpkgs.follows` for it.

Without flakes, the repository's `default.nix` gives the same outputs,
with the same pins, through flake-compat:

```nix
{
  imports = [
    (import (fetchTarball "https://github.com/jprupp/haskoin-store/archive/v3.0.0.tar.gz")).nixosModules.default
  ];
  services.haskoin-store-pod.networks.btc = { };
}
```

The commands, once the rebuild is done:

```sh
sudo systemctl status haskoin-btc                # the pod
sudo systemctl restart haskoin-btc               # stop, start; stop and start alone too
sudo journalctl -f -u haskoin-btc-store          # the store's log; -u haskoin-btc-node for the node
sudo podman ps --pod
curl -s http://localhost:3000/health | jq
```

The uid and gid of `haskoin-store` on NixOS are 391, unless the option
`uid` changes them.

## The options

Each network of `services.haskoin-store-pod.networks` takes these, all
optional:

| Option | Default | What it does |
| --- | --- | --- |
| `port` | the network's port of `containers/pod/networks` | The port of the machine where the pod publishes the store's API |
| `socket` | `false` | Serve the API on the Unix socket `/run/haskoin-NETWORK/api.sock`, owned by `haskoin-store`, instead of a port (README, "A Unix socket") |
| `redis` | `null` | The address of a Redis or Valkey of your own (`REDIS_URL`); the pod's Valkey is then left out (README, "Your own Valkey or Redis") |
| `replaceOldDatabase` | `false` | The store may delete a database of an older version and build it again ([installing.md](installing.md), "Upgrading") |
| `dropIns` | `{ }` | Drop-ins of the pod's units, by their path in the folder of units, such as `"haskoin-btc-node.container.d/rpcauth.conf"` |

And for all networks:

| Option | Default | What it does |
| --- | --- | --- |
| `package` | the flake's store | The store that the images hold |
| `uid` | 391 | The user id and group id of `haskoin-store` |
| `openFirewall` | `false` | Open the nodes' peer ports in NixOS's firewall, on the networks that publish them on every interface |
| `binaryCache.enable` | `false` | Add the project's binary cache to the machine's Nix (below, "The binary cache") |

`openFirewall` never opens the store's API port. To serve the API to
other machines, open its port yourself:
`networking.firewall.allowedTCPPorts = [ 3000 ];` (the network's port,
or the option `port`). The pod is on the bridge of root's Podman, whose
helper, netavark, forwards a published port to the pod with rules of
its own in the kernel's firewall; NixOS's firewall filters the machine's
own ports, and whether it still stops a forwarded one was not tested
(docs/containers.md, "The firewall of a system install").

For example, Bitcoin with its API on a socket, and Bitcoin Cash with a
Redis of the machine and an option of the node's:

```nix
services.haskoin-store-pod = {
  openFirewall = true;
  networks.btc.socket = true;
  networks.bch = {
    redis = "redis://10.0.0.5:6379";
    dropIns."haskoin-bch-node.container.d/maxconnections.conf" = ''
      [Container]
      Exec=bitcoind -conf=/etc/haskoin/bitcoin.conf -datadir=/data -maxconnections=40
    '';
  };
};
```

## The binary cache

Without the project's binary cache, the rebuild compiles what
`cache.nixos.org` lacks: the store, its Haskell libraries and the
nodes, most of an hour. With it, the rebuild downloads them. One line
adds it:

```nix
services.haskoin-store-pod.binaryCache.enable = true;
```

It adds the address and the public key of `containers/pod/nix-cache`,
the file that the installer reads too, to `nix.settings.substituters`
and `nix.settings.trusted-public-keys`; `cache.nixos.org` stays. Off,
which is the default, the module does not touch the settings of the
machine's Nix. The same, written by hand, is the alternative:

```nix
nix.settings = {
  extra-substituters = [ "https://packages.haskoin.com/nix" ];
  extra-trusted-public-keys = [ "packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=" ];
};
```

Either way, Nix reads its settings at the start of a build, so the
cache serves the rebuilds after the one that adds it: turn it on in one
rebuild, and add the networks in the next. Nix checks every file from
the cache against the key, as on any system
([containers.md](containers.md), "The binary cache"). The cache holds
the packages of x86-64 only: on ARM it has nothing to give.

A flake can also name a cache itself, in `nixConfig`; the store's flake
does not. Nix reads that only from the flake that it is told to build,
never from the inputs of a system's flake, so it would not reach a
rebuild; and where it is read, Nix asks before it uses it, unless
`accept-flake-config` is set.

## ARM

The module and the flake's outputs exist for `aarch64-linux` as well as
`x86_64-linux`. **ARM is allowed and untested**: nothing of the store
was built or run on it, and the binary cache holds x86-64 only, so the
first rebuild compiles everything that `cache.nixos.org` lacks, the
store, its Haskell libraries and the nodes, for an hour or more on a
small machine. Hashing is slower there: haskoin-core's SHA-256 has fast
paths for x86-64 only. [nix.md](nix.md), "Processors", says what was
checked.

## What the rebuild makes

| | `install --system` elsewhere | The module on NixOS |
| --- | --- | --- |
| The user `haskoin-store` | `useradd --system`, no home | `users.users.haskoin-store`, a system user with no home, uid and gid 391 |
| The image | built by Nix in a container, its store a volume of the user | built by the rebuild in `/nix/store`, loaded by `haskoin-NETWORK-image.service` |
| The units of the pod | written into `/etc/containers/systemd/`, with the drop-in of the ids of `haskoin-store` | the same files, in `/etc/containers/systemd/haskoin-store/`, where Quadlet reads root's units (it looks into the folders of its folders), with one drop-in more that ties the pod to its image's unit |
| The pod's service | `haskoin-NETWORK.service`, written by Quadlet | the same |
| An upgrade | the installer again, or its timer | `nix flake update haskoin-store` and a rebuild; nothing runs by itself |
| Removal | `uninstall`, `--data` for the data | the lines removed and a rebuild; the data is deleted by hand (below) |

The units are written by `containers/pod/install --units DIR --system
NETWORK`, run in a build of Nix: the same templates and the same
`render`, so that a change of the pod reaches both ways and
`Haskoin.Store.QuadletSpec` checks both. Its options add drop-ins, as a
person adds them elsewhere: a drop-in folder of `/etc` is part of the
system, written by the rebuild.

### How a change reaches the pod

The image of a network is the stream of `nix/pod.nix` and its tag, the
hash that Nix gave it. `haskoin-NETWORK-image.service`, a unit of the
module, loads it as root (`nix/nixos-pod-image`) and starts the pod: at
boot, the image is there already, and nothing is loaded. A rebuild that
changes the image or the units reloads that unit, never restarts it
(`reloadIfChanged`, with what the pod should run as its trigger), and
the reload, while the pod runs on its old image:

1. loads the new image into Podman;
2. moves the tag `:latest`, which the units name, to it, and takes the
   names off the older builds so that Podman can remove them;
3. restarts the pod's service if the pod runs and what it runs differs
   from what the system now has.

What the pod runs is a line of `/etc/haskoin-store-pod/NETWORK`: the
image and the folder of its units. The pod's service copies it to
`/run/haskoin-store-pod/` as it starts (a drop-in of the module), and
the image's unit compares the two. A change of the units alone, such as
a new option, reloads the image's unit too, which then restarts the pod
without loading anything. So the pod is down only while it restarts,
never while an image loads.

The pod's service is Quadlet's, which NixOS's switch does not manage: a
drop-in makes it require the image's unit, so the rebuild that removes a
network stops that unit, and the pod with it.

### Why it is made this way

- **The image, not the host's store.** The containers could mount the
  machine's `/nix/store` read only and run the programs from it, with
  no image at all. That would save the load of an image (about ten
  seconds) and a copy of the closure in Podman's storage (about 220 MB a
  chain). It would cost a second shape of the pod to keep and to test,
  every package of the machine visible in the containers, and roots of
  Nix's garbage collector for what the containers run. An upgrade would
  still restart the pod. The image is kept: one shape of the pod, on
  NixOS as elsewhere.
- **Quadlet, not `virtualisation.oci-containers`.** NixOS's own way to
  declare containers can load an image from a stream. But it has no pod,
  and each container is declared again in Nix: a second description of
  the pod, beside the templates. NixOS 26.11 runs Podman's Quadlet
  generator for the system (`virtualisation.podman` puts Podman's
  package in `systemd.packages`), and nixpkgs has no Quadlet module of
  its own.
- **`/etc/containers/systemd/haskoin-store/`.** Quadlet reads root's
  units in `/etc/containers/systemd/` and the folders in it. The rebuild
  writes that folder like any file of `/etc`; a folder of its own keeps
  the module's files apart from an administrator's.
- **A fixed uid.** The drop-in that gives the containers the ids of
  `haskoin-store` is a file of the build, written before the system is
  switched to, and NixOS gives a system user its uid only then, so the
  module fixes it. NixOS never gives an id below 400 to a user that has
  none (its own services have fixed ids up to about 330), so 391 meets
  only a user that names it, and NixOS refuses two users of one id.
- **Reloaded, not restarted.** NixOS stops a changed unit before it
  switches, and starts it after; a pod stopped so would be down while its
  new image loads. A reload runs while everything stays up.

## Removing it, and the data

Remove the lines and rebuild: the units and the image's unit go, and
stopping the image's unit stops the pod (its node gets the ten minutes
that it may need). NixOS removes the user `haskoin-store`, which it
made. The volumes of the node and of the store, and the image, stay in
root's Podman, `/var/lib/containers/storage/`. Put the lines back and the
pod goes on from that data.

To delete it, Podman must still be on the machine: the module turned it
on, and the rebuild that removes the module's lines turns it off unless
the configuration keeps `virtualisation.podman.enable = true;`. Keep that
line in that rebuild, then:

```sh
sudo podman volume rm haskoin-btc-node haskoin-btc-store
sudo podman image rm --force localhost/haskoin-pod-btc:latest
```

and drop the line in a later rebuild if nothing else uses Podman.

## The installer with the machine's Nix

`containers/pod/install --host-nix` builds the images with the Nix of
the machine, in its store, rather than in the container of Nix. Nothing
else changes: the same copy of the checkout, built as the flake
`path:` of that copy, the same images, loaded into the same Podman. The
store paths of the six images were the same from the machine's Nix 2.35
and from the container's 2.36, so the images are those that the binary
cache serves.

- **Which settings.** Those of the container's build (`nix_config` of
  `common.sh`), given in `NIX_CONFIG`. The daemon of a machine's Nix
  takes from a user that it does not trust only some of them: not the
  binary cache, its key, the sandbox or `always-allow-substitutes`. For
  such a user the installer leaves those out (the daemon would refuse
  each with a warning) and says how an administrator adds the cache:
  `extra-substituters` and `extra-trusted-public-keys` in
  `/etc/nix/nix.conf`, or `nix.settings` on NixOS. Without it, what
  `cache.nixos.org` lacks is compiled.
- **Who builds.** The person who runs the installer: for a pod for
  yourself, you, through the daemon; with `--system`, root, whom the
  daemon trusts, so the cache always works. `nix` is looked for on the
  PATH, then in `/nix/var/nix/profiles/default/bin`, where the
  installers of Nix put it and where `sudo` does not look.
- **What it keeps.** A link to each image in
  `~/.local/share/haskoin-pod/image-NETWORK` (for `--system`, in
  `/var/lib/haskoin-pod/`): an indirect root, which keeps the image's
  packages from Nix's garbage collector. The uninstaller removes the
  link of each network that it removes; the packages stay in the store
  until its next garbage collection, as any build of Nix.
- **When.** Only when asked, on every system. The container's Nix can
  take the project's binary cache with no one's leave; the machine's
  only if it trusts you or an administrator added the cache, so an
  automatic switch could turn an install of minutes into one of an hour.

## A pod for yourself, on NixOS

An ordinary user of a NixOS machine installs a pod for himself with the
installer, as on any system, and `--host-nix` builds it with the
machine's Nix. What it needs of the system's configuration, which an
administrator writes:

```nix
virtualisation.podman.enable = true;   # Podman, pasta, and Quadlet's generator of user units
users.users.alice = {
  isNormalUser = true;                 # which gives sub-ids (autoSubUidGidRange)
  linger = true;                       # the pods start at boot, with nobody logged in
};
# so that the build downloads what the binary cache holds
nix.settings = {
  extra-substituters = [ "https://packages.haskoin.com/nix" ];
  extra-trusted-public-keys = [ "packages.haskoin.com-1:CAHD+6SfMfX9ecXXerqQDPUqBn/xLzjcTqecq9eI/eg=" ];
};
```

Then, as that user, `containers/pod/install --host-nix btc`. This was
tried once in a machine of NixOS 26.11 with exactly these lines (below,
"What was run"); a reboot of that machine, and the installer's own
container of Nix on NixOS (without `--host-nix`), were not. `--system`
is refused on NixOS: the module is the pod for the machine.

## Without flakes

Flakes are how this repository offers its outputs to Nix: inputs pinned
by `flake.lock`, standard outputs (packages, a NixOS module, apps) and
`nix run`. They are still marked experimental, and must be turned on.
`default.nix` gives the same outputs to a Nix without them, through
[flake-compat](https://github.com/NixOS/flake-compat), pinned by its hash:

```sh
nix-build -A packages.x86_64-linux.haskoin-store
nix-build -A packages.x86_64-linux.pod-btcreg
```

It reads `flake.nix` and `flake.lock`, so it builds the same paths:
checked for `pod-btcreg` with flakes turned off.

## What was run

On 9 December 2026, on a workstation of 24 processors with KVM and Nix
2.35, the binary caches in reach:

| What | How | Time |
| --- | --- | --- |
| The module, on regtest, rootful | `scripts/release-tests nixos-pod` ([testing.md](testing.md#nixos-pod-the-pod-on-nixos)) | 1 min 23 s in all, the store built: a pod with a good `/health`, its programs as `haskoin-store` (391), `conmon` and `catatonit` as root, no pasta; its three ports on `127.0.0.1` (`podman port`); the node's RPC through its published port with the cookie; a reboot; the swap of the image while the pod ran; the removal, then the data deleted as above |
| A pod for yourself on NixOS | a machine of NixOS 26.11 with the lines of "A pod for yourself", then `install --host-nix btcreg` as `alice`, until `/health` was good | 5 min 4 s, most of it the build of `cabal2nix`'s output, which no cache holds |
| `--host-nix` elsewhere | `scripts/pod-test --host-nix`, on Fedora 45 | 383 s, against 356 s with the container of Nix |
| The same images | the store paths of the six images, from the machine's Nix 2.35.6 and from the container's Nix 2.36.0 | identical |
| `default.nix` | `nix-build -A packages.x86_64-linux.pod-btcreg` with flakes turned off | the path of the flake's `pod-btcreg` |
| `binaryCache.enable` | the module evaluated with the option on and off; and step 0 of `nixos-pod`, on the built system's `nix.conf` | on: the address and key of `containers/pod/nix-cache` beside `cache.nixos.org`; off: `cache.nixos.org` alone |
| ARM | `nix eval` of every output for `aarch64-linux`, and the module's assertions on `aarch64-linux` | the nodes and Valkey evaluate, the store's outputs need an ARM build to evaluate ([nix.md](nix.md), "Processors"); the module accepts `aarch64-linux` and refuses `riscv64-linux` |

Not run: the main networks and the testnets in the module; its options
`port`, `socket`, `redis`, `replaceOldDatabase`, `dropIns` and
`openFirewall` in a machine; a reboot
of the pod for yourself; the container of Nix on NixOS; `--system
--host-nix` on another system; a daemon of Nix that lets only a group
such as Debian's `nix-users` in; anything on ARM (aarch64), where not
even the store's outputs could be evaluated without an ARM builder
([nix.md](nix.md), "Processors").
