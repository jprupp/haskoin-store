# Sourced by repo-apt and repo-dnf: import the key that signs into the
# GnuPG home in memory that packaging/repo gives the container (GNUPGHOME,
# a tmpfs), check it, and write the public key of keys/. Nothing of the
# secret key is printed. The agent that gpg starts dies with the container.

# import_key: sets KEY_FPR, the fingerprint of the key that signs
import_key() {
  gpg --batch --quiet --import /key.asc 2> /dev/null || {
    echo "the key given cannot be imported" >&2
    exit 1
  }
  KEY_FPR=$(gpg --batch --with-colons --list-secret-keys | awk -F: '/^fpr:/ { print $10; exit }')
  [ -n "$KEY_FPR" ] || {
    echo "the key given holds no secret key" >&2
    exit 1
  }
  published=$(gpg --batch --with-colons --show-keys /published.asc | awk -F: '/^fpr:/ { print $10; exit }')
  mkdir -p /out/keys
  if [ "$KEY_FPR" = "$published" ]; then
    # the published key, as the repository keeps it
    cp /published.asc /out/keys/haskoin-store.asc
  elif [ "$OTHER_KEY" = true ]; then
    gpg --batch --armor --export "$KEY_FPR" > /out/keys/haskoin-store.asc
  else
    echo "the key given ($KEY_FPR) is not packaging/haskoin-store.asc ($published):" \
      "--other-key signs with it, for tests" >&2
    exit 1
  fi
  echo "signing with $KEY_FPR"
}

# place FILE DIR SAME: copy a package into DIR, unless DIR has it already;
# a file there of the same name and other content stops the run. SAME is
# the command that says whether two files are the same package. One
# exception: a package of a node (haskoin-bitcoin-core and
# haskoin-bitcoin-cash-node) is the official archive of a version that
# stays the same from one release of the store to the next, and a build of
# it is not byte for byte the same twice: of those, the file published
# stays and the new one is dropped, with a line that says so. A changed
# recipe needs a new --revision, and so another name.
place() {
  local file=$1 dir=$2 same=$3 dest
  dest=$dir/$(basename "$file")
  if [ -e "$dest" ]; then
    if $same "$file" "$dest"; then
      echo "kept: ${dest#/out/}"
      return 1
    fi
    case $(basename "$file") in
      haskoin-bitcoin-core[_-]* | haskoin-bitcoin-cash-node[_-]*)
        echo "kept: ${dest#/out/} (a node package built again with other bytes: the file published stays)"
        return 1
        ;;
    esac
    echo "${dest#/out/} is published already, with other content: build again with another --revision" >&2
    exit 1
  fi
  mkdir -p "$dir"
  return 0
}
