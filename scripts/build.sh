#!/bin/sh
# Type-checks and builds Hypercode, and makes build/Hypercode.app for this Mac.
# Usage: scripts/build.sh [debug|release|all] [--no-check]      (default: all; the app gets the last one built, release after debug)
#
# The programs are build/debug/Hypercode and build/release/Hypercode. Fonts, icons, themes, languages and licenses are inside of
# the program (#load). The signature is ad hoc: it is enough to start the app on this machine and nothing else. Nothing is
# installed, uploaded or notarised, and nothing outside of build/ is written.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
build="$root/build"
assets="$root/assets/app"
app="$build/Hypercode.app"
minimum=13.0

die() { echo "build: $*" >&2; exit 1; }

what=all
check=yes
for argument in "$@"; do
	case "$argument" in
		debug|release|all) what=$argument ;;
		--no-check) check=no ;;
		*) die "unknown argument: $argument (use debug, release, all, --no-check)" ;;
	esac
done

[ "$(uname -s)" = Darwin ] || die "Hypercode is built on macOS only"
for tool in odin codesign plutil; do command -v "$tool" >/dev/null 2>&1 || die "$tool not found"; done
[ -f "$build/ghostty/lib/libghostty-vt.a" ] || die "libghostty-vt is missing; run scripts/build_ghostty.sh first"
for file in hc Info.plist Assets.car Hypercode.icns licenses.md; do [ -f "$assets/$file" ] || die "$assets/$file is missing"; done
version=$(sed -n 's/^APPLICATION_VERSION :: "\([^"]*\)".*/\1/p' "$root/src/workbench/application.odin")
[ -n "$version" ] || die "cannot read APPLICATION_VERSION from src/workbench/application.odin"

if [ "$check" = yes ]; then
	"$root/scripts/check.sh" || die "type errors, nothing was built"
fi

# Every thread keeps one block of temporary memory; the default is 4 MB. The main thread asks for more in src/app/main.odin
temporary=-define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144

compile() { # name, options
	name=$1
	shift
	mkdir -p "$build/$name"
	echo "building $name"
	odin build "$root/src/app" -collection:hc="$root/src" -out:"$build/$name/Hypercode" -minimum-os-version:"$minimum" "$temporary" "$@"
	last=$name
}

case "$what" in debug|all) compile debug -debug -o:none ;; esac
# One module per package: in a single module the compiler renames a system constant that two packages declare, and linking fails
case "$what" in release|all) compile release -o:speed -use-separate-modules ;; esac

# The bundle is made beside the old one, so that a failure leaves that as it was
new="$build/Hypercode.app.new"
rm -rf "$new"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources/bin"
cp "$build/$last/Hypercode" "$new/Contents/MacOS/Hypercode"
cp "$assets/Assets.car" "$assets/Hypercode.icns" "$assets/licenses.md" "$new/Contents/Resources/"
cp "$assets/hc" "$new/Contents/Resources/bin/hc"
cp "$assets/Info.plist" "$new/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$new/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$new/Contents/Info.plist"
plutil -replace LSMinimumSystemVersion -string "$minimum" "$new/Contents/Info.plist"
plutil -lint -s "$new/Contents/Info.plist" || die "Info.plist is not valid"
printf 'APPL????' > "$new/Contents/PkgInfo"
codesign --force --sign - --timestamp=none "$new"
codesign --verify --strict "$new"
rm -rf "$app"
mv "$new" "$app"
echo "made $app ($last, version $version)"
