#!/usr/bin/env bash
set -euo pipefail

REPO="shreyash-chonkie/perceptor"
ZIP_URL="https://github.com/${REPO}/releases/latest/download/Perceptor-arm64.zip"

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "Error: Perceptor requires macOS on Apple Silicon (arm64)." >&2
  exit 1
fi

if [[ -w "/Applications" ]]; then
  INSTALL_DIR="/Applications"
else
  INSTALL_DIR="$HOME/Applications"
  mkdir -p "$INSTALL_DIR"
fi

DEST_APP="$INSTALL_DIR/Perceptor.app"
CLI_DIR="$HOME/.local/bin"
CLI_LINK="$CLI_DIR/perceptor"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Downloading latest Perceptor release..."
curl -fsSL "$ZIP_URL" -o "$TMP_DIR/Perceptor-arm64.zip"

echo "==> Stopping existing Perceptor (if running)..."
pkill -TERM -f "Perceptor.app/Contents/MacOS/Perceptor" 2>/dev/null || true
sleep 0.4

echo "==> Installing to $DEST_APP..."
ditto -x -k "$TMP_DIR/Perceptor-arm64.zip" "$TMP_DIR/unpacked"
rm -rf "$DEST_APP"
mv "$TMP_DIR/unpacked/Perceptor.app" "$DEST_APP"
xattr -cr "$DEST_APP" 2>/dev/null || true

if [[ "$INSTALL_DIR" == "/Applications" && -d "$HOME/Applications/Perceptor.app" ]]; then
  rm -rf "$HOME/Applications/Perceptor.app"
fi

mkdir -p "$CLI_DIR"
ln -sf "$DEST_APP/Contents/MacOS/perceptor" "$CLI_LINK"

echo "==> Installed Perceptor!"
echo "  App : $DEST_APP"
echo "  CLI : $CLI_LINK"
echo ""
echo "Launching Perceptor..."
open "$DEST_APP"
echo "Click the Perceptor icon in your menu bar -> Owner Only -> Enroll Face… to finish setup."
