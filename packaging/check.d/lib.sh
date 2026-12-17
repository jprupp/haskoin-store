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
  id=localhost/dp-standin:$$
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
  local n=$1 dir=$PKG_WORK/release-$1 x v
  [ -f "$dir/build.info" ] && return 0
  x=$(git -C "$PKG_REPO" show "$PKG_COMMIT:package.yaml" | sed -n 's/^version: *//p')
  v=$("$PKG_HERE/version" --commit "$PKG_COMMIT" --release "$x" --revision "$n")
  standin "$PKG_WORK/standin-r$n.tar" "$v"
  "$PKG_HERE/build" --commit "$PKG_COMMIT" --release "$x" --revision "$n" \
    --image "$PKG_WORK/standin-r$n.tar" --out "$dir" --prefix dp-build > /dev/null
}

# pre_set: the pre-release packages that packages-build made
pre_set() {
  [ -f "$PKG_WORK/packages/build.info" ] || "$PKG_HERE/check.d/packages-build" > /dev/null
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
