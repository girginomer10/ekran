#!/bin/bash
# Packages a downloadable release: a universal (Apple silicon + Intel), ad hoc signed Ekran.app, zipped as
# dist/Ekran-<version>.zip with a dist/Ekran-<version>.zip.sha256 checksum next to it. The version is
# CFBundleShortVersionString in Resources/Info.plist.
#   scripts/package-release.sh
# Ad hoc signing needs no Apple Developer account; people who download the app confirm its first launch in
# System Settings › Privacy & Security (see the README). SIGN_IDENTITY overrides the signature, for example with a
# Developer ID; notarization is not part of this script.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
APP="dist/Ekran.app"
NAME="Ekran-$VERSION.zip"

mkdir -p dist
rm -rf "$APP" "dist/$NAME" "dist/$NAME.sha256"
UNIVERSAL=1 APP_PATH="$APP" SIGN_IDENTITY="${SIGN_IDENTITY:--}" scripts/build-app.sh release

echo "▸ packaging dist/$NAME"
ditto -c -k --sequesterRsrc --keepParent "$APP" "dist/$NAME"
(cd dist && shasum -a 256 "$NAME" > "$NAME.sha256")

echo "✓ dist/$NAME ($(lipo -archs "$APP/Contents/MacOS/Ekran"))"
cat "dist/$NAME.sha256"
