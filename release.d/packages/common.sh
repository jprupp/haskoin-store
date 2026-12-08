# Sourced by the scripts of release.d/packages: the settings, the release,
# messages, the marks of steps done, and the one way of uploading.
# shellcheck shell=bash disable=SC2034,SC2154
#
# A script sets prog (its name in messages) before it sources this file.
# The variables set here are for the scripts that source it (SC2034), and
# prog is theirs (SC2154).

say() { echo "$prog: $*"; }
die() {
  echo "$prog: $*" >&2
  exit 1
}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)

# The settings (release.d/README.md): NAME=value lines of the file that
# HASKOIN_RELEASE_SETTINGS names. Those of the other hooks are passed over;
# a name of ours that is not known stops the script, so that a misspelt
# setting is not taken for a missing one.
PACKAGES=""
PACKAGES_PUBLISH=""
PACKAGES_NIX_PUBLISH=""
PACKAGES_URL="https://packages.haskoin.com"
PACKAGES_SITE=""
PACKAGES_REPO_KEY=""
PACKAGES_NIX_KEY=""
PACKAGES_CACHE="${HASKOIN_PACKAGES_WORK:-$HOME/.cache/haskoin-packages}"
TESTS="all"
settings="${HASKOIN_RELEASE_SETTINGS:-${XDG_CONFIG_HOME:-$HOME/.config}/haskoin-store/release.env}"
[ -f "$settings" ] || die "no settings file $settings: release.d/README.md says what it holds"
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    "" | "#"*) continue ;;
    *=*) ;;
    *) die "$settings: not a line NAME=value: $line" ;;
  esac
  case "${line%%=*}" in
    PACKAGES | PACKAGES_PUBLISH | PACKAGES_NIX_PUBLISH | PACKAGES_URL | PACKAGES_SITE) ;;
    PACKAGES_REPO_KEY | PACKAGES_NIX_KEY | PACKAGES_CACHE | TESTS) ;;
    PACKAGES_* | TESTS_*) die "$settings: no setting is named ${line%%=*}" ;;
    *) continue ;;
  esac
  printf -v "${line%%=*}" '%s' "${line#*=}"
done < "$settings"
PACKAGES_URL=${PACKAGES_URL%/}

# packages_on: true when the packages are published, false when
# PACKAGES=off; any other value stops the script.
packages_on() {
  case "$PACKAGES" in
    on) return 0 ;;
    off) return 1 ;;
    *) die "$settings: PACKAGES must be on or off" ;;
  esac
}

# need NAME WHAT: stop unless the setting NAME is given.
need() {
  [ -n "${!1}" ] || die "$settings: $1, $2"
}

# need_file NAME WHAT: the setting NAME names a file that can be read.
need_file() {
  need "$1" "$2"
  [ -f "${!1}" ] && [ -r "${!1}" ] || die "$settings: $1=${!1}: no file that can be read there"
}

# need_tools COMMAND...: each is on the PATH.
need_tools() {
  local tool
  for tool in "$@"; do
    command -v "$tool" > /dev/null || die "the command $tool is not on the PATH"
  done
}

# The release: from haskell-release (RELEASE_*), or by hand from
# package.yaml and the checkout, with the work folder that haskell-release
# would give this commit.
name=${RELEASE_NAME:-$(sed -n 's/^name: *//p' "$repo/package.yaml" | head -n 1)}
version=${RELEASE_VERSION:-$(sed -n 's/^version: *//p' "$repo/package.yaml" | head -n 1)}
commit=${RELEASE_COMMIT:-$(git -C "$repo" rev-parse HEAD)}
work="${RELEASE_WORK:-${XDG_STATE_HOME:-$HOME/.local/state}/haskell-release/$name-$version-${commit:0:12}/work}"

# The folders that the hooks hand to each other, in the work folder of the
# release: the images of the pods, the packages built (the --work of
# packaging/build, which holds this release's packages alone), the Nix
# cache of what this release adds, and the stamped install.sh.
images=$work/pod-images
built=$work/packages
nix_cache=$work/nix-cache
script=$work/install.sh

# step NAME COMMAND...: run a step of a script unless it ended well before
# for this release, so that a script stopped half way goes on from where it
# stopped. The marks are in the work folder.
step() {
  local mark=$work/done/$prog-$1
  shift
  if [ -e "$mark" ]; then
    say "$(basename "$mark") ended well already: skipped"
    return 0
  fi
  "$@"
  mkdir -p "$work/done"
  : > "$mark"
}

# upload RSYNC-ARGUMENT...: the server's rule for every upload: files 644,
# folders 755, and never --delete, so that a client that read an older index
# still finds every file that it names.
upload() {
  rsync -a --chmod=D755,F644 "$@"
}

# reachable ADDRESS: rsync lists the folder at ADDRESS, or the script stops.
reachable() {
  rsync --list-only "${1%/}/" > /dev/null || die "rsync cannot list $1"
}

# The public key of the Nix cache that containers/pod/nix-cache pins, and
# its address.
pinned_nix() {
  awk -v want="$1" '$1 == want { print $2 }' "$repo/containers/pod/nix-cache"
}
