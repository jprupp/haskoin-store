# shellcheck shell=bash
# Sourced by the tests of packaging/check.d/. The environment is set by
# packaging/check: PKG_COMMIT, PKG_WORK, PKG_REPO (the checkout), PKG_HERE
# (its packaging/). Containers of the tests are named dp-*.

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# standin FILE VERSION: a tiny image, made as the real one is (skopeo copy to
# an oci-archive: file), named localhost/haskoin-store:TAG inside
standin() {
  local file=$1 tag layer id
  tag=$("$PKG_HERE/version" --tag "$2")
  layer=$(mktemp -d)
  echo "stand-in" > "$layer/f"
  tar -cf "$layer/layer.tar" -C "$layer" f
  id=localhost/dp-standin:$$-$RANDOM
  podman import --quiet "$layer/layer.tar" "$id" > /dev/null
  rm -f "$file"
  skopeo copy --quiet "containers-storage:$id" "oci-archive:$file:localhost/haskoin-store:$tag"
  podman rmi "$id" > /dev/null
  rm -rf "$layer"
}

# value KEY FILE: a line key=value of build.info
value() { sed -n "s/^$1=//p" "$2"; }

# release_set N: the packages of the release (package.yaml's version) with
# the revision N, built with a stand-in image into $PKG_WORK/release-N, unless
# they are there. A second and a third version for the tests of the repositories.
release_set() {
  local n=$1 dir=$PKG_WORK/release-$1
  (
    flock 9
    if [ -f "$dir/build.info" ] && [ "$(value commit "$dir/build.info")" = "$PKG_COMMIT" ]; then
      exit 0
    fi
    local tmp x v
    tmp=$(mktemp -d "$PKG_WORK/release-$n.tmp.XXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    x=$(git -C "$PKG_REPO" show "$PKG_COMMIT:package.yaml" | sed -n 's/^version: *//p')
    v=$("$PKG_HERE/version" --commit "$PKG_COMMIT" --release "$x" --revision "$n")
    standin "$tmp/standin.tar" "$v"
    "$PKG_HERE/build" --commit "$PKG_COMMIT" --release "$x" --revision "$n" \
      --image "$tmp/standin.tar" --out "$tmp/out" --prefix "dp-build-$$-$RANDOM" > /dev/null
    rm -rf "$dir"
    mv "$tmp/out" "$dir"
  ) 9> "$PKG_WORK/release-$n.lock"
}

# pre_set: the pre-release packages that packages-build made
pre_set() {
  (
    flock 9
    if [ -f "$PKG_WORK/packages/build.info" ] \
      && [ "$(value commit "$PKG_WORK/packages/build.info")" = "$PKG_COMMIT" ]; then
      exit 0
    fi
    PKG_HOLDING_PACKAGES_LOCK=1 "$PKG_HERE/check.d/packages-build" > /dev/null
  ) 9> "$PKG_WORK/packages.lock"
}

# copy_set NAME DST: copy a built package set from $PKG_WORK under a shared lock
copy_set() {
  local name=$1 dst=$2
  (
    flock -s 9
    cp -R "$PKG_WORK/$name" "$dst"
  ) 9> "$PKG_WORK/$name.lock"
}

# start_http_server DIR PORT_FILE: serve DIR on 127.0.0.1:0, write the bound
# port to PORT_FILE, and set HTTP_SERVER_PID and HTTP_SERVER_PORT
start_http_server() {
  local dir=$1 port_file=$2
  rm -f "$port_file"
  python3 - "$dir" "$port_file" > /dev/null 2>&1 << 'PY' &
import functools, http.server, os, sys

directory, port_file = sys.argv[1], sys.argv[2]


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


handler = functools.partial(Quiet, directory=directory)
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
tmp = port_file + ".tmp"
with open(tmp, "w") as f:
    f.write(f"{server.server_address[1]}\n")
os.replace(tmp, port_file)
server.serve_forever()
PY
  HTTP_SERVER_PID=$!
  for _ in $(seq 100); do
    [ -s "$port_file" ] && break
    kill -0 "$HTTP_SERVER_PID" 2> /dev/null || fail "http server exited before binding"
    sleep 0.05
  done
  [ -s "$port_file" ] || fail "http server did not write its port"
  HTTP_SERVER_PORT=$(cat "$port_file")
  export HTTP_SERVER_PID HTTP_SERVER_PORT
}

# throwaway_key DIR NAME: a GnuPG key with no passphrase, made in a
# temporary home; its secret half (armored, with a marker line in a Comment
# header) in DIR/NAME.key and its public half in DIR/NAME.pub. Prints nothing.
throwaway_key() {
  local dir=$1 name=$2 home
  home=$(mktemp -d)
  GNUPGHOME=$home gpg --batch --quiet --passphrase '' --quick-generate-key "dp throwaway $name <$name@example.org>" \
    ed25519 sign never 2> /dev/null
  GNUPGHOME=$home gpg --batch --armor --export "$name@example.org" > "$dir/$name.pub"
  GNUPGHOME=$home gpg --batch --armor --export-secret-keys "$name@example.org" 2> /dev/null |
    sed "1a Comment: $MARKER" > "$dir/$name.key"
  GNUPGHOME=$home gpgconf --kill all 2> /dev/null || true
  rm -rf "$home"
}
