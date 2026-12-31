#!/bin/sh
# Compiles assets/app/Hypercode.icon, our own drawing, which Icon Composer opens. Needs Xcode 26 or newer, so the results are in Git:
# Assets.car (macOS 26 and newer: glass, dark and tinted) and Hypercode.icns (older systems, and the program outside of its .app).
set -e
here=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
xcrun actool "$here/Hypercode.icon" --compile "$out" --platform macosx --minimum-deployment-target 13.0 --app-icon Hypercode \
	--output-partial-info-plist "$out/partial.plist" --errors --warnings > "$out/log" || { cat "$out/log"; exit 1; }
cp "$out/Assets.car" "$out/Hypercode.icns" "$here/"
ls -l "$here/Assets.car" "$here/Hypercode.icns"
