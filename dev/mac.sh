#!/bin/sh
# Builds Tinymail for the Mac, puts it in Applications and starts it. Works with the Mac locked. Usage: dev/mac.sh
set -e
cd "$(dirname "$0")/.."
# The Xcode in Applications, whatever its name (Xcode.app, Xcode-27.3.0.app), unless DEVELOPER_DIR already names one.
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(ls -d /Applications/Xcode*.app/Contents/Developer | tail -1)}"
app=/Applications/Tinymail.app
out=$(mktemp -d)
. dev/xcode-login.sh

xcodegen generate -q
xcodebuild -project TinyMail.xcodeproj -scheme TinyMailMac -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath build/mac CONFIGURATION_BUILD_DIR="$out" build > "$out/log" 2>&1 \
    || { grep -A2 'error' "$out/log" >&2; echo "Full log: $out/log" >&2; exit 1; }
codesign --verify --strict "$out/Tinymail.app"
pkill -if "^$app/Contents/MacOS/Tinymail" && sleep 1 || true
rm -rf "$app"
ditto "$out/Tinymail.app" "$app"
rm -rf "$out"
open -g "$app"
echo "Installed and started $app"
