#!/bin/sh
# Type-check packages in parallel. Usage: [TARGET=linux_amd64] scripts/check.sh <package>... (no argument: all packages)
root=$(cd "$(dirname "$0")/.." && pwd)
[ $# -eq 0 ] && set -- $(cd "$root/src" && ls -d */ | tr -d /)
printf '%s\n' "$@" | xargs -P 4 -I{} sh -c '
  if out=$(odin check "$1/src/{}" -collection:hc="$1/src" -no-entry-point ${TARGET:+-target:$TARGET} -vet-shadowing -max-error-count:60 2>&1)
  then echo "ok   {}"; else echo "FAIL {}"; echo "$out"; exit 1; fi' _ "$root"
