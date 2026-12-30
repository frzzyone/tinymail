#!/bin/sh
# Builds Tinymail and uploads it to TestFlight with the App Store Connect key. Works with the Mac locked.
# First raise CURRENT_PROJECT_VERSION in project.yml. Usage: dev/upload.sh [export options, default dev/testflight.plist]
set -e
cd "$(dirname "$0")/.."
# The Xcode in Applications, whatever its name (Xcode.app, Xcode-27.3.0.app), unless DEVELOPER_DIR already names one.
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(ls -d /Applications/Xcode*.app/Contents/Developer | tail -1)}"
options=${1:-dev/testflight.plist}
out=$(mktemp -d)

. ./Local.xcconfig
. dev/xcode-login.sh

xcodegen generate -q
set -- -allowProvisioningUpdates -authenticationKeyPath "$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8" \
    -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID"
run() { "$@" > "$out/log" 2>&1 || { grep -A2 'error' "$out/log" >&2; echo "Full log: $out/log" >&2; exit 1; }; }
run xcodebuild -project TinyMail.xcodeproj -scheme TinyMail -configuration Release -destination 'generic/platform=iOS' \
    -archivePath "$out/TinyMail.xcarchive" "$@" archive
relay=$(plutil -extract PushRelay raw "$out/TinyMail.xcarchive/Products/Applications/TinyMail.app/Info.plist")
[ "$relay" = "$PUSH_RELAY" ] || { echo "The build has no push relay" >&2; exit 1; }
run xcodebuild -exportArchive -archivePath "$out/TinyMail.xcarchive" -exportOptionsPlist "$options" -exportPath "$out/export" "$@"
grep -E 'Upload succeeded|EXPORT SUCCEEDED' "$out/log" | tail -1
rm -rf "$out"
