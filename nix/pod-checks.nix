# The fast checks of the pods (docs/testing.md), each a derivation that
# fails the flake's check when the pods are wrong, with no Podman running
# and no network:
#
#   quadlet-generated  quadlet/, packaging/quadlet/, coreos/ and microos/
#                      hold exactly what nix/quadlet.nix writes
#   native-generated   native/ holds exactly what nix/native.nix writes
#   packages-quadlet-dryrun  Quadlet's dry run reads the units of the
#                      distribution packages laid out as the packages, and
#                      the administrator's drop-ins, install them
#   quadlet-dryrun     Quadlet's own dry run takes every file, for a user
#                      and for root, one network at a time and all at once,
#                      and resolves every Pod= and Volume=
#   quadlet-tarballs   each release tarball unpacks to one folder
#                      haskoin-store-quadlet-NET/ with exactly quadlet/NET/
#   image-contents     each program of the image runs, each network's file
#                      is there, and the user 1001 owns its folders
#   packaging-refresh  packaging/refresh.d/test: refresh and the package
#                      scripts against stubs of systemctl, podman and
#                      dpkg-query, as dpkg and RPM run them
#   packaging-shellcheck  packaging/'s scripts and every package script, as
#                      rendered, pass shellcheck, with no line of 120
#                      characters or more
#   install-pod-shellcheck  scripts/install-pod and its tests pass
#                      shellcheck, with no line of 120 characters or more
#   install-pod-stubs  scripts/install-pod.d/test: the script against stubs
#                      of podman, systemctl, sudo, curl, apt-get and dnf
#   install-native-shellcheck  scripts/install-native and its tests pass
#                      shellcheck, with no line of 120 characters or more
#   install-native-stubs  scripts/install-native.d/test: the script against
#                      stubs of nix, systemctl, useradd, semanage, restorecon,
#                      curl and the package managers
#   install-pod-targets  the script's targets and key are those of
#                      packaging/targets and packaging/haskoin-store.asc
#   coreos-butane      butane --strict takes each example of coreos/ with no
#                      warning, and its files are, by path and bytes, those
#                      that scripts/install-pod writes on CoreOS in the stub test
#   microos-combustion each script of microos/ passes bash -n and shellcheck,
#                      and its files are, by path and bytes, those that
#                      scripts/install-pod writes on CoreOS in the stub test
#   install-pod-quadlet  Quadlet's dry run takes the folders the script
#                      wrote in that test, and the node's service carries
#                      its -rpcauth= unchanged
{ lib, runCommand, podman, gnutar, gzip, jq, shellcheck, openssl, util-linux, butane, python3
, quadlet, tarballs, image, networks, source, packagedSource, packagingScripts, installer, coreosSource, microosSource
, nativeFolder, nativeSource, nativeInstaller }:

let
  nets = lib.attrNames networks;
  quadletBin = "${podman}/libexec/podman/quadlet";
  installScripts = "scripts/install-pod scripts/install-pod.d/test scripts/install-pod.d/stubs/*";
  nativeScripts = "scripts/install-native scripts/install-native.d/test scripts/install-native.d/stubs/*";
  # the script's test, its folders kept for install-pod-quadlet
  install-pod-stubs = runCommand "install-pod-stubs" { nativeBuildInputs = [ openssl util-linux ]; } ''
    cp -r ${installer} src && chmod -R u+w src && cd src
    patchShebangs --build scripts
    mkdir $out
    bash scripts/install-pod.d/test scripts/install-pod ${source} nix/networks ${packagedSource} $out
  '';
  # every package script: each family's scripts for each kind of package
  renderedScripts = runCommand "package-scripts" { } ''
    mkdir $out
    for s in deb:preinst deb:postinst deb:prerm deb:postrm rpm:post rpm:preun rpm:postun; do
      for p in haskoin-store-container haskoin-store-btc haskoin-store-valkey-btc haskoin-store-bitcoind-btc; do
        bash ${packagingScripts}/scripts/render ''${s%:*} ''${s#*:} $p > $out/''${s/:/-}-$p
      done
    done
  '';
in
{
  inherit install-pod-stubs;

  packaging-refresh = runCommand "packaging-refresh" { } ''
    cp -r ${packagingScripts} src && chmod -R u+w src
    patchShebangs --build src
    bash src/refresh.d/test
    touch $out
  '';

  packaging-shellcheck = runCommand "packaging-shellcheck" { nativeBuildInputs = [ shellcheck ]; } ''
    files=$(grep -rlE '^(#!.*(ba)?sh|# shellcheck shell=)' ${packagingScripts} ${renderedScripts})
    shellcheck $files
    if grep -n '.\{120,\}' $files; then
      echo "lines of 120 characters or more" >&2; exit 1
    fi
    touch $out
  '';

  install-pod-shellcheck = runCommand "install-pod-shellcheck" { nativeBuildInputs = [ shellcheck ]; } ''
    cd ${installer}
    shellcheck ${installScripts}
    if grep -n '.\{120,\}' ${installScripts}; then
      echo "lines of 120 characters or more" >&2; exit 1
    fi
    touch $out
  '';

  install-native-shellcheck = runCommand "install-native-shellcheck" { nativeBuildInputs = [ shellcheck ]; } ''
    cd ${nativeInstaller}
    shellcheck ${nativeScripts}
    if grep -n '.\{120,\}' ${nativeScripts}; then
      echo "lines of 120 characters or more" >&2; exit 1
    fi
    touch $out
  '';

  install-native-stubs = runCommand "install-native-stubs" { nativeBuildInputs = [ util-linux ]; } ''
    cp -r ${nativeInstaller} src && chmod -R u+w src && cd src
    patchShebangs --build scripts
    bash scripts/install-native.d/test scripts/install-native .
    touch $out
  '';

  install-pod-targets = runCommand "install-pod-targets" { } ''
    awk '!/^#/ && NF { print $2 ":" $4 }' ${packagingScripts}/targets | grep -vx debian:sid | sort > want
    sed -n 's/^ *targets="\(.*\)"$/\1/p' ${installer}/scripts/install-pod | tr ' ' '\n' | sort > got
    if ! diff want got; then
      echo "the targets of scripts/install-pod are not those of packaging/targets (Debian sid left out)" >&2; exit 1
    fi
    test -e ${packagingScripts}/haskoin-store.asc || { echo "packaging/haskoin-store.asc is missing" >&2; exit 1; }
    sed -n '/BEGIN PGP/,/END PGP/p' ${installer}/scripts/install-pod > key
    if ! diff -q key ${packagingScripts}/haskoin-store.asc; then
      echo "the key in scripts/install-pod is not packaging/haskoin-store.asc" >&2; exit 1
    fi
    touch $out
  '';

  # coreos/ against the files that the script wrote on CoreOS, Podman 6
  coreos-butane = runCommand "coreos-butane" { nativeBuildInputs = [ butane python3 ]; } ''
    work=$TMPDIR/work; mkdir $work
    for bu in ${coreosSource}/*.bu; do
      name=$(basename "$bu" .bu)
      if ! butane --strict "$bu" > "$work/$name.ign" 2> "$work/err" || [ -s "$work/err" ]; then
        echo "$bu:" >&2; cat "$work/err" >&2; exit 1
      fi
      python3 -I - "$work/$name.ign" "$work/out" << 'PY'
    import base64, gzip, json, os, sys, urllib.parse
    ign = json.load(open(sys.argv[1]))
    for f in ign["storage"]["files"]:
        src = f["contents"]["source"]
        head, data = src.split(",", 1)
        data = base64.b64decode(data) if head.endswith(";base64") else urllib.parse.unquote_to_bytes(data)
        if f["contents"].get("compression") == "gzip":
            data = gzip.decompress(data)
        assert f["mode"] == 0o644, f["path"]
        prefix = "/etc/containers/systemd/"
        assert f["path"].startswith(prefix), f["path"]
        p = os.path.join(sys.argv[2], f["path"][len(prefix):])
        os.makedirs(os.path.dirname(p), exist_ok=True)
        open(p, "wb").write(data)
    units = ign["systemd"]["units"]
    assert units == [{"enabled": True, "name": "podman-auto-update.timer"}], units
    PY
    done
    if ! diff -r "$work/out" ${install-pod-stubs}/C-coreos/root; then
      echo "coreos/ does not hold the files that scripts/install-pod writes on CoreOS" >&2; exit 1
    fi
    touch $out
  '';

  # microos/ against the same files: the here-documents of each script
  microos-combustion = runCommand "microos-combustion" { nativeBuildInputs = [ shellcheck python3 ]; } ''
    work=$TMPDIR/work; mkdir $work
    for sh in ${microosSource}/*.combustion; do
      bash -n "$sh" || { echo "$sh: bash -n failed" >&2; exit 1; }
      shellcheck --shell=bash "$sh" || { echo "$sh: shellcheck failed" >&2; exit 1; }
      python3 -I - "$sh" "$work/out" << 'PY'
    import os, re, sys
    text = open(sys.argv[1]).read()
    lines = text.split("\n")
    assert lines[0] == "#!/bin/bash", lines[0]
    assert lines[1] == "# combustion: network", lines[1]
    assert "set -eu" in lines
    assert "  zypper --non-interactive install podman passt" in lines
    assert lines[-2] == "systemctl enable podman-auto-update.timer", lines[-2]
    assert lines[-1] == ""
    prefix = "/etc/containers/systemd/"
    i = 0
    n = 0
    while i < len(lines):
        m = re.fullmatch(r"cat > (/etc/containers/systemd/\S+) << 'HASKOIN_EOF'", lines[i])
        if m:
            path = m.group(1)
            j = i + 1
            while lines[j] != "HASKOIN_EOF":
                j += 1
            p = os.path.join(sys.argv[2], path[len(prefix):])
            os.makedirs(os.path.dirname(p), exist_ok=True)
            open(p, "w").write("".join(l + "\n" for l in lines[i + 1:j]))
            n += 1
            i = j
        i += 1
    assert n > 0
    PY
    done
    if ! diff -r "$work/out" ${install-pod-stubs}/C-coreos/root; then
      echo "microos/ does not hold the files that scripts/install-pod writes on CoreOS" >&2; exit 1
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
    if ! diff -r ${quadlet.packagedFolder} ${packagedSource}; then
      echo "packaging/quadlet/ differs from nix/quadlet.nix: run scripts/generate-quadlet" >&2
      exit 1
    fi
    if ! diff -r ${quadlet.butaneFolder} ${coreosSource}; then
      echo "coreos/ differs from nix/quadlet.nix: run scripts/generate-quadlet" >&2
      exit 1
    fi
    if ! diff -r ${quadlet.combustionFolder} ${microosSource}; then
      echo "microos/ differs from nix/quadlet.nix: run scripts/generate-quadlet" >&2
      exit 1
    fi
    touch $out
  '';

  native-generated = runCommand "native-generated" { } ''
    if ! diff -r ${nativeFolder} ${nativeSource}; then
      echo "native/ differs from nix/native.nix: run scripts/generate-quadlet" >&2
      exit 1
    fi
    touch $out
  '';

  # The cases of the spec of the packages (Tests, packages-quadlet-dryrun).
  # A layout is two folders, as on a machine: usr for
  # /usr/share/containers/systemd/ (the packages), etc for
  # /etc/containers/systemd/ (the administrator), which comes first.
  packages-quadlet-dryrun = runCommand "packages-quadlet-dryrun" { } ''
    export HOME=$TMPDIR
    src=${packagedSource}
    version=3.0.0-1
    fail() { echo "$case: $*" >&2; exit 1; }
    # $1: a new layout; then the packages of a network, by the folders of
    # packaging/quadlet/NET/ (NET/boot is the .deb's start at boot)
    lay() {
      local d=$1; shift
      mkdir -p "$d/usr" "$d/etc"
      sed "s/@VERSION@/$version/" $src/haskoin-store-container/haskoin-store.image > "$d/usr/haskoin-store.image"
      for p in "$@"; do cp -r "$src/$p/." "$d/usr/"; chmod -R u+w "$d/usr"; done
    }
    # the dry run of a layout, as root's Quadlet: no error, no warning
    dry() {
      if ! QUADLET_UNIT_DIRS="$PWD/$1/etc:$PWD/$1/usr" ${quadletBin} -dryrun > out 2> err; then
        cat err >&2; fail "Quadlet failed"
      fi
      if grep -i 'error\|warn' err; then fail "Quadlet complained"; fi
    }
    # the text of one service of the last dry run
    unit() { awk -v u="---$1.service---" '$0 == u { p = 1; next } /^---/ { p = 0 } p' out; }
    run() { unit "$1" | grep '^ExecStart=.* run '; }
    has() { grep -qF -- "$2" <<< "$1" || fail "no $2"; }
    hasnt() { if grep -qF -- "$2" <<< "$1"; then fail "has $2"; fi; }
    publishes() { unit haskoin-store-$1-pod | grep '^ExecStartPre=.*pod create' | grep -o -- '--publish [^ ]*' | sort; }

    case="the store alone"
    lay a btc/haskoin-store-btc btc/boot
    dry a
    test "$(publishes btc)" = "--publish 3000:3000" || fail "publishes $(publishes btc)"
    store=$(run haskoin-store-btc)
    hasnt "$store" REDIS_URL
    hasnt "$store" haskoin-store-bitcoind-btc
    has "$store" " localhost/haskoin-store:$version haskoin-store --net btc"

    case="the store and Valkey"
    lay b btc/haskoin-store-btc btc/haskoin-store-valkey-btc
    dry b
    has "$(run haskoin-store-btc)" "--env REDIS_URL=unix:/sockets/valkey.sock"
    has "$(unit haskoin-store-btc)" "Wants=haskoin-store-valkey-btc.service"

    case="the store and the node"
    lay c btc/haskoin-store-btc btc/haskoin-store-bitcoind-btc
    dry c
    test "$(publishes btc | wc -l)" = 3 || fail "publishes $(publishes btc)"
    for p in 3000:3000 8333:8333 127.0.0.1:8332:8332; do has "$(publishes btc)" "--publish $p"; done
    has "$(run haskoin-store-btc)" "-v haskoin-store-bitcoind-btc:/home/haskoin/.bitcoin:ro"
    hasnt "$(run haskoin-store-btc)" REDIS_URL

    case="all three, all six networks"
    nets="${lib.concatStringsSep " " nets}"
    all=()
    for n in $nets; do all+=("$n/haskoin-store-$n" "$n/haskoin-store-valkey-$n" "$n/haskoin-store-bitcoind-$n" "$n/boot"); done
    lay d "''${all[@]}"
    dry d
    test "$(grep -c '^---' out)" = $((1 + 7 * $(wc -w <<< "$nets"))) || fail "$(grep '^---' out)"
    for n in $nets; do
      for c in haskoin-store-$n haskoin-store-valkey-$n haskoin-store-bitcoind-$n; do
        r=$(run $c)
        # the pod by its name (Podman 6) or its ID's file (Podman 5)
        grep -qF -- "--pod haskoin-store-$n-pod " <<< "$r" \
          || grep -qF -- "--pod-id-file %t/haskoin-store-$n-pod.pod-id " <<< "$r" || fail "$c is not in its pod"
        has "$r" " localhost/haskoin-store:$version "
        has "$(unit $c)" "Requires=haskoin-store-image.service"
        hasnt "$r" "haskoin-$n-"
      done
      for v in haskoin-store-$n haskoin-store-$n-sockets haskoin-store-bitcoind-$n; do
        grep -q "^ExecStart=.* volume create .* $v$" <<< "$(unit $v-volume)" || fail "no volume $v"
      done
      has "$(run haskoin-store-$n)" "-v haskoin-store-$n:/home/haskoin/.haskoin-store "
      has "$(run haskoin-store-$n)" "-v haskoin-store-bitcoind-$n:/home/haskoin/.bitcoin:ro "
      has "$(run haskoin-store-$n)" "--env REDIS_URL=unix:/sockets/valkey.sock"
    done
    has "$(unit haskoin-store-image)" "podman image pull oci-archive:/usr/lib/haskoin-store/image.tar"

    case="another Valkey, another node"
    lay e btc/haskoin-store-btc
    mkdir -p e/etc/haskoin-store-btc.container.d
    printf '%s\n' '[Container]' 'Secret=haskoin-store-btc-redis,type=env,target=REDIS_URL' \
      > e/etc/haskoin-store-btc.container.d/valkey.conf
    printf '%s\n' '[Unit]' 'RequiresMountsFor=/srv/haskoin/btc-blocks' '[Container]' \
      'Secret=haskoin-store-btc-node-rpc,type=env,target=NODE_RPC' \
      'Environment=NODE_BLOCKS=/srv/haskoin/btc-blocks' \
      'Volume=/srv/haskoin/btc-blocks:/srv/haskoin/btc-blocks:ro' > e/etc/haskoin-store-btc.container.d/node.conf
    dry e
    store=$(run haskoin-store-btc)
    has "$store" "--secret haskoin-store-btc-redis,type=env,target=REDIS_URL"
    has "$store" "--secret haskoin-store-btc-node-rpc,type=env,target=NODE_RPC"
    has "$store" "-v /srv/haskoin/btc-blocks:/srv/haskoin/btc-blocks:ro"
    has "$store" "--env NODE_BLOCKS=/srv/haskoin/btc-blocks"
    hasnt "$store" "--env REDIS_URL"
    has "$(unit haskoin-store-btc)" "RequiresMountsFor=/srv/haskoin/btc-blocks"

    case="the start at boot"
    dry a
    has "$(unit haskoin-store-btc-pod)" "WantedBy=multi-user.target"
    dry b
    hasnt "$(unit haskoin-store-btc-pod)" "WantedBy="

    case="the start at boot turned off"
    mkdir -p a/etc/haskoin-store-btc.pod.d
    : > a/etc/haskoin-store-btc.pod.d/10-boot.conf
    dry a
    hasnt "$(unit haskoin-store-btc-pod)" "WantedBy="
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
