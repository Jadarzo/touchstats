#!/bin/bash
# Assembles the SPM executable into a proper .app bundle. The Touch Bar system
# tray only accepts items from a real .app bundle — a bare binary from .build/
# is silently ignored. The bundle must also stay unsigned (see below).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/TouchStats.app"
BINARY="$ROOT/.build/release/TouchStats"

[ -f "$BINARY" ] || { echo "error: build the release binary first (make build)"; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cp "$BINARY" "$APP/Contents/MacOS/TouchStats"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"

# Deliberately unsigned. An ad-hoc signature makes the Touch Bar system tray
# silently reject the item — verified by bisecting against a known-good reference
# app where the ONLY difference was `codesign --sign -`.
echo "built $APP"
