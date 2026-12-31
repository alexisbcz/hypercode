#!/bin/sh
# Builds the static libghostty-vt that src/ghostty links, into build/ghostty (gitignored).
# Usage: scripts/build_ghostty.sh [extra `zig build` options, e.g. -Dcpu=baseline]
#
# upstream/ghostty is never written to: the sources are copied to build/ghostty-src and Zig's caches live in build/ too.
# The first run downloads the Zig packages listed in build.zig.zon. ZIG selects another zig executable.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
upstream="$root/upstream/ghostty"
source="$root/build/ghostty-src"
prefix="$root/build/ghostty"
cache="$root/build/ghostty-cache"
zig=${ZIG:-zig}
required=0.17.0

die() { echo "build_ghostty: $*" >&2; exit 1; }

[ -f "$upstream/build.zig" ] || die "$upstream is missing; clone https://github.com/ghostty-org/ghostty there first"
command -v "$zig" >/dev/null 2>&1 || die "zig not found; install Zig $required (https://ziglang.org/download) or set ZIG=/path/to/zig"

# Ghostty's build.zig accepts exactly one major.minor version of Zig, with at least the required patch.
version=$("$zig" version)
plain=${version%%[-+]*}
case "$plain" in
	0.17.*) [ "$plain" = "$version" ] || [ "$plain" != "$required" ] ||
		die "zig $version is a pre-release that is older than the required $required" ;;
	0.[0-9].*|0.1[0-6].*) die "zig $version is too old; Ghostty needs $required" ;;
	*) die "zig $version is not supported; Ghostty needs 0.17.x (at least $required)" ;;
esac

# Version strings are passed explicitly: the copy sits inside Hypercode's repository, whose commit would be picked up.
commit=$(git -C "$upstream" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)
app_version=$(sed -n 's/^ *\.version = "\([^"]*\)".*/\1/p' "$upstream/build.zig.zon" | head -n 1)
lib_version=$(sed -n 's/^ *\(pub \)\{0,1\}const lib_version = "\([^"]*\)".*/\2/p' "$upstream/build.zig" | head -n 1)
[ -n "$app_version" ] || die "cannot read .version from build.zig.zon"
[ -n "$lib_version" ] || die "cannot read lib_version from build.zig"

mkdir -p "$source" "$cache"
rsync -a --delete --exclude .git --exclude .zig-cache --exclude zig-out --exclude zig-pkg "$upstream/" "$source/"

cd "$source"
ZIG_GLOBAL_CACHE_DIR="$cache/global" "$zig" build \
	--cache-dir "$cache/local" \
	--prefix "$prefix" \
	-Demit-lib-vt \
	-Demit-xcframework=false \
	-Doptimize=ReleaseFast \
	-Dversion-string="$app_version+$commit" \
	-Dlib-version-string="$lib_version+$commit" \
	"$@"

library="$prefix/lib/libghostty-vt.a"
[ -f "$library" ] || die "the build finished without producing $library"
# Zig bundles its compiler runtime, and so does Odin: the same public symbols (__udivti3, ...) twice do not link. Merge the
# archive into one object that exports only the ghostty_* API; everything else becomes private to it.
# Linux will need the same with `ld -r` and `objcopy --keep-global-symbol`.
if [ "$(uname -s)" = Darwin ]; then
	objects="$cache/objects"
	rm -rf "$objects"
	mkdir -p "$objects"
	(cd "$objects" && ar x "$library" && chmod u+rw ./*.o)
	echo '_ghostty_*' > "$objects/exports.txt"
	xcrun ld -r -arch "$(uname -m)" -exported_symbols_list "$objects/exports.txt" -o "$objects/libghostty-vt-merged.o" "$objects"/*.o
	rm -f "$library"
	ar rcs "$library" "$objects/libghostty-vt-merged.o"
fi
echo "built $library"
