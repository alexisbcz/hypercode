#!/bin/sh
# Compiles assets/app/Hypercode.icon, our own drawing, which Icon Composer opens. Needs Xcode 26 or newer, so the results are in Git:
# Assets.car (macOS 26 and newer: glass, dark and tinted) and Hypercode.icns (older systems, and the program outside of its .app).
#
# The H itself, Hypercode.icon/Assets/mark.png, is rendered by icon_render.py with Blender (free; about a minute):
#   blender -b --factory-startup -P assets/app/icon_render.py -- "$PWD/assets/app/Hypercode.icon/Assets/mark.png" white 1024 72
set -e
here=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
xcrun actool "$here/Hypercode.icon" --compile "$out" --platform macosx --minimum-deployment-target 13.0 --app-icon Hypercode \
	--output-partial-info-plist "$out/partial.plist" --errors --warnings > "$out/log" || { cat "$out/log"; exit 1; }
cp "$out/Assets.car" "$out/Hypercode.icns" "$here/"
# Windows and Linux
python3 "$here/../../scripts/gen/windows_icon.py"
iconutil -c iconset "$here/Hypercode.icns" -o "$out/Hypercode.iconset" && cp "$out/Hypercode.iconset/icon_128x128@2x.png" "$here/Hypercode.png"
ls -l "$here/Assets.car" "$here/Hypercode.icns" "$here/Hypercode.ico" "$here/Hypercode.png"
