#!/bin/sh
# Type-check packages in parallel. Usage: [TARGET=linux_amd64] scripts/check.sh <package>... (no argument: all packages)
root=$(cd "$(dirname "$0")/.." && pwd)
[ $# -eq 0 ] && set -- $(cd "$root/src" && ls -d */ | tr -d /)
printf '%s\n' "$@" | xargs -P 4 -n 1 sh -c '
  root=$1 package=$2
  check() { out=$(odin check "$root/src/$package" -collection:hc="$root/src" -no-entry-point ${TARGET:+-target:$TARGET} -vet-shadowing -max-error-count:60 2>&1); }
  # The compiler (dev-2026-09) crashes now and then and prints nothing: only then try once more
  if check || { [ -z "$out" ] && check; }
  then echo "ok   $package"; else echo "FAIL $package"; echo "$out"; exit 1; fi' _ "$root"
