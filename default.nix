# The flake's outputs for a Nix that has flakes off (docs/nixos.md,
# "Without flakes"): flake-compat reads flake.nix and flake.lock, so the
# inputs are the same, pinned the same.
#
#   nix-build -A packages.x86_64-linux.haskoin-store
#   imports = [ (import /path/to/haskoin-store).nixosModules.default ];   # .pod for the pod
(import (fetchTarball {
  # NixOS/flake-compat v1.1.0
  url = "https://github.com/NixOS/flake-compat/archive/ff81ac966bb2cae68946d5ed5fc4994f96d0ffec.tar.gz";
  sha256 = "19d2z6xsvpxm184m41qrpi1bplilwipgnzv9jy17fgw421785q1m";
}) { src = ./.; }).outputs
