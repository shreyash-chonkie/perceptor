#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-v0.1.0}"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/Perceptor.app"
STAGE_DIR="$BUILD_DIR/dmg-stage"
DMG_PATH="$BUILD_DIR/Perceptor-${VERSION}-arm64.dmg"
ZIP_PATH="$BUILD_DIR/Perceptor-${VERSION}-arm64.zip"
CHECKSUMS_PATH="$BUILD_DIR/SHA256SUMS.txt"

"$ROOT_DIR/scripts/build-app.sh"

rm -rf "$STAGE_DIR" "$DMG_PATH" "$ZIP_PATH" "$CHECKSUMS_PATH"
mkdir -p "$STAGE_DIR"
cp -R "$APP_BUNDLE" "$STAGE_DIR/Perceptor.app"
ln -s /Applications "$STAGE_DIR/Applications"

echo "==> Creating DMG: $DMG_PATH"
hdiutil create \
  -volname "Perceptor" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH" >/dev/null

echo "==> Creating ZIP: $ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

rm -rf "$STAGE_DIR"

(
  cd "$BUILD_DIR"
  shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > "$CHECKSUMS_PATH"
)

echo "==> Release artifacts ready:"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$CHECKSUMS_PATH"
cat "$CHECKSUMS_PATH"
