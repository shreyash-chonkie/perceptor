#!/usr/bin/env bash
set -euo pipefail

LABEL="com.shreyash.perceptor"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
APP_USER="$HOME/Applications/Perceptor.app"
APP_SYSTEM="/Applications/Perceptor.app"
CLI_LINK="$HOME/.local/bin/perceptor"
DATA_DIR="$HOME/Library/Application Support/Perceptor"

echo "==> Stopping Perceptor..."
pkill -TERM -f "Perceptor.app/Contents/MacOS/Perceptor" 2>/dev/null || true
sleep 0.5

if [[ -f "$PLIST" ]]; then
  echo "==> Removing Login Item ($PLIST)..."
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || launchctl unload "$PLIST" 2>/dev/null || true
  rm -f "$PLIST"
fi

if [[ -d "$APP_USER" ]]; then
  echo "==> Removing $APP_USER..."
  rm -rf "$APP_USER"
fi

if [[ -d "$APP_SYSTEM" ]]; then
  if rm -rf "$APP_SYSTEM" 2>/dev/null; then
    echo "==> Removed $APP_SYSTEM"
  else
    echo "Note: Could not remove $APP_SYSTEM without elevated privileges. Drag it to Trash or run: sudo rm -rf '$APP_SYSTEM'"
  fi
fi

if [[ -L "$CLI_LINK" || -f "$CLI_LINK" ]]; then
  echo "==> Removing $CLI_LINK..."
  rm -f "$CLI_LINK"
fi

if [[ -d "$DATA_DIR" ]]; then
  echo "==> Removing config and enrolled face vectors ($DATA_DIR)..."
  rm -rf "$DATA_DIR"
fi

defaults delete "$LABEL" 2>/dev/null || true
security delete-generic-password -s "com.shreyash.perceptor.owner" 2>/dev/null || true

echo "==> Perceptor has been completely uninstalled."
echo "Optional: reset macOS camera permission with: tccutil reset Camera $LABEL"
