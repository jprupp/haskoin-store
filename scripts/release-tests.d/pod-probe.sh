#!/usr/bin/env bash
# What the test of the pod packages (pod_package_vm.py) asks of a machine,
# run there as root: the pods of the machine, seen through the Podman of
# root, and their nodes' RPC on 127.0.0.1, with the cookie given to curl
# on its input, never on a command line.
#
#   pod-probe.sh health NET         exit 0 if the store's /health answers 200
#   pod-probe.sh mine NET COUNT     mine COUNT blocks on the node (regtest)
#   pod-probe.sh height NET         the height of the store's best block
#   pod-probe.sh image NET          the id of the image that the store runs
#   pod-probe.sh started NET        when the node's container started
#   pod-probe.sh events SINCE       Podman's events since a time (Unix seconds),
#                                   one a line: nanoseconds, type, event, name
#   pod-probe.sh volumes            the volumes of the pods, one a line
#   pod-probe.sh images             the images with the label org.haskoin.pod
#   pod-probe.sh processes          who runs the processes of the pods
#   pod-probe.sh owners             fails unless the programs run as haskoin-store
#   pod-probe.sh selinux            fails unless enforcing and with no denial
#   pod-probe.sh firewall           what netavark wrote into the firewall
#   pod-probe.sh left               what of the pods is on the machine
set -euo pipefail

user=haskoin-store
pm() { podman "$@"; }

# the ports of a network, from the table of the packages, or of the copy of
# the source beside this script for the direct way, which has no package
ports() {
  local table=/usr/lib/haskoin-store-pod/networks
  [ -f "$table" ] || table=$(dirname "$0")/haskoin-store/containers/pod/networks
  read -r rpc api < <(awk -v n="$1" '$1 == n { print $5, $7 }' "$table")
}

rpc() {
  local net=$1 body=$2 data cookie
  ports "$net"
  data=$(pm volume inspect --format '{{.Mountpoint}}' "haskoin-$net-node")
  cookie=$(cat "$data/regtest/.cookie")
  printf 'user = "%s"\n' "$cookie" | curl -sf --max-time 30 --config - --data-binary "$body" "http://127.0.0.1:$rpc/"
}

case $1 in
  health)
    ports "$2"
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$api/health")" = 200 ]
    ;;
  mine)
    # an address of nobody's on regtest
    rpc "$2" "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"generatetoaddress\",\
\"params\":[$3,\"mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn\"]}" > /dev/null
    ;;
  height)
    ports "$2"
    curl -sf --max-time 10 "http://127.0.0.1:$api/block/best?notx=true" | python3 -I -c \
      'import json, sys; print(json.load(sys.stdin)["height"])'
    ;;
  image) pm inspect --format '{{.Image}}' "haskoin-$2-store" ;;
  started) pm inspect --format '{{.State.StartedAt}}' "haskoin-$2-node" ;;
  events)
    # from the machine's journal, where Podman writes its events
    journalctl --since "@$2" -o json SYSLOG_IDENTIFIER=podman | python3 -I -c '
import json, sys
for line in sys.stdin:
    e = json.loads(line)
    if "PODMAN_EVENT" in e:
        print(int(e["__REALTIME_TIMESTAMP"]) * 1000, e.get("PODMAN_TYPE"), e["PODMAN_EVENT"], e.get("PODMAN_NAME"))
'
    ;;
  volumes) pm volume ls --quiet --filter name=haskoin- ;;
  images) pm images --quiet --filter label=org.haskoin.pod | sort -u ;;
  processes)
    # shellcheck disable=SC2009 # a listing of who runs what, not a search for one
    ps -eo user:20,pid,args | grep -E 'podman|conmon|catatonit|netavark|pasta|bitcoind|valkey|haskoin-store' \
      | grep -v -E 'grep|pod-probe' || true
    ;;
  owners)
    # the programs of the containers run as haskoin-store, and nothing of
    # Podman's rootless way runs (pasta)
    for program in bitcoind valkey-server haskoin-store; do
      owners=$(ps -eo user:20=,comm= | awk -v p="$program" '$2 == p { print $1 }' | sort -u | tr '\n' ' ')
      [ "$owners" = "$user " ] || { echo "$program runs as '$owners', not $user" >&2; exit 1; }
    done
    ! pgrep -x pasta > /dev/null || { echo "pasta runs" >&2; exit 1; }
    [ ! -e /var/lib/systemd/linger/"$user" ] || { echo "lingering is on for $user" >&2; exit 1; }
    echo "the programs run as $user; no pasta, no lingering"
    ;;
  firewall)
    # what netavark wrote: its tables, and the ports it forwards
    nft list tables 2> /dev/null || echo "no nft"
    nft list table inet netavark 2> /dev/null | grep -E 'dnat ip to|masquerade' || true
    iptables -t nat -S 2> /dev/null | grep -i -E 'netavark|DNAT' || true
    if command -v firewall-cmd > /dev/null && firewall-cmd --state > /dev/null 2>&1; then
      echo "firewalld zone trusted: $(firewall-cmd --zone=trusted --list-sources)"
    else
      echo "firewalld: not running"
    fi
    ;;
  selinux)
    # enforcing, and no denial since the boot; the labels of Podman and of
    # the processes of the pods
    [ "$(getenforce)" = Enforcing ] || { echo "SELinux is $(getenforce)" >&2; exit 1; }
    denials=$(ausearch -m avc,user_avc,selinux_err -ts boot 2> /dev/null | grep -v '^<no matches>' || true)
    if [ -n "$denials" ]; then
      echo "$denials"
      echo "SELinux denied the above" >&2
      exit 1
    fi
    echo "SELinux: enforcing, no denial since the boot"
    ls -Z /usr/bin/podman /usr/bin/conmon
    # shellcheck disable=SC2009 # a listing of who runs what, not a search for one
    ps -e -o label,user:20,comm | grep -E 'conmon|catatonit|bitcoind|valkey|haskoin' || true
    ;;
  left)
    getent passwd "$user" | sed 's/^/user: /' || true
    grep -h "^$user:" /etc/subuid /etc/subgid 2> /dev/null | sed 's/^/sub-ids: /' || true
    find /var/lib/haskoin-store /var/lib/haskoin-pod /var/lib/systemd/linger/"$user" -maxdepth 0 2> /dev/null \
      | sed 's/^/file: /' || true
    find /usr/lib/systemd/system /etc/systemd/system /usr/share/containers/systemd /etc/containers/systemd \
      -maxdepth 1 -name 'haskoin-*' 2> /dev/null | sed 's/^/unit: /' || true
    find /usr/lib/haskoin-store-pod -mindepth 1 -maxdepth 1 2> /dev/null | sed 's/^/package file: /' || true
    ;;
  *) echo "pod-probe.sh: what is $1?" >&2; exit 2 ;;
esac
