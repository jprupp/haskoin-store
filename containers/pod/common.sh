# shellcheck shell=bash disable=SC2034 # its variables are read by the scripts that source it
# What containers/pod/install and containers/pod/uninstall share: the table
# of networks, the names of what they make, and the two targets. A pod is
# a set of Quadlet units (podman-systemd.unit(5)), from the same templates
# in both targets:
#
#   user install    the pods of the user who runs the script: that user's
#                   rootless Podman and systemd (systemctl --user), with
#                   pasta for the network
#   --system        the pods of the machine, installed with sudo: the
#                   Podman of root and the machine's systemd, as Podman
#                   documents a system service, with Podman's bridge for
#                   the network; the programs in the containers run as the
#                   system user haskoin-store, never as root
#
# Sourced, not run.

pod_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
prog=$(basename "$0")
# Whether the store may replace a database that it cannot convert
# (install --replace-old-database).
replace_db=false

# The system user of --system, as whom the programs of every container of
# the pods run (User= and Group= of the drop-in user.conf, write_user):
# a system account, with no login and no home, whose ids no person's
# account has. One for the three programs: the store reads the node's
# block files, which the node writes readable by their owner alone. The
# uninstaller knows that the installer made it by its comment; a user of
# that name that the installer did not make is never taken over, nor
# removed.
system_user=haskoin-store
system_comment="haskoin-store pods (containers/pod/install)"
# Where the Quadlet units of --system go: the folder of an administrator's
# units of the Podman of root (podman-systemd.unit(5)).
system_unit_dir=/etc/containers/systemd
# Where a pod package puts the units of its network instead (install
# --packaged): the folder of the distribution's units. A pod of the
# machine is a package's or a checkout's, and each installer refuses the
# other's. The drop-in of the user's ids is in system_unit_dir for both.
package_unit_dir=/usr/share/containers/systemd

# The network that all the pods of the machine share (--system): a Podman
# bridge of its own, from the unit units/haskoin-store.network, so that the
# machine's firewall can name the pods' traffic. The network and its bridge
# interface have the same name (the interface's limit is 15 characters).
# The subnet is one that Podman's own networks do not take (the default
# network has 10.88.0.0/16, new ones start at 10.89.0.0/24); the node lets
# the gateway into its RPC (units/NAME-node.container).
network_name=haskoin-store
network_unit=haskoin-store.network
network_subnet=10.89.88.0/24
network_gateway=10.89.88.1
# What the installer adds to ufw, when it is on (ufw_sync): every rule has
# a comment that starts with this, and the uninstaller removes those only.
ufw_comment=haskoin-store-pod

# The layout of the machine's pods before 3.0.0's release, which a
# pre-release installed: the pods in the rootless Podman of haskoin-store,
# with its home in old_home, lingering on, its units in its user manager,
# and a system unit around each pod (old_wrapper_dirs: a checkout's, then
# a package's). The installers refuse to install over it; the uninstaller
# removes it (docs/containers.md, "The layout before 3.0.0").
old_home=/var/lib/haskoin-store
old_wrapper_dirs="/etc/systemd/system /usr/lib/systemd/system"

# The first line of every unit that the installer writes. The uninstaller
# removes only files that start with it, never a drop-in of the user's.
marker="# Written by containers/pod/install of haskoin-store."

# The images, one for each network, which its pod's three containers run.
# Each carries the label org.haskoin.pod, whose value is its network, so
# that the scripts find it and its older builds, which no tag names any
# more; and the release of the store in org.haskoin.pod.version. The units
# name the tag :latest, which the installer moves once every image is in.
label=org.haskoin.pod
image_of() { echo "localhost/haskoin-pod-$1"; }

# Nix, which builds the images, runs in a container of this image, by the
# digest of its index of architectures, with its store, /nix, in a volume
# of the user who builds (README, "Running in a Podman pod"): the user of
# the pods, or for --system the user who ran sudo. Nothing of Nix is
# needed on the machine.
nix_image=docker.io/nixos/nix:2.36.0@sha256:746280551ddc1c72177d1a597c05eacac86dfaa18d5d649bf86411278bcd5470
nix_volume=haskoin-nix
# Options of Nix given to the installer (--nix-option NAME VALUE), one
# "NAME = VALUE" line each, after the builder's own.
nix_options=""
# Whether the build takes what the binary cache of containers/pod/nix-cache
# holds (install --no-cache: no).
use_cache=true
# Whether Nix runs on the machine, with its own store, rather than in the
# container above (install --host-nix; docs/nixos.md, "The installer with
# the machine's Nix").
host_nix=false

# The layout of a pod: which of its three programs run in it
# (docs/installing.md, "The three layouts of a pod"; docs/containers.md,
# "The layouts").
#
#   full    the node, Valkey and the store (the default)
#   redis   the node and the store; Valkey or Redis runs elsewhere
#   store   the store alone; the node and Valkey or Redis run elsewhere
#
# Empty: the layout installed, or full for a new pod (read_layout). The
# layout is kept in drop-ins of the installer, layout.conf, beside the
# units (write_layout): what a part left out keeps from starting, and what
# the store is given in its place. The addresses with their passwords are
# in the store's secrets.env there, which only the owner of the units may
# read: never in a unit, nor on a command line.
layout=""
# What install's options give for the parts that run elsewhere: the URL of
# Redis (redis_url) and a file of its password (redis_auth); the URL of the
# node's JSON-RPC (node_rpc) and a file of its USER:PASSWORD
# (node_rpc_auth); the node's blocks folder on this machine (node_blocks),
# mounted read-only in the store's container at blocks_inside.
redis_url=""
redis_auth=""
node_rpc=""
node_rpc_auth=""
node_blocks=""
blocks_inside=/home/haskoin/node-blocks
# Whether write_layout writes the store's secrets.env from these options
# (true), or keeps the one installed.
new_secrets=false

die() {
  echo "$prog: $*" >&2
  exit 1
}

# The networks of the table, in order.
all_networks() {
  awk '!/^#/ && NF { print $1 }' "$pod_dir/networks"
}

# The row of a network: sets chain, flag, peers, rpc, rpc_inside, api and
# public, or fails for a network that the table does not have.
read_network() {
  local row
  row=$(awk -v n="$1" '!/^#/ && $1 == n' "$pod_dir/networks")
  [ -n "$row" ] || die "no network $1: choose among $(all_networks | tr '\n' ' ')"
  read -r _ chain flag peers rpc rpc_inside api public <<< "$row"
}

# The ids of the system user, in uid and gid.
system_ids() {
  if getent passwd "$system_user" > /dev/null; then
    uid=$(id -u "$system_user")
    gid=$(id -g "$system_user")
  else
    # only for --units, before any install: the ids of an example
    echo "$prog: no user $system_user yet: its drop-in names the ids of an example (999)" >&2
    uid=999
    gid=999
  fi
}

# Makes the system user if it is not there: a system account of its own
# group, no home, no login. Refuses a user of that name that the installer
# did not make.
make_system_user() {
  if getent passwd "$system_user" > /dev/null; then
    [ "$(getent passwd "$system_user" | cut -d : -f 5)" = "$system_comment" ] \
      || die "a user $system_user exists that this installer did not make: it is left alone"
    return 0
  fi
  echo "Making the system user $system_user, as whom the pods' programs run"
  useradd --system --user-group --no-create-home --home-dir / --shell /usr/sbin/nologin \
    --comment "$system_comment" "$system_user"
}

# What is left on the machine of the layout before 3.0.0 (old_home), a
# line each: its system units, lingering, its units and its volumes.
# Empty when there is none.
old_layout() {
  local d f
  for d in $old_wrapper_dirs; do
    for f in "$d"/haskoin-*.service; do
      if [ -f "$f" ] && [ "$(head -n 1 "$f")" = "$marker" ] && grep -q 'systemctl --user' "$f"; then
        echo "the system unit $f"
      fi
    done
  done
  if [ -e "/var/lib/systemd/linger/$system_user" ]; then
    echo "lingering of $system_user"
  fi
  for f in "$old_home"/.config/containers/systemd/haskoin-*.pod; do
    [ -f "$f" ] && echo "the pod $f"
  done
  for f in "$old_home"/.local/share/containers/storage/volumes/haskoin-*; do
    [ -d "$f" ] && echo "the volume $(basename "$f") in $old_home"
  done
  return 0
}

# Stops with what to do if the layout before 3.0.0 is on the machine.
refuse_old_layout() {
  local left
  left=$(old_layout)
  [ -z "$left" ] && return 0
  echo "$prog: this machine has pods of the layout before 3.0.0, in the rootless Podman of" >&2
  echo "the user $system_user:" >&2
  # shellcheck disable=SC2001 # one line a thing
  echo "$left" | sed 's/^/  /' >&2
  echo "Remove them first, with containers/pod/uninstall --system NETWORK... of this release or of" >&2
  echo "the old one (/usr/lib/haskoin-store-pod/uninstall for a pod package), which keeps their data," >&2
  echo "or with --data, which deletes it: docs/containers.md, \"The layout before 3.0.0\". Nothing was" >&2
  echo "changed." >&2
  exit 1
}

# What is on the machine of Store 2, a line each: a haskoin-store program
# whose --version is 2.x, found on the PATH, in the usual folders, and as
# the program of a running haskoin-store. Store 2 had no standard install,
# so the program is the one reliable sign: a pod of this release runs its
# store inside a container, and a Store 3 program (Nix's) answers 3.x. Empty
# when there is none. HASKOIN_STORE2_DIRS names more folders (for tests).
# The same function is in containers/pod/setup, which runs from `curl | bash`
# before a checkout exists and so cannot read this file: change both.
store2_found() {
  local f v pid seen=""
  local -a candidates=()
  f=$(command -v haskoin-store 2> /dev/null) && candidates+=("$f")
  for f in /usr/local/bin /usr/bin /usr/local/sbin /opt/haskoin-store/bin "$HOME/.local/bin" \
    "$HOME/.cabal/bin" ${HASKOIN_STORE2_DIRS:-}; do
    candidates+=("$f/haskoin-store")
  done
  if command -v pgrep > /dev/null; then
    for pid in $(pgrep -x haskoin-store 2> /dev/null || true); do
      f=$(readlink "/proc/$pid/exe" 2> /dev/null) && candidates+=("$f")
    done
  fi
  for f in "${candidates[@]}"; do
    [ -x "$f" ] && [ -f "$f" ] || continue
    f=$(readlink -f "$f")
    case " $seen " in *" $f "*) continue ;; esac
    seen="$seen $f"
    v=$(timeout 10 "$f" --version 2> /dev/null | sed -n 's/^haskoin-store version //p' | head -n 1) || true
    case $v in
      2.*) echo "$f (version $v)" ;;
    esac
  done
  return 0
}

# Stops, whatever else was asked (--yes and --dry-run too), if Store 2 is
# on the machine: it is never replaced in place by Store 3. Also in
# containers/pod/setup, for the same reason as store2_found.
refuse_store2() {
  local left
  left=$(store2_found)
  [ -z "$left" ] && return 0
  echo "$prog: Store 2 is on this machine:" >&2
  # shellcheck disable=SC2001 # one line a thing
  echo "$left" | sed 's/^/  /' >&2
  echo "Store 3 does not replace Store 2 in place, and nothing converts its database. Stop and remove" >&2
  echo "Store 2 by hand (its service, its program and its data), then run this again. Nothing was changed." >&2
  exit 1
}

# The text of one unit for a network: its template with the network's
# values in place of the @NAMES@, after the line that marks it as written
# by this script. The lines that start with @user@ are kept, without the
# tag, in a user install, those that start with @system@ in a system
# install; those with @boot@ unless no_boot=true (install --no-boot);
# those with @replace@ only with --replace-old-database.
render() {
  local template=$1 net=$2 title node public_at boot_tag replace_tag mode_tags target
  if [ "$replace_db" = true ]; then
    replace_tag="s|^@replace@||"
  else
    replace_tag="/^@replace@/d"
  fi
  read_network "$net"
  case $chain in
    btc) title=Bitcoin; node="Bitcoin Core" ;;
    bch) title="Bitcoin Cash"; node="Bitcoin Cash Node" ;;
    *) die "no node for the chain $chain" ;;
  esac
  if [ "$flag" != - ]; then
    title+=" ${flag#-}"
  fi
  # the address of the peers' port and of the store's: every interface, or
  # this machine alone
  case $public in
    yes) public_at="" ;;
    no) public_at="127.0.0.1:" ;;
    *) die "the column public of $net is $public: yes or no" ;;
  esac
  if [ "$system" = true ]; then
    mode_tags=(-e "/^@user@/d" -e "s|^@system@||")
    target=multi-user.target
  else
    mode_tags=(-e "/^@system@/d" -e "s|^@user@||")
    target=default.target
  fi
  if [ "${no_boot:-false}" = true ]; then
    boot_tag="/^@boot@/d"
  else
    boot_tag="s|^@boot@||"
  fi
  echo "$marker"
  echo "# A new install writes this file again: change it with a drop-in."
  sed "${mode_tags[@]}" \
    -e "$boot_tag" \
    -e "$replace_tag" \
    -e "s|@TARGET@|$target|g" \
    -e "s|@SUBNET@|$network_subnet|g" \
    -e "s|@GATEWAY@|$network_gateway|g" \
    -e "s|@NAME@|haskoin-$net|g" \
    -e "s|@TITLE@|$title|g" \
    -e "s|@NODE@|$node|g" \
    -e "s|@IMAGE@|$(image_of "$net"):latest|g" \
    -e "s|@PUBLIC@|$public_at|g" \
    -e "s|@PEERS@|$peers|g" \
    -e "s|@RPC@|$rpc|g" \
    -e "s|@RPC_INSIDE@|$rpc_inside|g" \
    -e "s|@API@|$api|g" \
    "$template"
}

# Writes the units of the networks into a folder, and fails if a unit
# keeps a @NAME@ that render does not fill in. A system install's folder
# gets the units of the network that the pods share, haskoin-store.network,
# too.
write_units() {
  local dir=$1 net template
  shift
  mkdir -p "$dir"
  for net in "$@"; do
    for template in "$pod_dir"/units/NAME*; do
      render_to "$template" "$net" "$dir/$(basename "${template/NAME/haskoin-$net}")" || return 1
    done
  done
  # the network that the pods of a system install share, once
  if [ "$system" = true ]; then
    render_to "$pod_dir/units/$network_unit" "$1" "$dir/$network_unit" || return 1
  fi
}

# Writes, for --system, the drop-in that gives the three containers of a
# network ($2) the ids of the system user (uid and gid, system_ids) into a
# folder of units ($1): haskoin-NETWORK-.container.d/user.conf, which
# Quadlet reads for every unit haskoin-NETWORK-*.container
# (podman-systemd.unit(5): a drop-in folder named after the part of a name
# before a dash). User= and Group= of [Container] are the user inside the
# container, which without a user namespace is the same id on the machine.
# A drop-in, not lines of the units, because the ids differ between
# machines, and the units of a pod package are the same on every machine.
write_user() {
  local dir=$1/haskoin-$2-.container.d
  mkdir -p "$dir"
  {
    echo "$marker"
    echo "# The system user $system_user, as whom the programs of the containers run. Each"
    echo "# install writes this file again, with the ids of this machine."
    echo "[Container]"
    echo "User=$uid"
    echo "Group=$gid"
  } > "$dir/user.conf"
}

# Checks the options of the layout that install was given, and sets layout
# from them; with none, layout stays empty (read_layout). Reads nothing of
# the files of passwords yet but that they are there (secrets).
check_layout_options() {
  local given=$1
  if [ "$given" = full ]; then
    [ -z "$redis_url$redis_auth$node_rpc$node_rpc_auth$node_blocks" ] \
      || die "--full takes no --redis, --node-rpc nor --node-blocks"
    layout=full
    return
  fi
  [ -n "$redis_url$redis_auth$node_rpc$node_rpc_auth$node_blocks" ] || return 0
  [ -n "$redis_url" ] || die "a pod without its Valkey needs the URL of a Redis: --redis URL"
  case $redis_url in
    redis://* | rediss://*) ;;
    *) die "--redis takes a URL redis://HOST:PORT (or rediss:// for TLS), reached from inside the pod" ;;
  esac
  case $redis_url in
    *@*) die "--redis takes the URL without a password: put the password in a file, --redis-auth FILE" ;;
  esac
  if [ -n "$redis_auth" ]; then
    [ -r "$redis_auth" ] || die "--redis-auth: cannot read $redis_auth"
  fi
  if [ -z "$node_rpc$node_rpc_auth$node_blocks" ]; then
    layout=redis
    return
  fi
  [ -n "$node_rpc" ] && [ -n "$node_rpc_auth" ] && [ -n "$node_blocks" ] \
    || die "the store alone needs the node's --node-rpc URL, --node-rpc-auth FILE and --node-blocks DIR"
  case $node_rpc in
    http://*@*) die "--node-rpc takes the URL without its user and password: put them in --node-rpc-auth FILE" ;;
    http://?*:[0-9]* | http://?*:[0-9]*/) ;;
    *) die "--node-rpc takes a URL http://HOST:PORT/ of the node's JSON-RPC, reached from inside the pod" ;;
  esac
  [ -r "$node_rpc_auth" ] || die "--node-rpc-auth: cannot read $node_rpc_auth"
  case $node_blocks in
    /*) ;;
    *) die "--node-blocks takes the absolute path of the node's blocks folder on this machine" ;;
  esac
  case $node_blocks in
    *:* | *,* | *[[:space:]]*) die "--node-blocks: Podman cannot mount a path with a colon, a comma or a space" ;;
  esac
  layout=store
}

# The one line of a file of passwords, or a failure that names the option.
read_secret() {
  local file=$1 option=$2 line
  [ "$(wc -l < "$file")" -le 1 ] || die "$option: $file holds more than one line"
  IFS= read -r line < "$file" || [ -n "$line" ] || die "$option: $file is empty"
  [ -n "$line" ] || die "$option: $file is empty"
  printf '%s' "$line"
}

# Text with percent escapes for all but the characters that a URL leaves
# as they are: a user and a password of the node or of Redis, which the
# store reads with its escapes (Haskoin.Store.Node.Rpc.parseRpcUrl,
# Haskoin.Store.Startup.redisConnectInfo). Also in nix/services, which runs
# without this file: change both.
percent_escaped() {
  local LC_ALL=C s=$1 i c out=""
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case $c in
      [A-Za-z0-9._~-]) out+=$c ;;
      *) out+=$(printf '%%%02X' "'$c") ;;
    esac
  done
  printf '%s' "$out"
}

# The text of secrets.env, the store's REDIS_URL and NODE_RPC with their
# passwords, from the options of the layout. Podman reads it (EnvironmentFile=
# of the store's drop-in) as the store starts, and so does nobody else.
secrets() {
  local auth user pass url rest
  echo "$marker"
  echo "# The addresses of what the pod's store reaches elsewhere, with their passwords: only the"
  echo "# owner may read this file. A new install with --redis or --node-rpc writes it again."
  url=$redis_url
  if [ -n "$redis_auth" ]; then
    auth=$(read_secret "$redis_auth" --redis-auth)
    # PASSWORD, or USER:PASSWORD (:PASSWORD for a password with a colon),
    # each percent-escaped in the URL, which the store decodes
    # (Haskoin.Store.Startup.redisConnectInfo)
    [[ $auth == *:* ]] || auth=:$auth
    user=${auth%%:*}
    pass=${auth#*:}
    [ -n "$pass" ] || die "--redis-auth: the file holds no password"
    rest=${redis_url#*://}
    url=${redis_url%%://*}://$(percent_escaped "$user"):$(percent_escaped "$pass")@$rest
  fi
  echo "REDIS_URL=$url"
  if [ "$layout" = store ]; then
    auth=$(read_secret "$node_rpc_auth" --node-rpc-auth)
    [[ $auth == ?*:?* ]] || die "--node-rpc-auth: the file holds USER:PASSWORD of the node's RPC"
    user=${auth%%:*}
    pass=${auth#*:}
    rest=${node_rpc#http://}
    echo "NODE_RPC=http://$(percent_escaped "$user"):$(percent_escaped "$pass")@${rest%/}/"
  fi
}

# The layout of a network's pod in a folder of units ($1), from the
# installer's drop-ins there: sets installed_layout (full when there are
# none) and installed_blocks (the node's blocks folder of the store alone).
read_layout() {
  local dir=$1 net=$2 f=$1/haskoin-$2-store.container.d/layout.conf
  installed_layout=full
  installed_blocks=""
  if [ -f "$dir/haskoin-$net-node.container.d/layout.conf" ]; then
    installed_layout=store
    installed_blocks=$(sed -n "s|^Volume=\(.*\):$blocks_inside:ro\$|\1|p" "$f" 2> /dev/null || true)
  elif [ -f "$dir/haskoin-$net-valkey.container.d/layout.conf" ]; then
    installed_layout=redis
  fi
}

# A drop-in that leaves a part of the pod out. Its unit stays, and Quadlet
# writes its service, but systemd skips it as it skips any unit whose
# condition fails (the root folder always exists): a unit that wants or
# requires it starts all the same, ordered as before (systemd.unit(5),
# "Conditions and Asserts"). So the units of every layout are the same, and
# a pod package's serve all three.
left_out() {
  echo "$marker"
  echo "# The layout of the pod: $1. This part never starts."
  echo "[Unit]"
  echo "ConditionPathExists=!/"
}

# Writes into a folder of units ($1) the drop-ins of the layout of a
# network's pod ($2): layout and, for the store alone, node_blocks. $3 is
# the folder where the units are installed, which the store's drop-in
# names for its secrets.env: written from the options if they were given,
# taken from there otherwise. The full layout has no drop-in: the units
# alone.
write_layout() {
  local dir=$1 net=$2 home=$3 what text
  case $layout in
    full) return 0 ;;
    redis) what="Valkey or Redis runs elsewhere" ;;
    store) what="the node, and Valkey or Redis, run elsewhere" ;;
  esac
  read_network "$net"
  local store=$dir/haskoin-$net-store.container.d
  mkdir -p "$store"
  if [ "$new_secrets" = true ]; then
    text=$(secrets) || exit 1
    (umask 077 && printf '%s\n' "$text" > "$store/secrets.env")
  elif [ -f "$home/haskoin-$net-store.container.d/secrets.env" ]; then
    [ "$store/secrets.env" -ef "$home/haskoin-$net-store.container.d/secrets.env" ] \
      || (umask 077 && cp "$home/haskoin-$net-store.container.d/secrets.env" "$store/secrets.env")
  else
    die "haskoin-$net: the addresses of its layout ($layout) are lost: give them again (--redis ...)"
  fi
  mkdir -p "$dir/haskoin-$net-valkey.container.d"
  left_out "$what" > "$dir/haskoin-$net-valkey.container.d/layout.conf"
  {
    echo "$marker"
    echo "# The layout of the pod: $what."
    echo "[Container]"
    echo "# REDIS_URL, and NODE_RPC for the store alone, with their passwords"
    echo "EnvironmentFile=$home/haskoin-$net-store.container.d/secrets.env"
    if [ "$layout" = store ]; then
      local u=""
      [ "$system" = false ] || u=:U
      echo "# Not the node's volume: the blocks folder of the node elsewhere, read only, as"
      echo "# NFS shares it (docs/fleet.md, \"Several stores sharing one node\")"
      echo "Volume="
      echo "Volume=haskoin-$net-store.volume:/home/haskoin/.haskoin-store$u"
      echo "Volume=$node_blocks:$blocks_inside:ro"
      echo "Environment=NODE_BLOCKS=$blocks_inside"
    fi
  } > "$store/layout.conf"
  [ "$layout" = store ] || return 0
  mkdir -p "$dir/haskoin-$net-node.container.d" "$dir/haskoin-$net-node.volume.d" "$dir/haskoin-$net.pod.d"
  left_out "$what" > "$dir/haskoin-$net-node.container.d/layout.conf"
  left_out "$what" > "$dir/haskoin-$net-node.volume.d/layout.conf"
  local public_at=""
  [ "$public" = yes ] || public_at=127.0.0.1:
  {
    echo "$marker"
    echo "# The layout of the pod: $what. It publishes the store's port alone."
    echo "[Pod]"
    echo "PublishPort="
    echo "PublishPort=$public_at$api:3000"
  } > "$dir/haskoin-$net.pod.d/layout.conf"
}

# The files of the layout of a network ($2) in a folder of units ($1), one
# a line, relative to it: the installer's layout.conf and secrets.env.
layout_files() {
  local f
  for f in "$1/haskoin-$2".*.d/layout.conf "$1/haskoin-$2"-*.d/layout.conf \
    "$1/haskoin-$2"-*.d/secrets.env; do
    [ -f "$f" ] && [ "$(head -n 1 "$f")" = "$marker" ] && echo "${f#"$1"/}"
  done
  return 0
}

# Whether the layout of a network ($3) staged in a folder ($1) is the one
# installed in another ($2).
same_layout() {
  local f
  [ "$(layout_files "$1" "$3")" = "$(layout_files "$2" "$3")" ] || return 1
  for f in $(layout_files "$1" "$3"); do
    cmp -s "$1/$f" "$2/$f" || return 1
  done
}

# Puts the layout of a network ($3) staged in a folder ($1) in place of
# the one installed in another ($2), the files of the old one removed
# with their folders if nothing else is left in them.
install_layout() {
  local f
  for f in $(layout_files "$2" "$3"); do
    rm -f "${2:?}/$f"
    rmdir "$2/$(dirname "$f")" 2> /dev/null || true
  done
  for f in $(layout_files "$1" "$3"); do
    mkdir -p "$2/$(dirname "$f")"
    cp -p "$1/$f" "$2/$f"
  done
}

# Sets the layout of a network ($2) whose units are in a folder ($1): the
# one given, or the one installed there. node_blocks too, for the store
# alone kept as installed.
resolve_layout() {
  local given=$layout
  read_layout "$1" "$2"
  if [ -z "$given" ]; then
    layout=$installed_layout
    [ "$layout" != store ] || node_blocks=$installed_blocks
    [ "$layout" != store ] || [ -n "$node_blocks" ] \
      || die "haskoin-$2: the store's drop-in names no blocks folder of the node: give the layout again"
  fi
}

# The layout in words, for a person. containers/pod/setup has its own, which
# also names the addresses of Valkey and of the node.
describe_layout() {
  case $1 in
    full) echo "the node, Valkey and the store" ;;
    redis) echo "the node and the store; Valkey or Redis elsewhere" ;;
    store) echo "the store alone; the node and Valkey or Redis elsewhere" ;;
  esac
}

render_to() {
  render "$1" "$2" > "$3"
  if grep -q '@[A-Z_0-9]*@' "$3"; then
    echo "$prog: $3 keeps a value that render does not fill in" >&2
    return 1
  fi
}

# Sets what differs between the targets: unit_dir, where Quadlet reads the
# units; systemctl and pm, the commands of the systemd and the Podman of
# the pods; pod_service, the name of a pod's service, after haskoin-NET;
# and state, the folder where the installer notes what it made for its
# builds (the file made: the image of Nix and its volume, if they were not
# there), which the uninstaller removes with the last pod. $1 is true for
# --system.
#
# For --system, the image is built as the user who ran sudo, in that
# user's rootless Podman (builder_pm), as a user install builds it, and
# only loaded into the Podman of root: Nix's build sandbox needs options
# of Podman (sandbox_options) that give nothing beyond a user's rights in
# a rootless container, and would give much of root's in root's.
set_mode() {
  system=$1
  if [ "$system" = true ]; then
    [ "$(id -u)" -eq 0 ] || die "--system runs as root: run it with sudo"
    systemctl=(systemctl)
    pm=(podman)
    unit_dir=$system_unit_dir
    pod_service=""
    state=/var/lib/haskoin-pod
  else
    [ "$(id -u)" -ne 0 ] || die "as root, give --system"
    systemctl=(systemctl --user)
    pm=(podman)
    unit_dir=$HOME/.config/containers/systemd
    pod_service=-pod
    state=$HOME/.local/share/haskoin-pod
  fi
  builder_pm=("${pm[@]}")
}

# For --system, the user who builds the image (set_mode): the one who ran
# sudo, in builder_user, with builder_pm the command of that user's
# rootless Podman. Fails for root itself, with what to do.
set_builder() {
  [ "$system" = true ] || return 0
  builder_user=${SUDO_USER:-}
  if [ -z "$builder_user" ] || [ "$builder_user" = root ]; then
    die "--system builds the image in the rootless Podman of the user who runs sudo, and root ran" \
      "it: run it with sudo from an account with sub-ids, or give --host-nix (docs/pod.md, \"For the whole machine\")"
  fi
  builder_pm=(as_builder podman)
}

# Runs a command as the user who ran sudo, with that user's runtime folder
# if it has one, its home, and / as the working folder.
as_builder() {
  local id home
  id=$(id -u "$builder_user")
  home=$(getent passwd "$builder_user" | cut -d : -f 6)
  if [ -d "/run/user/$id" ]; then
    runuser -u "$builder_user" -- env XDG_RUNTIME_DIR="/run/user/$id" HOME="$home" sh -c 'cd / && exec "$@"' sh "$@"
  else
    runuser -u "$builder_user" -- env -u XDG_RUNTIME_DIR HOME="$home" sh -c 'cd / && exec "$@"' sh "$@"
  fi
}

# The networks whose pods are installed in this mode: those whose .pod
# unit the installer wrote.
installed_networks() {
  local f name
  [ -d "$unit_dir" ] || return 0
  for f in "$unit_dir"/haskoin-*.pod; do
    [ -f "$f" ] || continue
    [ "$(head -n 1 "$f")" = "$marker" ] || continue
    name=$(basename "$f" .pod)
    echo "${name#haskoin-}"
  done
}

# The networks of every pod of the machine, the installer's and the pod
# packages': what the firewall's rules are for.
system_networks() {
  {
    unit_dir=$system_unit_dir installed_networks
    unit_dir=$package_unit_dir installed_networks
  } | sort -u
}

# The rules that ufw needs for the pods of the networks given (--system),
# one a line, "COMMENT|RULE", the rule as ufw's command takes it after
# "ufw". A pod sits on the bridge haskoin-store, and ufw drops what is
# forwarded unless a rule allows it (docs/containers.md, "The firewall of
# a system install"):
#   - everything that comes in from the bridge: the pods' own traffic out;
#   - a published port reaches its pod as forwarded traffic out on the
#     bridge, to the port inside the pod, after netavark has changed the
#     address: the peers' port of each network that publishes on every
#     interface, and the store's port inside the pod, 3000, which all
#     the networks have, so that its rule is one for all of them. Ports
#     published on 127.0.0.1 alone (regtest, the node's RPC) are not
#     forwarded and need none.
# The rules are written as "ufw show added" prints them (ufw 0.36: "to any
# port P proto tcp"), so that what is there is told from what is wanted.
ufw_wanted() {
  local net any_pod=false any_public=false
  for net in "$@"; do
    any_pod=true
    read_network "$net"
    [ "$public" = yes ] || continue
    any_public=true
    # the store alone has no node, so no peers (its drop-ins are in /etc,
    # a package's too)
    read_layout "$system_unit_dir" "$net"
    [ "$installed_layout" = store ] && continue
    echo "$ufw_comment-$net|route allow out on $network_name to any port $peers proto tcp"
  done
  [ "$any_pod" = false ] || echo "$ufw_comment|route allow in on $network_name"
  [ "$any_public" = false ] || echo "$ufw_comment-api|route allow out on $network_name to any port 3000 proto tcp"
}

# Makes the rules of ufw those of the pods of the networks given: the
# rules that this installer added and that no pod needs go (whether ufw is
# on or not, it is how they are removed), and, if ufw is on, the missing
# ones are added, each with its comment (ufw_comment). Idempotent. Nothing
# for a user install, nor without ufw; a firewall that is off, or turned on
# later, gets no rule (docs/containers.md says which to add by hand).
ufw_sync() {
  [ "$system" = true ] && command -v ufw > /dev/null || return 0
  local wanted present line comment rule added=()
  wanted=$(ufw_wanted "$@")
  present=$(LC_ALL=C ufw show added 2> /dev/null \
    | sed -n "s/^ufw \(.*\) comment '\(${ufw_comment}[-a-z0-9]*\)'\$/\2|\1/p")
  while IFS='|' read -r comment rule; do
    [ -n "$comment" ] || continue
    if ! grep -qxF "$comment|$rule" <<< "$wanted"; then
      echo "Removing the ufw rule \"$rule\" ($comment)"
      # ufw's own syntax for a forwarding rule: "ufw route delete allow ..."
      # shellcheck disable=SC2086 # the rule is words of ufw's command
      ufw --force route delete ${rule#route } > /dev/null < /dev/null || echo "  ufw could not delete it: remove it by hand (ufw status numbered)" >&2
    fi
  done <<< "$present"
  LC_ALL=C ufw status 2> /dev/null | grep -q '^Status: active' || return 0
  while IFS='|' read -r comment rule; do
    [ -n "$comment" ] || continue
    if ! grep -qxF "$comment|$rule" <<< "$present"; then
      # shellcheck disable=SC2086
      ufw $rule comment "$comment" > /dev/null < /dev/null
      added+=("$rule")
    fi
  done <<< "$wanted"
  if [ ${#added[@]} -gt 0 ]; then
    line=$(printf '"%s", ' "${added[@]}")
    echo "ufw is on: added the rules ${line%, } for the pods, commented $ufw_comment (docs/containers.md, \"The firewall of a system install\")"
  fi
}

# Removes the network of the pods, haskoin-store.network, when no pod is
# left (--system): its service, the Podman network and the bridge with it,
# and the unit of the installer's (a pod package's belongs to its package).
remove_network() {
  [ "$system" = true ] || return 0
  "${systemctl[@]}" stop "haskoin-store-network.service" 2> /dev/null || true
  if "${pm[@]}" network exists "$network_name"; then
    echo "  removing the Podman network $network_name"
    "${pm[@]}" network rm "$network_name" > /dev/null || echo "  $network_name is still used: it stays"
  fi
  local f=$system_unit_dir/$network_unit
  if [ -f "$f" ] && [ "$(head -n 1 "$f")" = "$marker" ]; then
    rm "$f"
  fi
  "${systemctl[@]}" daemon-reload
  "${systemctl[@]}" reset-failed "haskoin-store-network.service" 2> /dev/null || true
}

# Copies the source of a checkout ($1) into a new folder ($2), which the
# builder mounts: the files that git tracks, as they are in the working
# tree (so what Nix would take of the checkout itself), or, with no git,
# every file but the work folders of builds. For --system the copy is one
# that its user can read.
copy_source() {
  local f
  mkdir -p "$2"
  # (root, for --system, reads a checkout that is not its own: git would
  # refuse it as of dubious ownership)
  if git -c safe.directory='*' -C "$1" rev-parse --is-inside-work-tree > /dev/null 2>&1; then
    # a file deleted from the working tree is still listed until the
    # change is committed: left out, as Nix leaves it out
    (cd "$1" && git -c safe.directory='*' ls-files -z --cached | while IFS= read -r -d '' f; do
      if [ -e "$f" ]; then printf '%s\0' "$f"; fi
    done | tar -c --null -T -) | tar -x -C "$2"
  else
    (cd "$1" && tar -c --exclude=./.stack-work --exclude='./.stack-work-*' --exclude=./dist-newstyle .) \
      | tar -x -C "$2"
  fi
}

# The images of the pods that scripts/publish-images published on ghcr.io
# (containers/pod/images), which the installer pulls rather than builds:
# fills the array published with the reference, by digest, of the image of
# each network named after the release ($1), in their order. Fails, and
# says why on the standard error, unless every one is published: only for
# x86_64, only for the release of these files, and in a git checkout only
# while nothing that git tracks changed since the commit that the images
# were built from, but the table itself.
published_images() {
  local version=$1 table=$pod_dir/images repo commit net ref
  local g=(git -c safe.directory='*' -C "$(cd "$pod_dir/../.." && pwd)")
  shift
  published=()
  if [ "$(uname -m)" != x86_64 ]; then
    echo "No image is published for $(uname -m): building them from source." >&2
    return 1
  fi
  if [ ! -f "$table" ]; then
    echo "No image is published for these files: building them from source." >&2
    return 1
  fi
  repo=$(cd "$pod_dir/../.." && pwd)
  if [ -e "$repo/.git" ]; then
    commit=$(awk '$1 == "commit" { print $2 }' "$table")
    if ! command -v git > /dev/null || [ -z "$commit" ] \
      || ! "${g[@]}" cat-file -e "$commit^{commit}" 2> /dev/null \
      || [ -n "$("${g[@]}" status --porcelain --untracked-files=no)" ] \
      || ! "${g[@]}" diff --quiet "$commit" HEAD -- . ':(exclude)containers/pod/images'; then
      echo "This checkout is not the commit of the published images: building them from source." >&2
      return 1
    fi
  fi
  for net in "$@"; do
    ref=$(awk -v n="$net" -v v="$version" '$1 == n && $2 == v { print $3 }' "$table")
    if [ -z "$ref" ]; then
      echo "No image of haskoin-$net is published for release $version: building them from source." >&2
      return 1
    fi
    published+=("$ref")
  done
}

# Runs a command in the container of Nix, with the volume of its store:
# the options of Podman first, then -- and the command.
in_nix() {
  local opts=()
  while [ "$1" != -- ]; do
    opts+=("$1")
    shift
  done
  shift
  "${builder_pm[@]}" run --rm --volume "$nix_volume:/nix" "${opts[@]}" "$nix_image" "$@"
}

# The address and the public key of the binary cache, from its file
# (containers/pod/nix-cache): sets cache_url and cache_key.
read_cache() {
  cache_url=$(awk '!/^#/ && $1 == "url" { print $2 }' "$pod_dir/nix-cache")
  cache_key=$(awk '!/^#/ && $1 == "key" { print $2 }' "$pod_dir/nix-cache")
  if [ -z "$cache_url" ] || [ -z "$cache_key" ]; then
    die "$pod_dir/nix-cache names no url and key"
  fi
}

# The settings of Nix in the builder (its nix.conf), a "NAME = VALUE" line
# each: the builder's own, then the binary cache unless --no-cache, then
# those of --nix-option, which come last and so win. A setting that holds
# one value takes the last line; a list named with extra- grows, and named
# without it is replaced: --nix-option substituters URL drops the cache.
#
# Two builds at once, each with every processor: Haskell packages build
# one after another more than side by side, and two GHCs of up to 3 GB
# each fit in the memory of most machines.
#
# A cache that does not answer, or lacks a package, never stops the build:
# Nix then builds that package from source. What each setting does was
# checked against the Nix of the builder image (docs/containers.md, "The
# binary cache"):
#
#   fallback = true      a package that the cache lists but fails to give
#                        (an error of the server, a broken archive) is
#                        built; without it, the build stops there. A cache
#                        that does not answer, or answers that it lacks the
#                        package, needs nothing: Nix builds it anyway.
#   always-allow-substitutes = true
#                        takes from a cache even a package whose recipe
#                        asks to be built where it is used: the .nix files
#                        that cabal2nix writes as Nix reads the flake are
#                        such, and building them downloads cabal2nix and
#                        GHC, most of a first install from the cache
#   connect-timeout = 15 the most that a connection may take to open, the
#                        default, named so that a newer builder keeps it: a
#                        cache whose address leads nowhere costs one wait of
#                        15 s, after which Nix leaves it out for a minute.
nix_config() {
  echo "experimental-features = nix-command flakes"
  echo "sandbox = true"
  echo "sandbox-fallback = false"
  echo "max-jobs = 2"
  echo "cores = 0"
  echo "fallback = true"
  echo "always-allow-substitutes = true"
  echo "connect-timeout = 15"
  if [ "$use_cache" = true ]; then
    read_cache
    echo "extra-substituters = $cache_url"
    echo "extra-trusted-public-keys = $cache_key"
  fi
  printf '%s' "$nix_options"
}

# The four security options that let Nix's build sandbox work in a
# rootless container: it makes user, mount and PID namespaces and remounts
# /proc, which the default seccomp profile, the masked paths of /proc and
# the missing CAP_SYS_ADMIN all refuse (each alone, or any three, is not
# enough). In a rootless container they give nothing beyond the rights of
# the user who builds, which is why a system install builds as the user
# who ran sudo, never in the Podman of root (set_builder). label=disable
# lets the container read the source and write the volume whatever their
# SELinux labels.
sandbox_options=(
  --security-opt seccomp=unconfined
  --security-opt label=disable
  --security-opt systempaths=unconfined
  --cap-add SYS_ADMIN
)

# Builds the image of each network named with Nix, from a copy of the
# source of a release ($1, a folder that the user who builds can read),
# in the container of Nix. Each build leaves a link to its stream in the
# volume, /nix/var/haskoin-pod/image-NETWORK, which also keeps the image's
# packages from Nix's garbage collector. Nix's own progress shows as it
# builds: a bar in a terminal, a line a package otherwise. The settings
# of Nix are those of nix_config, and the container has the options of
# sandbox_options.
nix_build() {
  local source=$1 net config script installables=() tty=()
  shift
  if [ "$host_nix" = true ]; then
    host_nix_build "$source" "$@"
    return
  fi
  for net in "$@"; do
    installables+=("path:/src#pod-$net")
  done
  config=$(nix_config) || return 1
  if [ -t 0 ] && [ -t 1 ]; then
    tty=(--tty)
  fi
  # one link a network, named after it, after a build of all at once (a
  # script of the container's shell, whose variables it expands itself)
  # shellcheck disable=SC2016
  script='set -e
mkdir -p /nix/var/haskoin-pod
nix build --no-write-lock-file --out-link /nix/var/haskoin-pod/build "$@"
i=0
for net in $NETWORKS; do
  link=/nix/var/haskoin-pod/build
  [ $i -eq 0 ] || link=$link-$i
  mv -T "$link" /nix/var/haskoin-pod/image-$net
  i=$((i + 1))
done'
  in_nix "${tty[@]}" "${sandbox_options[@]}" \
    --volume "$source:/src:ro" \
    --workdir /src \
    --env NIX_CONFIG="$config" \
    --env NETWORKS="$*" \
    -- sh -c "$script" sh "${installables[@]}"
}

# Loads the image of a network, which nix_build built, into Podman, and
# prints its name and tag: the hash that Nix gave it, which no unit names.
# The stream's list of its layers goes to the file stream.log of the
# state folder, shown if the load fails.
load_image() {
  local out stream=(in_nix --security-opt label=disable -- "/nix/var/haskoin-pod/image-$1")
  if [ "$host_nix" = true ]; then
    stream=("$state/image-$1")
  fi
  if ! out=$("${stream[@]}" 2> "$state/stream.log" | "${pm[@]}" load --quiet); then
    cat "$state/stream.log" >&2
    return 1
  fi
  rm -f "$state/stream.log"
  echo "$out" | sed -n 's/^Loaded image: //p' | tail -n 1
}

# Takes one name off an image, if it has it, and leaves its other names.
# (podman untag with the image alone would take off every name.)
drop_name() {
  local name
  for name in "$@"; do
    if "${pm[@]}" image exists "$name"; then
      "${pm[@]}" untag "$name" "$name"
    fi
  done
}

# The release of the store of the images installed in this mode, the
# newest if they differ, or nothing.
installed_release() {
  local net
  for net in $(installed_networks); do
    "${pm[@]}" image inspect --format "{{index .Labels \"$label.version\"}}" "$(image_of "$net"):latest" \
      2> /dev/null || true
  done | sort -V | tail -n 1
}

# The id of an image, or nothing if there is none.
image_id() {
  "${pm[@]}" image inspect --format '{{.Id}}' "$1" 2> /dev/null || true
}

# The machine's nix: on the PATH, else where the installers of Nix put it
# for every user (sudo's PATH often lacks it).
host_nix_command() {
  command -v nix || { [ -x /nix/var/nix/profiles/default/bin/nix ] && echo /nix/var/nix/profiles/default/bin/nix; }
}

# The settings of nix_config, for the machine's Nix. Its daemon takes from
# a user that it does not trust (anyone but root and trusted-users, by
# default) only some settings: not the binary cache, its key, the sandbox
# or always-allow-substitutes, which it would refuse each with a warning.
# Those are left out for such a user, with a word on the cache: Nix then
# compiles what the caches of the machine lack. The store paths, and so
# the images, are the same whatever the settings.
host_nix_config() {
  local nix=$1
  if "$nix" store info --json 2> /dev/null | grep -Eq '"trusted": *(true|1)'; then
    nix_config
    return
  fi
  if [ "$use_cache" = true ]; then
    read_cache
    if ! "$nix" config show substituters 2> /dev/null | grep -qF "$cache_url"; then
      echo "This machine's Nix does not let you add the binary cache $cache_url, so what" >&2
      echo "the caches that it has lack is compiled. An administrator can add it for every build of the machine:" >&2
      echo "  extra-substituters = $cache_url" >&2
      echo "  extra-trusted-public-keys = $cache_key" >&2
      echo "in /etc/nix/nix.conf, or nix.settings on NixOS (docs/nixos.md, \"The binary cache\")." >&2
    fi
  fi
  local restricted='sandbox|sandbox-fallback|always-allow-substitutes|extra-substituters|extra-trusted-public-keys'
  nix_config | grep -Ev "^($restricted) ="
}

# nix_build with the machine's Nix (install --host-nix): every image in one
# build of the flake of the copy, then a link to each in the state folder,
# image-NETWORK, which keeps its packages from Nix's garbage collector (an
# indirect root) until the uninstaller removes it. For --system it runs as
# root, whom the daemon trusts.
host_nix_build() {
  local source=$1 nix net config paths i=0 installables=()
  shift
  nix=$(host_nix_command) || die "--host-nix: no nix on this machine"
  for net in "$@"; do
    installables+=("path:$source#pod-$net")
  done
  config=$(host_nix_config "$nix") || return 1
  paths=$(NIX_CONFIG=$config "$nix" build --no-write-lock-file --no-link --print-out-paths "${installables[@]}") \
    || return 1
  for net in "$@"; do
    i=$((i + 1))
    NIX_CONFIG=$config "$nix" build --out-link "$state/image-$net" "$(sed -n "${i}p" <<< "$paths")" || return 1
  done
}

# Loads the image of a network from an archive file ($1: the stream of
# nix_build written to a file, as containers/pod/archive writes it, xz or
# not), and prints its name and tag, as load_image does. Nothing of Nix is
# needed. Podman reads the archive from its input.
load_archive() {
  local out
  out=$("${pm[@]}" load --quiet < "$1") || return 1
  echo "$out" | sed -n 's/^Loaded image: //p' | tail -n 1
}

# A label of an image ($1): org.haskoin.pod, or with $2 the one named
# org.haskoin.pod.$2; nothing if the image or the label is not there.
pod_label() {
  "${pm[@]}" image inspect --format "{{index .Labels \"$label${2:+.$2}\"}}" "$1" 2> /dev/null \
    | sed 's/^<no value>$//'
}

# Whether the store of a new image ($2) opens the database of the store of
# the image installed ($1), by their labels database.current and
# database.oldest (containers/pod/database): the database that the old one
# writes must lie between the oldest that the new one opens and the one
# that it writes. Fails, saying why, if not, or if a label is missing.
opens_database() {
  local written oldest current
  written=$(pod_label "$1" database.current)
  oldest=$(pod_label "$2" database.oldest)
  current=$(pod_label "$2" database.current)
  if [ -z "$written" ] || [ -z "$oldest" ] || [ -z "$current" ]; then
    echo "$prog: the images do not both say which databases their stores open" >&2
    return 1
  fi
  if [ "$written" -lt "$oldest" ] || [ "$written" -gt "$current" ]; then
    echo "$prog: the new store opens the databases of versions $oldest to $current, and the store" \
      "installed writes version $written" >&2
    return 1
  fi
}
