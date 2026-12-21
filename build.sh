#!/bin/bash
# Builds "Voice Notes.app" next to this script (runs on Apple Silicon and Intel Macs, macOS 26 or newer).
#   ./build.sh            build only
#   ./build.sh install    build, copy into /Applications and relaunch
#   ./build.sh zip        build and make Voice-Notes.zip for sharing
set -euo pipefail
cd "$(dirname "$0")"

APP="Voice Notes.app"
TMP="${TMPDIR:-/tmp}"
BIN="$APP/Contents/MacOS/VoiceNotes"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos26.0" main.swift Transcriber.swift WhatsApp.swift -o "$TMP/VoiceNotes-$arch" \
    -module-cache-path "$TMP/voicenotes-cache"
done
lipo -create "$TMP/VoiceNotes-arm64" "$TMP/VoiceNotes-x86_64" -output "$BIN"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null 2>&1

echo "Built $(pwd)/$APP"

case "${1:-}" in
  install)
    osascript -e 'quit app "Voice Notes"' 2>/dev/null || true
    sleep 1
    rm -rf "/Applications/$APP"
    cp -R "$APP" /Applications/
    open "/Applications/$APP"
    echo "Installed to /Applications and launched"
    ;;
  zip)
    rm -f Voice-Notes.zip
    ditto -c -k --keepParent "$APP" Voice-Notes.zip
    echo "Made $(pwd)/Voice-Notes.zip"
    ;;
esac
