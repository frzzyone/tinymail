#!/bin/sh
# Builds TinyMail for the Mac, puts it in Applications and starts it. Works with the Mac locked. Usage: dev/mac.sh
set -e
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
app=/Applications/TinyMail.app
out=$(mktemp -d)
. dev/xcode-login.sh

xcodegen generate -q
xcodebuild -project TinyMail.xcodeproj -scheme TinyMailMac -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath build/mac CONFIGURATION_BUILD_DIR="$out" build > "$out/log" 2>&1 \
    || { grep -A2 'error' "$out/log" >&2; echo "Full log: $out/log" >&2; exit 1; }
codesign --verify --strict "$out/TinyMail.app"
pkill -f "^$app/Contents/MacOS/TinyMail" && sleep 1 || true
rm -rf "$app"
ditto "$out/TinyMail.app" "$app"
rm -rf "$out"
open -g "$app"
echo "Installed and started $app"
