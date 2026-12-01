#!/usr/bin/env bash
# Run every proof of Liquid Haskell (proofs/), say which modules were
# proved, and how long it took and how much memory.
#
#   scripts/liquid.sh
#
# It builds proofs/ with cabal and GHCup's GHC 9.12.4, and needs z3 on the
# PATH (proofs/cabal.project, docs/coverage.md). Every module is compiled
# again on every run (-fforce-recomp): Liquid Haskell proves a module only
# when GHC compiles it, so a module left alone would be counted without
# being proved. At the end it prints the modules found SAFE, and exits
# non-zero if a module of proofs/haskoin-store-proofs.cabal is not among
# them, or if the build failed.
#
# Liquid Haskell can take all the memory there is on one module before it
# says anything: it once took 19 GiB on Haskoin.Store.Ingest and had the
# kernel kill another program. So the heap of GHC, where it runs, is capped
# (LIQUID_HEAP, default 4g), and where systemd can, the whole build runs in
# a scope of its own with a hard cap and no swap (LIQUID_MEMORY, default
# 6G; LIQUID_SCOPE=no to run without the scope, as CI does, and
# LIQUID_SLICE to put the scope in a slice). It stops after LIQUID_TIMEOUT
# seconds (default 1200). A run that a cap stops is a failure to look into,
# not a cap to raise.
set -euo pipefail

cd "$(dirname "$0")/../proofs"

if ! command -v z3 > /dev/null; then
  echo "liquid.sh: z3 is not on the PATH" >&2
  exit 1
fi

mkdir -p dist-newstyle
log=dist-newstyle/liquid.log
usage=dist-newstyle/liquid.time
rm -f "$usage"

# The modules to prove: those that the package of the proofs exposes
mapfile -t wanted < <(
  sed -n '/exposed-modules:/,/^$/p' haskoin-store-proofs.cabal \
    | grep -o 'Haskoin\.[A-Za-z0-9.]*' \
    | sort
)

command=(cabal build -j1 --ghc-options="-fforce-recomp +RTS -M${LIQUID_HEAP:-4g} -RTS")
# The peak memory of the largest process, GHC with the plugin, where GNU
# time is there to say it
if [ -x /usr/bin/time ]; then
  command=(/usr/bin/time -f '%M' -o "$usage" "${command[@]}")
fi
if [ "${LIQUID_SCOPE:-yes}" != no ] && command -v systemd-run > /dev/null; then
  scope=(systemd-run --user --scope -q -p MemoryMax="${LIQUID_MEMORY:-6G}" -p MemorySwapMax=0)
  if [ -n "${LIQUID_SLICE:-}" ]; then
    scope+=(--slice="$LIQUID_SLICE")
  fi
  command=("${scope[@]}" -- "${command[@]}")
fi

start=$(date +%s)
status=0
timeout "${LIQUID_TIMEOUT:-1200}" "${command[@]}" 2>&1 | tee "$log" || status=$?
elapsed=$(($(date +%s) - start))

# Each verdict of the plugin follows the line where GHC starts the module.
mapfile -t safe < <(
  sed -e 's/\x1b\[[0-9;]*m//g' "$log" \
    | awk '
        /Compiling / { for (i = 1; i <= NF; i++) if ($i == "Compiling") module = $(i + 1) }
        /\*\*\*\* LIQUID: SAFE/ { print module "  " $4 " " $5 " " $6 }
      ' \
    | sort -u
)

echo
echo "Liquid Haskell: modules proved SAFE (${#safe[@]} of ${#wanted[@]}):"
for m in "${safe[@]}"; do
  echo "  $m"
done

missing=()
for m in "${wanted[@]}"; do
  if ! printf '%s\n' "${safe[@]}" | grep -q "^$m "; then
    missing+=("$m")
  fi
done

if [ -s "$usage" ] && peak=$(tail -n 1 "$usage") && [[ $peak =~ ^[0-9]+$ ]]; then
  echo "Time: ${elapsed} s; peak memory of one process: $((peak / 1024)) MB"
else
  echo "Time: ${elapsed} s"
fi

if [ "${#missing[@]}" -gt 0 ]; then
  echo "NOT proved (see proofs/$log):"
  for m in "${missing[@]}"; do
    echo "  $m"
  done
  exit 1
fi
if [ "$status" -ne 0 ]; then
  echo "The build failed with status $status (see proofs/$log)." >&2
  exit "$status"
fi
