#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
release="$(dirname "$PWD")/ClipShelf-Releases"
app="$release/ClipShelf.app"
if [[ -e "$app" && ! -f "$app/Contents/MacOS/ClipShelf" ]]; then
    echo "Unexpected bundle at $app. Aborting." >&2
    exit 1
fi
mkdir -p .build/ClipShelf.iconset "$app/Contents/MacOS" "$app/Contents/Resources"
Tools/compile -O -whole-module-optimization -parse-as-library Sources/ClipShelf/*.swift -o .build/ClipShelf
Tools/compile Tools/Icon.swift -o .build/icon
.build/icon .build/ClipShelf.iconset "$app/Contents/Resources/ClipShelf.icns"
cp Resources/Info.plist "$app/Contents/Info.plist"
install -m 755 .build/ClipShelf "$app/Contents/MacOS/ClipShelf"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign "${SIGN_IDENTITY:--}" --options runtime --timestamp=none "$app"
codesign --verify --deep --strict --verbose=1 "$app"
echo "$app"
