#!/bin/sh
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

stack ghc -- -O1 -Wall -rtsopts "-with-rtsopts=-M4g" \
  -XGHC2024 -XDuplicateRecordFields -XNoFieldSelectors -XOverloadedRecordDot -XOverloadedStrings \
  -outputdir "$out/o" -i"$root/src" -i"$root/test" -o "$out/model" \
  "$root/scripts/mirror-model/Main.hs" \
  "$root/src/Haskoin/Store/Mirror.hs" \
  "$root/test/Haskoin/Store/Mirror/Model.hs" > "$out/build.log" 2>&1 \
  || { cat "$out/build.log"; exit 1; }

exec "$out/model" "$@"
