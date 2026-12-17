# shellcheck shell=bash
# Sourced by the scripts of packaging/repo that hold the secret key, inside
# a container with no network, a read-only root and a GnuPG home in memory
# (GNUPGHOME, a tmpfs) that ends with the container. The key is mounted at
# /key.asc, the published public key at /published.asc. Nothing of the key
# is ever printed, and tracing is off.
set +x

# import_key: sets KEY_FPR, the fingerprint of the key that signs, after
# checking it is the published one (OTHER_KEY=true allows another)
import_key() {
  gpg --batch --quiet --import /key.asc 2> /dev/null || {
    echo "the key given cannot be imported" >&2
    exit 1
  }
  KEY_FPR=$(gpg --batch --with-colons --list-secret-keys | awk -F: '/^fpr:/ { print $10; exit }')
  [ -n "$KEY_FPR" ] || { echo "the key given holds no secret key" >&2; exit 1; }
  published=$(gpg --batch --with-colons --show-keys /published.asc | awk -F: '/^fpr:/ { print $10; exit }')
  if [ "$KEY_FPR" != "$published" ] && [ "${OTHER_KEY:-false}" != true ]; then
    echo "the key given ($KEY_FPR) is not packaging/haskoin-store.asc ($published):" \
      "--other-key signs with it, for tests" >&2
    exit 1
  fi
  echo "signing with $KEY_FPR"
}

# public_key FILE: the public key of the repositories, written to FILE
public_key() {
  if [ "$KEY_FPR" = "$published" ]; then
    cp /published.asc "$1"
  else
    gpg --batch --armor --export "$KEY_FPR" > "$1"
  fi
}

# put FILE DEST: copy FILE to DEST, unless DEST has it, with the same bytes;
# other bytes stop the run. Returns 0 if it was copied, 1 if kept.
put() {
  local file=$1 dest=$2
  if [ -e "$dest" ]; then
    if cmp -s "$file" "$dest"; then echo "kept: ${dest#/site/}"; return 1; fi
    echo "${dest#/site/} is published already, with other content: build again with --revision" >&2
    exit 1
  fi
  mkdir -p "$(dirname "$dest")"
  cp "$file" "$dest.part" && mv "$dest.part" "$dest"
  chmod 644 "$dest"
  echo "added: ${dest#/site/}"
}
