#!/bin/sh
# The entry point of the containers of haskoin-store
# (Haskoin.Store.Container, docs/containers.md).
#
#   haskoin-store-entrypoint OWNER RELAY PROGRAM [ARGUMENT...]
#
# OWNER is the Unix socket on which the store listens for this container.
# The entry point connects to it and holds the connection. When the
# connection ends, because the store closed it or because the store's
# process died and the kernel closed it, the program is sent SIGTERM and
# stops cleanly. A connection that cannot be made stops the program too:
# a container never runs without its owner.
#
# RELAY is "-", or a TCP port of the container: a JSON-RPC server on
# 127.0.0.1 that socat joins to the Unix socket rpc.sock next to OWNER,
# since neither node serves JSON-RPC on a Unix socket. RELAY can also be
# PORT:OPEN, where OPEN is a second port of the container, on all of its
# addresses, that socat joins to the same server: the port that Podman
# publishes. The server then takes connections from 127.0.0.1 only.
#
# The container ends with the exit status of the program.
set -u
owner=$1
relay=$2
shift 2
run=$(dirname "$owner")
relayer=
opener=
case "$relay" in
  *:*)
    open=${relay#*:}
    relay=${relay%%:*}
    socat TCP-LISTEN:"$open",fork,reuseaddr TCP:127.0.0.1:"$relay" &
    opener=$!
    ;;
esac
if [ "$relay" != "-" ]; then
  # room for 64 connections not yet taken, the node's own queue
  # (-rpcworkqueue): with socat's default of 5, the store's calls at once,
  # four of a fetch among them, found it full, and a client whose socket
  # does not wait fails to connect
  socat UNIX-LISTEN:"$run/rpc.sock",fork,unlink-early,mode=600,backlog=64 \
    TCP:127.0.0.1:"$relay" &
  relayer=$!
fi
"$@" &
program=$!
# podman stop, or a signal from the host, stops the program the same way
trap 'kill -TERM "$program" 2>/dev/null' TERM INT
(
  # ends when the store closes the connection, or at once if the store is
  # not listening
  socat -u UNIX-CONNECT:"$owner" OPEN:/dev/null
  echo "haskoin-store-entrypoint: the owner closed $owner, stopping" >&2
  kill -TERM "$program" 2>/dev/null
) &
watcher=$!
# a trapped signal ends wait early, with the program still running
wait "$program"
status=$?
while kill -0 "$program" 2>/dev/null; do
  wait "$program"
  status=$?
done
kill "$watcher" $relayer $opener 2>/dev/null
exit "$status"
