#!/usr/bin/env bash
# The wallet-join profile of the benchmark (bench/WalletJoin.hs) on the
# Valkey of the flake, on a Unix socket in a scratch folder.
#
#   scripts/bench-wallet-join.sh OUT.md [OPTIONS of wallet-join ...] [-- RTS flags]
#
# Build first: stack build haskoin-store --bench --no-run-benchmarks. OUT.md is the table of
# the result. The block files of the chain are kept in
# ~/.cache/haskoin-work/bench-data and written on the first run. Set
# VALKEY_MB to give Valkey another size (4096).
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:?usage: bench-wallet-join.sh OUT.md [options]}
shift
args=()
rts=(-N8 -A64m)
while [ $# -gt 0 ]; do
  if [ "$1" = "--" ]; then shift; rts=("$@"); break; fi
  args+=("$1"); shift
done
valkey=$(nix build "$(scripts/workspace-flake)#valkey" --no-link --print-out-paths 2>/dev/null)
bin=$(stack path --dist-dir 2>/dev/null)/build/haskoin-store-bench/haskoin-store-bench
scratch=$(mktemp -d)
"$valkey/bin/valkey-server" --port 0 --unixsocket "$scratch/valkey.sock" --unixsocketperm 777 \
  --save "" --appendonly no --dir "$scratch" --maxmemory "${VALKEY_MB:-4096}mb" \
  --maxmemory-policy volatile-lru >"$scratch/valkey.log" 2>&1 &
vpid=$!
trap 'kill "$vpid" 2>/dev/null || true; wait "$vpid" 2>/dev/null || true; rm -rf "$scratch"' EXIT
# the socket appears when Valkey listens
for _ in $(seq 1 100); do
  "$valkey/bin/valkey-cli" -s "$scratch/valkey.sock" ping >/dev/null 2>&1 && break
  kill -0 "$vpid" 2>/dev/null || { cat "$scratch/valkey.log"; exit 1; }
  sleep 0.1
done
"$bin" wallet-join --redis "unix:$scratch/valkey.sock" --out "$out" \
  --commit "$(git rev-parse --short HEAD)$(git diff --quiet HEAD -- bench src || echo '+uncommitted')" \
  "${args[@]}" +RTS "${rts[@]}" -RTS
