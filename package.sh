#!/bin/bash
# Package the verified bundle without rebuilding it or changing its signature.
set -euo pipefail
cd "$(dirname "$0")"
release="$(dirname "$PWD")/ClipShelf-Releases"
app="$release/ClipShelf.app"
if [[ ! -d "$app" ]]; then
    echo "Run ./build.sh first." >&2
    exit 1
fi
codesign --verify --deep --strict "$app"
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
arch="$(lipo -archs "$app/Contents/MacOS/ClipShelf" | tr ' ' '-')"
archive="$release/ClipShelf-$version-macOS-$arch.zip"
ditto -c -k --keepParent --norsrc --noextattr "$app" "$archive"
unzip -tq "$archive"
cd "$release"
shasum -a 256 "$(basename "$archive")" > "$archive.sha256"
echo "$archive"
