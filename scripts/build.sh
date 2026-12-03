#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-$PWD/dist/间响.app}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp -X LICENSE-CueSpool "$app/Contents/Resources/"
cp -X Info.plist "$app/Contents/Info.plist"
xcrun swiftc -swift-version 5 -O -parse-as-library -target "$(uname -m)-apple-macosx14.0" Sources/*.swift -lsqlite3 -o "$app/Contents/MacOS/BetweenNotes"
xattr -cr "$app"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
