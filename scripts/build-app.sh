#!/bin/bash
# Builds build/Ekran.app from the Swift package.
#   scripts/build-app.sh            release build
#   scripts/build-app.sh debug      debug build
# Environment:
#   SIGN_IDENTITY   codesign identity. Default: the first "Apple Development" identity in the keychain, otherwise
#                   ad hoc ("-"). A stable identity keeps Screen Recording / Accessibility permissions across rebuilds.
#   UNIVERSAL=1     build for Apple silicon and Intel (arm64 + x86_64) instead of this Mac's architecture only.
#   APP_PATH        where to put the app (default: build/Ekran.app).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
APP="${APP_PATH:-build/Ekran.app}"
ARCH_FLAGS=()
ARCH_NOTE=""
if [ "${UNIVERSAL:-0}" = 1 ]; then
  ARCH_FLAGS=(--arch arm64 --arch x86_64)
  ARCH_NOTE=" (universal: arm64 + x86_64)"
fi

echo "▸ swift build -c $CONFIG$ARCH_NOTE"
# ${ARCH_FLAGS[@]+...} keeps bash 3.2 (macOS's /bin/bash) from failing on an empty array under `set -u`.
swift build -c "$CONFIG" --product Ekran ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR="$(swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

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
