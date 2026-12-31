#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

INSTALL=false
for arg in "$@"; do
    case "$arg" in
        --install)
            INSTALL=true
            ;;
        -h|--help)
            echo "Usage: $0 [--install]"
            echo "  Builds release binaries and assembles/signs build/Perceptor.app."
            echo "  --install   Also copy build/Perceptor.app to ~/Applications and symlink ~/.local/bin/perceptor."
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

# Auto-select matching macOS SDK (avoid MacOSX27.0.sdk beta mismatch with Swift 6.3.x)
if [[ -z "${SDKROOT:-}" ]]; then
    if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
        export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    elif [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk" ]]; then
        export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
    else
        export SDKROOT="$(xcrun --show-sdk-path)"
    fi
fi

echo "==> Using SDKROOT: $SDKROOT"

if sh -c 'swift package --version >/dev/null 2>&1' 2>/dev/null; then
    echo "==> Building release binaries via SwiftPM..."
    swift build -c release --product PerceptorApp --product perceptor --product perceptor-vision
    BIN_DIR="$(swift build -c release --show-bin-path)"
else
    echo "==> SwiftPM unavailable on host CommandLineTools; building release binaries directly via swiftc..."
    BIN_DIR="$ROOT_DIR/.build/release"
    OBJ_DIR="$BIN_DIR/obj"
    mkdir -p "$BIN_DIR" "$OBJ_DIR"

    COMMON_FLAGS=(-swift-version 5 -target arm64-apple-macosx14.0 -O)
    CORE_FRAMEWORKS=(-framework IOKit -framework CoreGraphics -framework CoreAudio -framework SystemConfiguration)

    swiftc "${COMMON_FLAGS[@]}" \
        -parse-as-library -emit-module -emit-object -whole-module-optimization \
        -module-name PerceptorCore \
        -o "$OBJ_DIR/PerceptorCore.o" \
        -emit-module-path "$OBJ_DIR/PerceptorCore.swiftmodule" \
        Sources/PerceptorCore/*.swift
    ar rcs "$OBJ_DIR/libPerceptorCore.a" "$OBJ_DIR/PerceptorCore.o"

    swiftc "${COMMON_FLAGS[@]}" \
        -I "$OBJ_DIR" -L "$OBJ_DIR" -lPerceptorCore \
        "${CORE_FRAMEWORKS[@]}" -framework AppKit \
        -o "$BIN_DIR/PerceptorApp" \
        Sources/PerceptorApp/*.swift

    swiftc "${COMMON_FLAGS[@]}" \
        -I "$OBJ_DIR" -L "$OBJ_DIR" -lPerceptorCore \
        "${CORE_FRAMEWORKS[@]}" \
        -o "$BIN_DIR/perceptor" \
        Sources/perceptor/*.swift

    swiftc "${COMMON_FLAGS[@]}" \
        -I "$OBJ_DIR" -L "$OBJ_DIR" -lPerceptorCore \
        "${CORE_FRAMEWORKS[@]}" -framework AVFoundation -framework Vision -framework CoreVideo -framework CoreMedia \
        -o "$BIN_DIR/perceptor-vision" \
        Sources/perceptor-vision/*.swift
fi

APP_BUNDLE="$ROOT_DIR/build/Perceptor.app"

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Helpers" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_DIR/PerceptorApp" "$APP_BUNDLE/Contents/MacOS/Perceptor"
cp "$BIN_DIR/perceptor" "$APP_BUNDLE/Contents/Helpers/perceptor-cli"
cp "$BIN_DIR/perceptor-vision" "$APP_BUNDLE/Contents/Helpers/perceptor-vision"
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

# On case-sensitive filesystems, also place a distinct Contents/MacOS/perceptor binary.
# On default macOS case-insensitive APFS, Contents/MacOS/Perceptor and Contents/MacOS/perceptor
# are the same path and PerceptorApp execv's Contents/Helpers/perceptor-cli when invoked as `perceptor`.
if [[ ! -e "$APP_BUNDLE/Contents/MacOS/perceptor" ]]; then
    cp "$BIN_DIR/perceptor" "$APP_BUNDLE/Contents/MacOS/perceptor"
    chmod +x "$APP_BUNDLE/Contents/MacOS/perceptor"
fi

chmod +x \
    "$APP_BUNDLE/Contents/MacOS/Perceptor" \
    "$APP_BUNDLE/Contents/Helpers/perceptor-cli" \
    "$APP_BUNDLE/Contents/Helpers/perceptor-vision"

cat > "$APP_BUNDLE/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Perceptor</string>
    <key>CFBundleExecutable</key>
    <string>Perceptor</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.shreyash.perceptor</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Perceptor</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.1</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSCameraUsageDescription</key>
    <string>Perceptor captures a single temporary frame in RAM right before display sleep to verify you are looking at the screen. Zero photos are saved and zero data leaves your Mac.</string>
</dict>
</plist>
EOF

echo "==> Ad-hoc signing $APP_BUNDLE..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Built & signed: $APP_BUNDLE"

if [[ "$INSTALL" == "true" ]]; then
    if [[ -w "/Applications" ]]; then
        DEST_DIR="/Applications"
    else
        DEST_DIR="$HOME/Applications"
    fi
    DEST_APP="$DEST_DIR/Perceptor.app"
    CLI_LINK_DIR="$HOME/.local/bin"
    CLI_LINK="$CLI_LINK_DIR/perceptor"

    mkdir -p "$DEST_DIR" "$CLI_LINK_DIR"
    rm -rf "$DEST_APP"
    cp -R "$APP_BUNDLE" "$DEST_APP"
    ln -sf "$DEST_APP/Contents/MacOS/perceptor" "$CLI_LINK"

    # Remove any older duplicate in ~/Applications if we installed to /Applications
    if [[ "$DEST_DIR" == "/Applications" && -d "$HOME/Applications/Perceptor.app" ]]; then
        rm -rf "$HOME/Applications/Perceptor.app"
    fi

    # Remove any legacy Keychain item from earlier builds so SecurityAgent never prompts
    security delete-generic-password -s "com.shreyash.perceptor.owner" >/dev/null 2>&1 || true

    echo "==> Installed app : $DEST_APP"
    echo "==> Installed CLI : $CLI_LINK"
    echo ""
    echo "Next steps:"
    echo "  open \"$DEST_APP\""
    echo "  \"$CLI_LINK\" setup"
    echo "  \"$CLI_LINK\" doctor"
    echo "  \"$CLI_LINK\" enroll"
fi
