# The fast checks of the pods (docs/testing.md), each a derivation that
# fails the flake's check when the pods are wrong, with no Podman running
# and no network:
#
#   quadlet-generated  quadlet/ holds exactly what nix/quadlet.nix writes
#   quadlet-dryrun     Quadlet's own dry run takes every file, for a user
#                      and for root, one network at a time and all at once,
#                      and resolves every Pod= and Volume=
#   quadlet-tarballs   each release tarball unpacks to one folder
#                      haskoin-store-quadlet-NET/ with exactly quadlet/NET/
#   image-contents     each program of the image runs, each network's file
#                      is there, and the user 1001 owns its folders
#   install-pod-shellcheck  scripts/install-pod and its tests pass
#                      shellcheck, with no line of 120 characters or more
#   install-pod-stubs  scripts/install-pod.d/test: the script against stubs
#                      of podman, systemctl, sudo and curl
#   install-pod-quadlet  Quadlet's dry run takes the folders the script
#                      wrote in that test, and the node's service carries
#                      its -rpcauth= unchanged
{ lib, runCommand, podman, gnutar, gzip, jq, shellcheck, openssl, util-linux
, quadlet, tarballs, image, networks, source, installer }:

let
  nets = lib.attrNames networks;
  quadletBin = "${podman}/libexec/podman/quadlet";
  installScripts = "scripts/install-pod scripts/install-pod.d/test scripts/install-pod.d/stubs/*";
  # the script's test, its folders kept for install-pod-quadlet
  install-pod-stubs = runCommand "install-pod-stubs" { nativeBuildInputs = [ openssl util-linux ]; } ''
    cp -r ${installer} src && chmod -R u+w src && cd src
    patchShebangs --build scripts
    mkdir $out
    bash scripts/install-pod.d/test scripts/install-pod ${source} nix/networks $out
  '';
in
{
  inherit install-pod-stubs;

  install-pod-shellcheck = runCommand "install-pod-shellcheck" { nativeBuildInputs = [ shellcheck ]; } ''
    cd ${installer}
    shellcheck ${installScripts}
    if grep -n '.\{120,\}' ${installScripts}; then
      echo "lines of 120 characters or more" >&2; exit 1
    fi
    touch $out
  '';

  install-pod-quadlet = runCommand "install-pod-quadlet" { } ''
    export HOME=$TMPDIR
    ran=0
    for folder in ${install-pod-stubs}/*/*; do
      if [ "''${folder##*/}" = user ]; then mode=-user; else mode=; fi
      if ! QUADLET_UNIT_DIRS=$folder ${quadletBin} $mode -dryrun > out 2> err || grep -qi 'error\|warn' err; then
        echo "$folder:" >&2; cat err >&2; exit 1
      fi
      for conf in $(find $folder -path '*-node.container.d/rpcauth.conf'); do
        want=$(sed -n 's/^Exec=.* \(-rpcauth=.*\)$/\1/p' $conf)
        test -n "$want" && grep -qF -- " $want" out || { echo "$folder: the node's service lacks $want" >&2; exit 1; }
      done
      ran=$((ran + 1))
    done
    test $ran -ge 4 || { echo "only $ran folders from the test" >&2; exit 1; }
    touch $out
  '';

  quadlet-generated = runCommand "quadlet-generated" { } ''
    if ! diff -r ${quadlet.folder} ${source}; then
      echo "quadlet/ differs from nix/quadlet.nix: run scripts/generate-quadlet" >&2
      exit 1
    fi
    touch $out
  '';

  quadlet-dryrun = runCommand "quadlet-dryrun" { } ''
    export HOME=$TMPDIR
    dry() {
      # $1: the folder; $2: -user or nothing
      if ! QUADLET_UNIT_DIRS="$1" ${quadletBin} $2 -dryrun > "$TMPDIR/out" 2> "$TMPDIR/err"; then
        cat "$TMPDIR/err" >&2; exit 1
      fi
      if grep -qi 'error\|warn' "$TMPDIR/err"; then
        cat "$TMPDIR/err" >&2; exit 1
      fi
    }
    mkdir all
    ${lib.concatMapStrings (net: ''
      for mode in "" -user; do
        dry ${source}/${net} "$mode"
        # the pod, three containers, three volumes, each a service
        for unit in haskoin-${net}-pod haskoin-${net}-node haskoin-${net}-valkey haskoin-${net}-store \
                    haskoin-${net}-node-volume haskoin-${net}-store-volume haskoin-${net}-sockets-volume; do
          grep -q "^---$unit.service---$" "$TMPDIR/out" || { echo "$net $mode: no $unit.service" >&2; exit 1; }
        done
        # the containers join the pod, and the volumes are those of their files
        test "$(grep -c -- ' --pod haskoin-${net} ' "$TMPDIR/out")" = 3 \
          || { echo "$net $mode: not every container joins the pod" >&2; exit 1; }
        for v in node store sockets; do
          grep -q -- "-v haskoin-${net}-$v:" "$TMPDIR/out" || { echo "$net $mode: volume $v not mounted" >&2; exit 1; }
        done
      done
      cp ${source}/${net}/* all/
    '') nets}
    dry all ""
    dry all -user
    touch $out
  '';

  quadlet-tarballs = runCommand "quadlet-tarballs" { nativeBuildInputs = [ gnutar gzip ]; } ''
    ${lib.concatMapStrings (net: ''
      want=$(cd ${source}/${net} && ls | sed 's|^|haskoin-store-quadlet-${net}/|' | sort)
      got=$(tar -tzf ${tarballs}/haskoin-store-quadlet-${net}.tar.gz | sed 's|/$||' | grep -vx 'haskoin-store-quadlet-${net}' | sort)
      if [ "$want" != "$got" ]; then
        echo "haskoin-store-quadlet-${net}.tar.gz holds:" >&2; echo "$got" >&2; exit 1
      fi
      mkdir ${net} && tar -xzf ${tarballs}/haskoin-store-quadlet-${net}.tar.gz -C ${net}
      diff -r ${source}/${net} ${net}/haskoin-store-quadlet-${net}
    '') nets}
    touch $out
  '';

  image-contents = runCommand "image-contents" { nativeBuildInputs = [ gnutar jq ]; } ''
    mkdir image root
    ${image} | tar -xf - -C image
    manifest=image/manifest.json
    config=image/$(jq -r '.[0].Config' $manifest)
    test "$(jq -r .config.User $config)" = 1001:1001 || { echo "the image's user is not 1001" >&2; exit 1; }
    for layer in $(jq -r '.[0].Layers[]' $manifest); do
      tar -xf image/$layer -C root
      tar -tvf image/$layer >> listing
    done
    # each program runs (links into the Nix store, which the check sees)
    for p in haskoin-store valkey-server bitcoind-btc bitcoin-cli-btc bitcoind-bch bitcoin-cli-bch; do
      test -L root/bin/$p || { echo "no /bin/$p" >&2; exit 1; }
    done
    # bitcoind makes its data folder's wallets folder even for -version
    export HOME=$TMPDIR
    $(readlink root/bin/haskoin-store) --version
    $(readlink root/bin/valkey-server) --version
    $(readlink root/bin/bitcoind-btc) -version | head -1
    $(readlink root/bin/bitcoind-bch) -version | head -1
    test -s root/etc/ssl/certs/ca-bundle.crt
    test -s root/etc/haskoin/valkey.conf
    ${lib.concatMapStrings (net: ''
      test -s root/etc/haskoin/${net}/bitcoin.conf || { echo "no settings for ${net}" >&2; exit 1; }
    '') nets}
    # the user's folders, where the volumes are mounted, are 1001's, and
    # nothing in the image belongs to any other user but root
    for d in home/haskoin/.bitcoin home/haskoin/.haskoin-store sockets; do
      grep -q " 1001/1001 .* \(\./\)\?$d/\?$" listing || { echo "$d is not 1001's" >&2; exit 1; }
    done
    if awk '{print $2}' listing | grep -v '^0/0$' | grep -v '^1001/1001$' | grep -q .; then
      echo "a file of the image belongs to a user other than root and 1001" >&2; exit 1
    fi
    grep -q '^haskoin:x:1001:1001:' root/etc/passwd
    touch $out
  '';
}
