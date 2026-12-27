#!/bin/sh
# Makes the Mac download: build/release/TinyMail.zip, signed with Developer ID and notarized. Publishes nothing.
# First raise MARKETING_VERSION in project.yml. Needs Xcode signed in to the team, whose Developer ID certificate Apple
# keeps, and a notarytool login saved under the name in NOTARY_PROFILE. Usage: NOTARY_PROFILE=name sh dev/release.sh
set -e
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
. ./Local.xcconfig
out=build/release
# xcodebuild on a locked Mac signs Xcode out, and here the login is needed, so dev/xcode-login.sh can't help.
if ioreg -n Root -d1 | grep -q '"CGSSessionScreenIsLocked"=Yes'; then echo "Unlock the Mac first" >&2; exit 1; fi

rm -rf "$out/work" "$out/TinyMail.zip"; mkdir -p "$out/work"
xcodegen generate -q
xcodebuild -project TinyMail.xcodeproj -scheme TinyMailMac -configuration Release -destination 'generic/platform=macOS' \
    -archivePath "$out/work/TinyMail.xcarchive" -quiet archive
[ "$ARCHIVE_ONLY" ] && exit 0
cat > "$out/work/export.plist" <<P
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>method</key><string>developer-id</string><key>signingStyle</key><string>automatic</string><key>teamID</key><string>$DEVELOPMENT_TEAM</string></dict></plist>
P
xcodebuild -exportArchive -archivePath "$out/work/TinyMail.xcarchive" -exportOptionsPlist "$out/work/export.plist" \
    -exportPath "$out/work" -allowProvisioningUpdates -quiet
app="$out/work/TinyMail.app"
ditto -c -k --keepParent "$app" "$out/work/notarize.zip"
xcrun notarytool submit "$out/work/notarize.zip" --keychain-profile "${NOTARY_PROFILE:?}" --wait
xcrun stapler staple "$app"
codesign --verify --strict "$app"
spctl -a -vv "$app"
ditto -c -k --keepParent "$app" "$out/TinyMail.zip"
shasum -a 256 "$out/TinyMail.zip"
