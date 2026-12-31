#!/bin/sh
# Builds Hypercode on Linux: build/linux/Hypercode, with a .desktop file and an icon beside it.
# Usage: scripts/build_linux.sh [debug|release] [--no-check]      (default: release)
#
# Needs odin, clang and the development packages of SDL3, FreeType, HarfBuzz, fontconfig, OpenGL and libcurl. Fonts, icons, themes and
# languages are inside of the program (#load). HYPERCODE_BUILD names another folder than build/linux; nothing outside of it is written.
#
# HYPERCODE_ODIN_FLAGS adds options for the compiler; -thread-count:3 needs less memory (with all threads 6 GB are not enough).
#
# To install for one user: put the program in ~/.local/bin, the .desktop file in ~/.local/share/applications and the icon in
# ~/.local/share/icons/hicolor/256x256/apps.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
build="${HYPERCODE_BUILD:-$root/build/linux}"
assets="$root/assets/app"

die() { echo "build: $*" >&2; exit 1; }

what=release
check=yes
for argument in "$@"; do
	case "$argument" in
		debug|release) what=$argument ;;
		--no-check) check=no ;;
		*) die "unknown argument: $argument (use debug, release, --no-check)" ;;
	esac
done

[ "$(uname -s)" = Linux ] || die "this script is for Linux; use scripts/build.sh on macOS"
case "$(uname -m)" in
	aarch64|arm64) target=linux_arm64 ;;
	x86_64) target=linux_amd64 ;;
	*) die "unsupported processor: $(uname -m)" ;;
esac
for tool in odin clang pkg-config; do command -v "$tool" >/dev/null 2>&1 || die "$tool not found"; done
for library in sdl3 freetype2 harfbuzz fontconfig gl libcurl; do pkg-config --exists "$library" || die "the development package of $library is missing"; done
[ -f "$root/build/ghostty-$target/lib/libghostty-vt.a" ] || die "libghostty-vt is missing; run TARGET=$target scripts/build_ghostty.sh first"

if [ "$check" = yes ]; then "$root/scripts/check.sh" || die "type errors, nothing was built"; fi

mkdir -p "$build"
echo "building $what"
# One module per package: see scripts/build.sh
case "$what" in
	debug) odin build "$root/src/app" -collection:hc="$root/src" -out:"$build/Hypercode" -define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144 -debug -o:none ${HYPERCODE_ODIN_FLAGS:-} ;;
	release) odin build "$root/src/app" -collection:hc="$root/src" -out:"$build/Hypercode" -define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144 -o:speed -use-separate-modules ${HYPERCODE_ODIN_FLAGS:-} ;;
esac
cp "$assets/dev.hypercode.app.desktop" "$build/"
cp "$assets/Hypercode.png" "$build/dev.hypercode.app.png"
cp "$assets/licenses.md" "$build/"
echo "made $build/Hypercode ($what)"
