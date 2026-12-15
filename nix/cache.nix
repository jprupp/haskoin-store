# The address and the public key of the binary cache of haskoin-store: the
# lines "url ADDRESS" and "key KEY" of nix/nix-cache, which is
# their one home (the NixOS module
# nix/nixos-native.nix reads them here).
{ lib, nixCache }:

let
  lines = lib.splitString "\n" (builtins.readFile nixCache);
  matches = builtins.filter (m: m != null) (map (builtins.match "(url|key) +([^ ]+) *") lines);
  fields = builtins.listToAttrs (map (m: lib.nameValuePair (lib.head m) (lib.last m)) matches);
  field = name: fields.${name} or (throw "nix/nix-cache has no line ${name}");
in
{ url = field "url"; key = field "key"; }
