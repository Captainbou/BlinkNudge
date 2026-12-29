#!/bin/bash
# Builds BlinkNudge.app, installs it in Applications and opens it.
set -euo pipefail
cd "$(dirname "$0")"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Apple's command line tools are needed. Run this, finish the install, then try again:"
  echo "  xcode-select --install"
  exit 1
fi

APP="build/BlinkNudge.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling..."
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos13.0" \
  BlinkNudge.swift -o "$APP/Contents/MacOS/BlinkNudge"

cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
xattr -cr "$APP"
codesign --force --sign - "$APP"

DEST="/Applications"
if [ ! -w "$DEST" ]; then
  DEST="$HOME/Applications"
  mkdir -p "$DEST"
fi
pkill -x BlinkNudge 2>/dev/null && sleep 1 || true
rm -rf "$DEST/BlinkNudge.app"
ditto "$APP" "$DEST/BlinkNudge.app"
open "$DEST/BlinkNudge.app"
echo "Done. Look for the eye in your menu bar."
