# The test nixos-pod of scripts/release-tests (docs/testing.md): the
# NixOS module of the pod (nix/nixos-module.nix, nixosModules.pod) in a virtual machine of
# NixOS 26.11, made and driven by NixOS's own test framework from the
# machine's Nix. Not a check of the flake: nix flake check would build it.
#
#   nix build --impure --expr '(import ./scripts/release-tests.d/nixos-pod.nix {
#     flake = builtins.getFlake (toString ./.); }).driver'
#   TMPDIR=FOLDER XDG_RUNTIME_DIR=FOLDER ./result/bin/nixos-test-driver
#
# (scripts/release-tests nixos-pod runs both, the second in a folder of its
# own.)
#
# The machine has the pod of regtest of Bitcoin, from three lines of its
# configuration. The test proves, in order:
#
#   0. The option binaryCache.enable puts the address and key of
#      containers/pod/nix-cache in the system's nix.conf (the specialisation
#      cache), and without it nix.conf has neither.
#   1. nixos-rebuild's work at boot gives a running pod: units of the
#      system's systemd, in the Podman of root, on its bridge, the programs
#      run as haskoin-store, its three ports on 127.0.0.1 and no other;
#      101 blocks mined make the store healthy (/health) and a block more
#      reaches it (/block/best).
#   2. After a reboot the pod is back by itself, at the same height, and the
#      image was not loaded again.
#   3. A change of the store (the specialisation changed: another build of
#      it, so another image) and a switch: the new image is loaded while the
#      pod runs, then the pod restarts on it, at the same height.
#   4. The module's lines removed (the specialisation removed) and a switch:
#      the pod stops, and its data stays; the commands of docs/nixos.md
#      delete it, with Podman kept on the machine as that page says.
{ flake }:

let
  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
  store = flake.packages.x86_64-linux.haskoin-store;
  # another build of the same store: a copy with one file more, so another
  # package, and so another image, with no compile
  changed = pkgs.runCommand "haskoin-store-${store.version}-changed" { inherit (store) version; } ''
    cp -r ${store} $out
    chmod u+w $out
    echo "a change for the test nixos-pod" > $out/changed
  '';
in
pkgs.testers.runNixOSTest {
  name = "haskoin-store-nixos-pod";

  nodes.machine = { lib, ... }: {
    imports = [ flake.nixosModules.pod ];

    # the three lines of a user's configuration
    services.haskoin-store-pod.networks.btcreg = { };

    virtualisation.memorySize = 4096;
    virtualisation.cores = 4;
    # the image and the volumes, in the Podman storage of root
    virtualisation.diskSize = 8192;
    environment.systemPackages = [ pkgs.curl pkgs.jq ];

    specialisation.changed.configuration = {
      services.haskoin-store-pod.package = changed;
    };
    specialisation.cache.configuration = {
      services.haskoin-store-pod.binaryCache.enable = true;
    };
    specialisation.removed.configuration = {
      services.haskoin-store-pod.networks = lib.mkForce { };
      # docs/nixos.md, "Removing it, and the data": Podman kept, to delete
      # the volumes with it
      virtualisation.podman.enable = true;
    };
  };

  # the file of the cache, which the script reads with its own parser
  testScript = ''
    CACHE_FILE = "${../../containers/pod/nix-cache}"
  '' + builtins.readFile ./nixos-pod.py;
}
