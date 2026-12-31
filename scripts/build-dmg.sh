#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/Perceptor.app"
STAGE_DIR="$BUILD_DIR/dmg-stage"
RW_DMG="$BUILD_DIR/Perceptor-rw.dmg"
DMG_PATH="$BUILD_DIR/Perceptor-arm64.dmg"
ZIP_PATH="$BUILD_DIR/Perceptor-arm64.zip"
CHECKSUMS_PATH="$BUILD_DIR/SHA256SUMS.txt"
VOL_NAME="Perceptor"
BG_SRC="$ROOT_DIR/Resources/dmg-background.png"
ICON_SRC="$ROOT_DIR/Resources/AppIcon.icns"

"$ROOT_DIR/scripts/build-app.sh"

# Detach any previously mounted Perceptor DMG volume so mount path is clean
if [[ -d "/Volumes/$VOL_NAME" ]]; then
  hdiutil detach "/Volumes/$VOL_NAME" -force >/dev/null 2>&1 || true
fi

rm -rf "$STAGE_DIR" "$RW_DMG" "$DMG_PATH" "$ZIP_PATH" "$CHECKSUMS_PATH"
mkdir -p "$STAGE_DIR/.background"
cp -R "$APP_BUNDLE" "$STAGE_DIR/Perceptor.app"
ln -s /Applications "$STAGE_DIR/Applications"

if [[ -f "$BG_SRC" ]]; then
  cp "$BG_SRC" "$STAGE_DIR/.background/background.png"
fi

if [[ -f "$ICON_SRC" ]]; then
  cp "$ICON_SRC" "$STAGE_DIR/.VolumeIcon.icns"
fi

echo "==> Creating read-write DMG for Finder layout..."
hdiutil create \
  -volname "$VOL_NAME" \
  -srcfolder "$STAGE_DIR" \
  -fs HFS+ \
  -fsargs "-c c=64,a=16,e=16" \
  -format UDRW \
  -size 32m \
  "$RW_DMG" >/dev/null

echo "==> Mounting DMG to apply Finder layout..."
DEVICE="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG" | awk '/^\/dev\// {print $1; exit}')"
MOUNT_DIR="/Volumes/$VOL_NAME"

# Mark volume as having a custom icon if SetFile is available
if [[ -f "$MOUNT_DIR/.VolumeIcon.icns" ]] && command -v SetFile >/dev/null 2>&1; then
  SetFile -c icnC "$MOUNT_DIR/.VolumeIcon.icns" || true
  SetFile -a C "$MOUNT_DIR" || true
fi

# Configure Finder icon view, large 128px icons, Perceptor on left, Applications on right, Retina background
osascript <<EOF
tell application "Finder"
    tell disk "$VOL_NAME"
        open
        delay 0.8
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 100, 860, 598}
        set theViewOptions to the icon view options of container window
        set arrangement of theViewOptions to not arranged
        set icon size of theViewOptions to 128
        set text size of theViewOptions to 14
        if exists file ".background:background.png" then
            set background picture of theViewOptions to file ".background:background.png"
        end if
        set position of item "Perceptor.app" of container window to {175, 175}
        set position of item "Applications" of container window to {485, 175}
        update without registering applications
        delay 1.2
        close
        open
        delay 0.8
        close
    end tell
end tell
EOF

chmod -Rf go-w "$MOUNT_DIR" >/dev/null 2>&1 || true
sync
hdiutil detach "$DEVICE" >/dev/null

echo "==> Compressing final DMG: $DMG_PATH"
hdiutil convert "$RW_DMG" \
  -format UDZO \
  -imagekey zlib-level=9 \
  -o "$DMG_PATH" >/dev/null

rm -rf "$STAGE_DIR" "$RW_DMG"

echo "==> Creating ZIP: $ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

(
  cd "$BUILD_DIR"
  shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > "$CHECKSUMS_PATH"
)

echo "==> Release artifacts ready:"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$CHECKSUMS_PATH"
cat "$CHECKSUMS_PATH"
