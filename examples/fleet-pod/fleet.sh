# shellcheck shell=bash disable=SC2034 # its variables are read by the scripts that source it
# What the install, uninstall and test of the toy fleet share, after
# containers/pod/common.sh: the names of what the example makes. Sourced,
# not run.

# The example runs for the user who runs it, never for the machine, with
# that user's Podman (the variables of common.sh's set_mode, which is not
# called: its state folder is the pod's).
system=false
pm=(podman)
unit_dir=${XDG_CONFIG_HOME:-$HOME/.config}/containers/systemd
state=${XDG_DATA_HOME:-$HOME/.local/share}/haskoin-fleet
# The first line of every unit that the example writes: the uninstaller
# removes only those. Not the pod's marker, so that the pod's installer
# never takes the example's pod for one of its own.
fleet_marker="# Written by examples/fleet-pod/install of haskoin-store."
# The label of the example's images, whose value is the network; not the
# pod's org.haskoin.pod, so that the pod's scripts never touch them.
fleet_label=org.haskoin.fleet

# Sets name (of the pod, and the start of every other name), image, title
# and port (nginx's on this machine's 127.0.0.1) for a network of the
# example, or fails. The ports are apart from those of the pods
# (containers/pod/networks: 3000 to 3005), so that the example runs beside
# the pod of the same network.
fleet_network() {
  case $1 in
    btctest4) port=3102; title="Bitcoin testnet4" ;;
    btcreg) port=3104; title="Bitcoin regtest" ;;
    "") die "name the network: btctest4 or btcreg" ;;
    *) die "no network $1 in the example: btctest4 or btcreg" ;;
  esac
  read_network "$1"
  name=haskoin-fleet-$1
  image=localhost/$name
}

# A unit that render (common.sh) wrote from a template of the pod, under
# the example's names and image, and its marker; net is the caller's.
# shellcheck disable=SC2154
fleet_names() {
  sed -e "1s|.*|$fleet_marker|" \
    -e "s|haskoin-$net|$name|g" \
    -e "s|^Image=.*|Image=$image:latest|"
}

# A unit of the example from its template: $1, and for a store its number
# ($2) and port ($3).
fleet_render() {
  echo "$fleet_marker"
  echo "# A new install writes this file again: change it with a drop-in."
  sed -e "s|@NAME@|$name|g" \
    -e "s|@TITLE@|$title|g" \
    -e "s|@IMAGE@|$image:latest|g" \
    -e "s|@PORT@|$port|g" \
    -e "s|@LISTEN@|${listen:-}|g" \
    -e "s|@I@|${2:-}|g" \
    -e "s|@STORE_PORT@|${3:-}|g" \
    "$1"
}

# The unit files of the example for the network, one a line.
fleet_units() {
  local f
  for f in "$unit_dir/$name".* "$unit_dir/$name"-*; do
    if [ -f "$f" ] && [ "$(head -n 1 "$f")" = "$fleet_marker" ]; then
      echo "$f"
    fi
  done
}
