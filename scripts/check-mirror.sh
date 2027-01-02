#!/usr/bin/env bash
# Go through every world of the model checker of Haskoin.Store.Mirror
# (test/Haskoin/Store/Mirror/Model.hs), without building the store: the
# machine and its model need nothing but GHC and containers, so a change to
# them is checked in a minute. The test suite runs the same small worlds
# (Haskoin.Store.MirrorSpec).
#
#   scripts/check-mirror.sh           every small world
#   scripts/check-mirror.sh 3 4       the worlds of those numbers
#   scripts/check-mirror.sh longer    the larger worlds, in minutes
#   scripts/check-mirror.sh longer 1  the larger world of that number
#
# The program is built in .stack-work/mirror-model, with a heap of 4 GB at
# most, by the GHC that Stack builds the store with.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/.stack-work/mirror-model"
mkdir -p "$out"
cd "$root"

if command -v ghc > /dev/null 2>&1; then
  ghc_cmd=(ghc)
else
  ghc_cmd=(stack ghc --)
fi

"${ghc_cmd[@]}" -O2 -Wall -rtsopts "-with-rtsopts=-M4g" \
  -XGHC2024 -XDuplicateRecordFields -XNoFieldSelectors -XOverloadedRecordDot -XOverloadedStrings \
  -outputdir "$out/o" -i"$root/src" -i"$root/test" -o "$out/model" \
  "$root/scripts/mirror-model/Main.hs" \
  "$root/src/Haskoin/Store/Mirror.hs" \
  "$root/test/Haskoin/Store/Mirror/Model.hs" > "$out/build.log" 2>&1 \
  || { cat "$out/build.log"; exit 1; }

if [ "$#" -eq 1 ] && [ "$1" = "longer" ]; then
  jobs=$(nproc 2>/dev/null || echo 4)
  [ "$jobs" -ge 1 ] || jobs=1
  if [ "$jobs" -gt 1 ]; then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    # Run the 10 independent larger worlds in parallel across available cores.
    pids=""
    running=0
    for i in 0 1 2 3 4 5 6 7 8 9; do
      "$out/model" longer "$i" > "$tmp/$i.log" 2>&1 &
      pids="$pids $i:$!"
      running=$((running + 1))
      if [ "$running" -ge "$jobs" ]; then
        wait -n 2>/dev/null || true
        running=$((running - 1))
      fi
    done
    rc=0
    for pair in $pids; do
      i=${pair%%:*}
      pid=${pair#*:}
      if ! wait "$pid"; then rc=1; fi
      cat "$tmp/$i.log"
    done
    exit "$rc"
  fi
fi

exec "$out/model" "$@"
