#!/bin/sh
# Runs the checks of the C kernels under the address and undefined-behaviour
# sanitizers of the compiler.
#
# Each file *_check.c of this folder is a program that checks one kernel and
# exits with 0 when all is well. It is compiled with every kernel of cbits,
# so a check of the scanner can also call SHA-256. A new kernel adds its
# check here as one more *_check.c file: nothing else to change.
#
# Usage: cbits/check/run.sh, from any folder. CC chooses the compiler
# (cc by default), and TMPDIR where the programs are built.
set -eu

check_dir=$(cd "$(dirname "$0")" && pwd)
cbits=$(dirname "$check_dir")
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT

# -O1 keeps the sanitizers fast and their reports readable. Any finding
# stops the program at once, with an exit code that is not 0.
flags="-std=c11 -O1 -g -Wall -Wextra -Werror -fno-omit-frame-pointer
  -fsanitize=address,undefined -fno-sanitize-recover=all"

status=0
for check in "$check_dir"/*_check.c; do
  name=$(basename "$check" .c)
  echo "== $name"
  # shellcheck disable=SC2086 # the flags are words
  ${CC:-cc} $flags -I"$cbits" -o "$build/$name" "$check" "$cbits"/haskoin_store_*.c
  "$build/$name" || status=1
done
exit $status
