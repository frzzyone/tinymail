#!/bin/sh
# Makes the Mac download: build/release/Tinymail.zip, signed with Developer ID and notarized. Publishes nothing.
# First raise MARKETING_VERSION in project.yml. Works with the Mac locked and without Xcode's Apple login. Needs a Developer
# ID Application certificate, and the App Store Connect key named in Local.xcconfig for the notarization. If the certificate
# is in a keychain of its own, unlock that first and name it: KEYCHAIN=path sh dev/release.sh
set -e
cd "$(dirname "$0")/.."
# The Xcode in Applications, whatever its name (Xcode.app, Xcode-27.3.0.app), unless DEVELOPER_DIR already names one.
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(ls -d /Applications/Xcode*.app/Contents/Developer | tail -1)}"
. ./Local.xcconfig
out=build/release

rm -rf "$out/work" "$out/Tinymail.zip"; mkdir -p "$out/work"
xcodegen generate -q
# Xcode's own settings stay out of reach: on a locked Mac xcodebuild can't read the Apple login in them and drops it.
CFFIXED_USER_HOME="$PWD/$out/work/home" xcodebuild -project TinyMail.xcodeproj -scheme TinyMailMac -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$out/work/derived" -archivePath "$out/work/TinyMail.xcarchive" -quiet \
    CODE_SIGNING_ALLOWED=NO HOME="$HOME" archive
[ "$ARCHIVE_ONLY" ] && exit 0
app="$out/work/Tinymail.app"
ditto "$out/work/TinyMail.xcarchive/Products/Applications/Tinymail.app" "$app"
codesign --force --options runtime --timestamp --entitlements Mac/TinyMailMac.entitlements \
    ${KEYCHAIN:+--keychain "$KEYCHAIN"} --sign "Developer ID Application" "$app"
ditto -c -k --keepParent "$app" "$out/work/notarize.zip"
xcrun notarytool submit "$out/work/notarize.zip" --wait \
    --key "$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID"
xcrun stapler staple "$app"
codesign --verify --strict "$app"
spctl -a -vv "$app"
ditto -c -k --keepParent "$app" "$out/Tinymail.zip"
shasum -a 256 "$out/Tinymail.zip"
# To publish (each time with the owner's yes): push main, then
#   gh release create v<version> build/release/Tinymail.zip --title "Tinymail <version> for Mac" --notes-file <notes> --target main
#   gh workflow run update-casks.yml -R frzzyone/homebrew-tap   # Homebrew picks up the new release; safe to run twice
