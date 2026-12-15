#!/bin/bash
# Builds build/Ekran.app from the Swift package.
#   scripts/build-app.sh            release build
#   scripts/build-app.sh debug      debug build
# Signing: uses $SIGN_IDENTITY if set, otherwise the first "Apple Development" identity in the keychain,
# otherwise ad-hoc ("-"). A stable identity keeps Screen Recording / Accessibility permissions across rebuilds.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
APP="build/Ekran.app"

echo "▸ swift build -c $CONFIG"
swift build -c "$CONFIG" --product Ekran
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

echo "▸ assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Ekran" "$APP/Contents/MacOS/Ekran"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [ -f Resources/AppIcon.icns ]; then cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"; fi
printf 'APPL????' > "$APP/Contents/PkgInfo"

IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')"
fi
[ -z "$IDENTITY" ] && IDENTITY="-"
echo "▸ codesign ($IDENTITY)"
codesign --force --deep --sign "$IDENTITY" --entitlements Resources/Ekran.entitlements "$APP" >/dev/null

echo "✓ $APP"
