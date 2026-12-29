#!/usr/bin/env bash
# Measure which lines of the store the test suite runs: build the store and
# its tests with coverage, run the tests in several processes, each writing
# its own count, add the counts up and print the share of each module.
#
#   scripts/coverage.sh            build, run every test, report
#   scripts/coverage.sh --report   report again from the last run
#
# The build has a work folder of its own, .stack-work/coverage-build, so that it does
# not throw away the objects of `haskell-dev` or of the release build: a
# build with coverage compiles every module again. It builds without
# optimisation, as `haskell-dev` does.
#
# Why not `stack test --coverage`: it runs the tests in one process, which
# takes several times as long as `haskell-dev test`, and a program built
# with coverage reads and writes one file of counts in the folder where it
# runs, so two processes in one folder spoil each other's counts. Here each
# process has a file of its own (HPCTIXFILE) and a temporary folder of its
# own, and the files are added up at the end. The processes take the
# modules of the test suite, and the groups of the modules that
# haskell-dev.toml calls slow, one at a time.
#
# It runs under a memory cap of its own (COVERAGE_MEMORY, default 8G, no
# swap) with JOBS processes at once (default 6), and stops after
# COVERAGE_TIMEOUT seconds (default 3600). The tests need what
# `haskell-dev test` needs: the programs of the tests, or Podman.
#
# The report is in .stack-work/coverage-build/coverage: report.txt for each module, and
# html/ for each line.
set -euo pipefail

cd "$(dirname "$0")/.."
root=$(pwd)
work=.stack-work/coverage-build
out="$work/coverage"

build() {
  stack build haskoin-store --work-dir "$work" --fast --ghc-options=-j4 --coverage --test --no-run-tests
}

# The shares of the test suite, one per line, as --match patterns: each
# module, or each group of a slow module.
shares() {
  local spec=$1
  local slow
  slow=$(sed -n '/^slow-specs/,/^]/p' haskell-dev.toml | grep -o '"[^"]*"' | tr -d '"')
  # The dry run of a program built with coverage writes counts too: into a
  # file of its own, thrown away.
  HPCTIXFILE="$out/dry.tix" "$spec" --dry-run | awk -v slow="$slow" '
    BEGIN { n = split(slow, s, "\n"); for (i = 1; i <= n; i++) apart[s[i]] = 1 }
    /^Finished in/ { exit }
    /^[^ ]/ { module = $0; if (!(module in apart)) print "/" module "/"; next }
    /^  [^ ]/ { if (module in apart) { sub(/^  /, ""); print "/" module "/" $0 "/" } }
  '
  rm -f "$out/dry.tix"
}

run_all() {
  local spec
  spec=$(find "$work/dist" -path '*/build/spec/spec' -type f | head -n 1)
  rm -rf "$out"
  mkdir -p "$out/tix" "$out/logs" "$out/tmp"
  shares "$spec" > "$out/shares"
  echo "Running $(wc -l < "$out/shares") shares of the tests, ${JOBS:-6} at once"
  # Each share: its own file of counts, its own temporary folder, its own log
  export spec out
  # shellcheck disable=SC2016
  nl -ba "$out/shares" | xargs -P "${JOBS:-6}" -L 1 sh -c '
    n=$1
    shift
    pattern=$*
    mkdir -p "$out/tmp/$n"
    if HPCTIXFILE="$out/tix/$n.tix" TMPDIR="$out/tmp/$n" "$spec" --match "$pattern" > "$out/logs/$n.log" 2>&1
    then echo "  ok    $pattern"
    else echo "  FAIL  $pattern (see $out/logs/$n.log)"
    fi
  ' share
  rm -rf "$out/tmp"
}

report() {
  local mixes
  mixes=$(find "$root/$work/dist" -type d -name hpc | sed 's/^/--hpcdir=/')
  # shellcheck disable=SC2086
  stack --work-dir "$work" exec -- hpc sum --union --output="$out/all.tix" "$out"/tix/*.tix
  # shellcheck disable=SC2086
  stack --work-dir "$work" exec -- hpc report --per-module $mixes "$out/all.tix" > "$out/report.txt"
  # shellcheck disable=SC2086
  stack --work-dir "$work" exec -- hpc markup $mixes --destdir="$out/html" "$out/all.tix" > /dev/null
  # One line for each module of the library: the share of its expressions run
  awk '
    /^-----<module / {
      module = $2
      sub(/>-----$/, "", module)
      # the library only, without the package key in front of each name
      if (module ~ /-(spec|integration)\//) module = ""
      sub(/^.*\//, "", module)
      next
    }
    /expressions used/ && module != "" { printf "%-52s %s\n", module, $1 " " $4; module = "" }
  ' "$out/report.txt" | sort
}

if [ "${1:-}" != "--report" ]; then
  timeout "${COVERAGE_TIMEOUT:-3600}" \
    systemd-run --user --scope -q --slice=agents.slice \
    -p MemoryMax="${COVERAGE_MEMORY:-8G}" \
    -p MemorySwapMax=0 \
    -- \
    bash -c "$(declare -f build shares run_all); work=$work out=$out JOBS=${JOBS:-6}; build && run_all"
fi
report
