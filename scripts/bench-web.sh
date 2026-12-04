#!/usr/bin/env bash
# Load test of the web API with wrk.
#
# Starts the benchmark server (bench/Main.hs) on a synthetic regtest
# chain, waits until it serves, then runs wrk against a fixed list of
# endpoints and prints requests per second and latency percentiles for each.
#
# The chain is made up, and no node would take it: the server writes its
# blocks to block files as a node writes them, with the writer of the
# tests, and imports them with the import that a store runs for the blocks
# of its node, then serves them through the store's own web server and
# readers, which read those files as a node's, with no node behind it. /health answers 503 there: the blocks of the
# made-up chain are years old, and a store whose last block is that old is
# not healthy.
#
#   scripts/bench-web.sh [BLOCKS] [DURATION] [CONNECTIONS] [-- RTS flags]
#
# The server runs on CPUs 0-2 and wrk on CPU 3, so that they do not compete
# for the same cores. Set REDIS_URL to the Redis that the server needs:
# without one it answers 503 to everything, and the script waits for it in
# vain. Set ENDPOINTS to a regular expression to run only matching endpoint
# names, and BIN to run a given server binary.
#
# Compare builds by the CPU time per request. Requests per second depend on
# how the GHC scheduler behaves on the host: on a KVM guest with -N3, a bare
# Warp server fell from 53,000 to 8,600 requests per second when going from
# 4 to 32 connections, with about ten context switches per request, while
# -N1 served 84,000. Hence the default of 8 connections.
#
# Figures to compare with, from 2026-12-04 (branch haskoin-lite, two runs
# of "scripts/bench-web.sh 1000 10s 8"; Valkey in Podman): 1,000 blocks of
# eleven transactions, the best one of 3,017. Requests per second vary by
# 10 to 20% from run to run; the CPU time per request does not.
#
#   block-txs (the block of 3,017)  47.5 req/s   47.6 ms of CPU a request
#   the same for a block of 11     7,529 req/s   0.32 ms
#   xpub-summary            3,306 and 3,606 req/s   0.57 and 0.54 ms
#   addr-balance          13,902 and 16,494 req/s   0.150 and 0.147 ms
#
# Figures from before 2026-11-14 are not comparable: the best block then
# held eleven transactions, and the mempool was not in Redis.
set -euo pipefail

BLOCKS=${1:-1000}
DURATION=${2:-10s}
CONNS=${3:-8}
shift $(( $# < 3 ? $# : 3 ))
[ "${1:-}" = "--" ] && shift
RTS=("$@")
PORT=${PORT:-3999}
ENDPOINTS=${ENDPOINTS:-.}
SERVER_CPUS=${SERVER_CPUS:-0-2}
WRK_CPUS=${WRK_CPUS:-3}

cd "$(dirname "$0")/.."
if [ -z "${BIN:-}" ]; then
  BIN=$(stack --no-nix --system-ghc path --dist-dir 2>/dev/null)
  BIN=$BIN/build/haskoin-store-bench/haskoin-store-bench
fi
OUT=$(mktemp)
# An interrupt, not a kill, so that the server removes its database from the
# temporary directory; then wait for it to have done so.
SERVER=
stop() {
  if [ -n "$SERVER" ]; then
    kill -INT "$SERVER" 2>/dev/null || true
    wait "$SERVER" 2>/dev/null || true
  fi
  rm -f "$OUT" "$OUT.wrk"
}
trap stop EXIT

taskset -c "$SERVER_CPUS" "$BIN" "$PORT" "$BLOCKS" ${REDIS_URL:+"$REDIS_URL"} \
  +RTS -N3 ${RTS[@]+"${RTS[@]}"} -RTS >"$OUT" 2>&1 &
SERVER=$!
until grep -q "serving on port" "$OUT"; do
  kill -0 $SERVER 2>/dev/null || { cat "$OUT"; exit 1; }
  sleep 1
done
until curl -sf "http://127.0.0.1:$PORT/block/best" >/dev/null; do sleep 0.2; done

HOT=$(sed -n 's/^hot address: //p' "$OUT")
XPUB=$(sed -n 's/^xpub: //p' "$OUT")
BEST=$(sed -n 's/^best block: //p' "$OUT")
TXID=$(curl -s "http://127.0.0.1:$PORT/address/$HOT/transactions?limit=1" |
  python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["txid"])')
# The xpub goes into the cache in Redis on its first query.
# Until the indexer has it, the server may answer 429, which curl -f fails on.
until curl -sf "http://127.0.0.1:$PORT/xpub/$XPUB" >/dev/null; do sleep 1; done

run() {
  local name=$1 path=$2
  [[ $name =~ $ENDPOINTS ]] || return 0
  # warm up, then measure; also report the CPU time that the server used
  # per request, which does not depend on how well it scales across cores
  taskset -c "$WRK_CPUS" wrk -t1 -c"$CONNS" -d2s "http://127.0.0.1:$PORT$path" >/dev/null
  local t0 t1
  t0=$(cpu_ticks)
  taskset -c "$WRK_CPUS" wrk -t1 -c"$CONNS" -d"$DURATION" --latency \
    "http://127.0.0.1:$PORT$path" >"$OUT.wrk"
  t1=$(cpu_ticks)
  awk -v n="$name" -v ticks=$((t1 - t0)) -v hz="$(getconf CLK_TCK)" '
      /requests in/ {reqs=$1}
      /Requests\/sec/ {rps=$2}
      /^ +50%/ {p50=$2} /^ +99%/ {p99=$2}
      /Non-2xx/ {bad=$NF}
      END {printf "%-16s %9s req/s  p50 %8s  p99 %8s  cpu %7.3f ms/req %s\n",
        n, rps, p50, p99, ticks * 1000 / hz / reqs, (bad ? "non-2xx " bad : "")}' "$OUT.wrk"
}

cpu_ticks() {
  awk '{print $14 + $15}' "/proc/$SERVER/stat"
}

run health "/health"
run block-best "/block/best?notx=true"
run block-latest "/block/latest?notx=true"
run block-txs "/transactions/block/$BEST"
run block-txs-raw "/transactions/block/$BEST/raw"
run block-raw "/block/$BEST/raw"
run tx "/transaction/$TXID"
run tx-raw "/transaction/$TXID/raw"
run addr-balance "/address/$HOT/balance"
run addr-txs "/address/$HOT/transactions?limit=100"
run addr-txs-full "/address/$HOT/transactions/full?limit=100"
run addr-txs-5000 "/address/$HOT/transactions/full?limit=5000"
run addr-unspent "/address/$HOT/unspent?limit=100"
run xpub-summary "/xpub/$XPUB"
run xpub-txs "/xpub/$XPUB/transactions?limit=100"
run xpub-txs-full "/xpub/$XPUB/transactions/full?limit=50"
run xpub-txs-5000 "/xpub/$XPUB/transactions/full?limit=5000"
run xpub-unspent "/xpub/$XPUB/unspent?limit=100"
run binfo-multiaddr "/blockchain/multiaddr?active=$HOT%7C$XPUB&n=50"
run binfo-rawaddr "/blockchain/rawaddr/$HOT?limit=50"
run binfo-unspent "/blockchain/unspent?active=$HOT&limit=250"
