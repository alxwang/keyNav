#!/usr/bin/env bash
# Build, bundle and sign KeyNav.app.
#   ./build.sh           -> build/KeyNav.app
#   ./build.sh install   -> also copy to /Applications and launch
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${CONFIG:-release}"
# Use a full Xcode even if xcode-select points at the Command Line Tools, which lack the SwiftUI
# macro plugin (@State). Override with DEVELOPER_DIR=...
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == /Library/Developer/CommandLineTools* ]]; then
  for x in /Applications/Xcode.app /Applications/Xcode*.app; do
    if [[ -d "$x/Contents/Developer/Toolchains" ]]; then export DEVELOPER_DIR="$x/Contents/Developer"; break; fi
  done
fi
# llama.cpp (local translation model) is linked statically; build it once if missing.
Scripts/build-llama.sh
# whisper.cpp (voice typing) is a separate dylib so its ggml copy stays private.
Scripts/build-whisper.sh
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/KeyNav"

APP="build/KeyNav.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/KeyNav"
cp Support/Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Frameworks"
cp Vendor/whisper/lib/libkeynav-whisper.dylib "$APP/Contents/Frameworks/"

# A stable signing identity keeps Accessibility / Screen Recording grants across rebuilds.
IDENTITY="${KEYNAV_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}"
if [[ -z "$IDENTITY" ]]; then
  echo "error: no 'Apple Development' signing identity found (set KEYNAV_SIGN_IDENTITY)" >&2
  exit 1
fi
codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP/Contents/Frameworks/libkeynav-whisper.dylib"
codesign --force --options runtime --timestamp=none --entitlements Support/KeyNav.entitlements --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
echo "Built and signed $APP"

if [[ "${1:-}" == "install" ]]; then
  pkill -x KeyNav 2>/dev/null || true
  sleep 0.5
  rm -rf /Applications/KeyNav.app
  cp -R "$APP" /Applications/
  open /Applications/KeyNav.app
  echo "Installed to /Applications/KeyNav.app and launched"
fi
