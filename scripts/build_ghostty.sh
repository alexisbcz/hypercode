#!/bin/sh
# Builds the static libghostty-vt that src/ghostty links (gitignored).
# Usage: [TARGET=linux_arm64|linux_amd64|windows_amd64] scripts/build_ghostty.sh [extra `zig build` options, e.g. -Dcpu=baseline]
#
# Without TARGET, or on macOS with the TARGET of this Mac: build/ghostty/lib/libghostty-vt.a.
# With another one, from any system: build/ghostty-$TARGET/lib/libghostty-vt.a, for Windows build/ghostty-windows_amd64/lib/ghostty-vt.lib.
# Linux also needs ld.lld and llvm-objcopy (packages lld and llvm); LLD and OBJCOPY select other executables.
#
# upstream/ghostty is never written to: the sources are copied to build/ghostty-src and Zig's caches live in build/ too.
# The first run downloads the Zig packages listed in build.zig.zon. ZIG selects another zig executable.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
case "$(uname -s)-$(uname -m)" in
	Darwin-*) host=darwin ;;
	Linux-aarch64) host=linux_arm64 ;;
	Linux-x86_64) host=linux_amd64 ;;
	*) host=windows_amd64 ;;
esac
target=${TARGET:-$host}
suffix="-$target"
case "$target" in
	darwin*) [ "$host" = darwin ] || { echo "build_ghostty: macOS can only be built on macOS" >&2; exit 1; }
		target=darwin; suffix= ;;
	linux_arm64) triple=aarch64-linux-gnu ;;
	linux_amd64) triple=x86_64-linux-gnu ;;
	windows_amd64) triple=x86_64-windows-msvc ;;
	*) echo "build_ghostty: unknown TARGET $target" >&2; exit 1 ;;
esac
upstream="$root/upstream/ghostty"
source="$root/build/ghostty-src"
prefix="$root/build/ghostty$suffix"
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
if command -v rsync >/dev/null 2>&1; then
	rsync -a --delete --exclude .git --exclude .zig-cache --exclude zig-out --exclude zig-pkg "$upstream/" "$source/"
else # Git for Windows has none
	rm -rf "$source" && mkdir -p "$source" && cp -R "$upstream/." "$source" && rm -rf "$source/.git" "$source/.zig-cache" "$source/zig-out" "$source/zig-pkg"
fi

# Before the long part
if [ "${target%%_*}" = linux ]; then
	lld=${LLD:-$(command -v ld.lld || echo /opt/homebrew/opt/lld/bin/ld.lld)}
	objcopy=${OBJCOPY:-$(command -v llvm-objcopy || echo /opt/homebrew/opt/llvm/bin/llvm-objcopy)}
	[ -x "$lld" ] || die "ld.lld not found; install lld or set LLD"
	[ -x "$objcopy" ] || die "llvm-objcopy not found; install llvm or set OBJCOPY"
fi

cd "$source"
[ "$target" = darwin ] || set -- "-Dtarget=$triple" "$@"
ZIG_GLOBAL_CACHE_DIR="$cache/global" "$zig" build \
	--cache-dir "$cache/local" \
	--prefix "$prefix" \
	-Demit-lib-vt \
	-Demit-xcframework=false \
	-Doptimize=ReleaseFast \
	-Dversion-string="$app_version+$commit" \
	-Dlib-version-string="$lib_version+$commit" \
	"$@"

case "$target" in
	windows_*) library="$prefix/lib/ghostty-vt.lib"
		# Zig names the import library of the DLL so; the static one is what gets linked
		[ ! -f "$prefix/lib/ghostty-vt-static.lib" ] || mv -f "$prefix/lib/ghostty-vt-static.lib" "$library" ;;
	*) library="$prefix/lib/libghostty-vt.a" ;;
esac
[ -f "$library" ] || die "the build finished without producing $library"
# Zig bundles its compiler runtime, and so does Odin: the same public symbols (__udivti3, ...) twice do not link. Merge the
# archive into one object that exports only the ghostty_* API; everything else becomes private to it.
objects="$cache/objects$suffix"
merged="$objects/libghostty-vt-merged.o"
case "$target" in
	darwin)
		rm -rf "$objects"
		mkdir -p "$objects"
		(cd "$objects" && ar x "$library" && chmod u+rw ./*.o)
		echo '_ghostty_*' > "$objects/exports.txt"
		xcrun ld -r -arch "$(uname -m)" -exported_symbols_list "$objects/exports.txt" -o "$merged" "$objects"/*.o
		rm -f "$library"
		ar rcs "$library" "$merged"
		;;
	linux_*)
		rm -rf "$objects"
		mkdir -p "$objects"
		# --whole-archive instead of unpacking: members may share a name, and the ar of macOS does not read ELF
		"$lld" -r --whole-archive "$library" -o "$merged"
		"$objcopy" --wildcard --keep-global-symbol='ghostty_*' --strip-debug "$merged"
		rm -f "$library" "$prefix"/lib/libghostty-vt.so* # nobody loads the shared one
		"$zig" ar rcs "$library" "$merged"
		rm -rf "$objects"
		;;
esac
echo "built $library"
