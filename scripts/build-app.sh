#!/usr/bin/env bash
# Builds build/Nudge Lamp.app from the SwiftPM release binary.
# UNIVERSAL=1 builds for both Apple silicon and Intel. That needs a full Xcode install.
set -euo pipefail

cd "$(dirname "$0")/.."

APP="build/Nudge Lamp.app"

args=(-c release --product NudgeLamp)
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  args+=(--arch arm64 --arch x86_64)
fi

swift build "${args[@]}"
BIN="$(swift build "${args[@]}" --show-bin-path)/NudgeLamp"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/NudgeLamp"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Ad-hoc signature. Banners and the Automation prompt need a signed bundle.
# The hardened runtime stops other programs from injecting code into Nudge Lamp (for example
# through DYLD_INSERT_LIBRARIES) or attaching a debugger, and so borrowing its permission to
# control your terminal or its access to the ntfy secrets in the keychain.
# The linker already signs arm64 binaries, so silence the "replacing existing signature" note.
codesign --force --sign - --options runtime \
  --entitlements Resources/NudgeLamp.entitlements "$APP" 2>/dev/null
codesign --verify --strict "$APP"

echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/NudgeLamp"))"
