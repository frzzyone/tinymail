#!/bin/sh
# Taps through the app in a simulator of its own, against the fake server. An optional first argument, `ipad`,
# runs it on an iPad: `sh dev/uitest.sh` for the iPhone, `sh dev/uitest.sh ipad` for the iPad.
set -e
cd "$(dirname "$0")/.."
# The Xcode in Applications, whatever its name (Xcode.app, Xcode-27.3.0.app), unless DEVELOPER_DIR already names one.
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(ls -d /Applications/Xcode*.app/Contents/Developer | tail -1)}"
# The simulator of this run, and the device it is. "Tinymail UITest" is the beginning of "Tinymail UITest iPad",
# so every search for a name below is exact: the iPhone run must never erase, delete or pick the iPad one, nor
# the other way round.
if [ "$1" = ipad ]; then
  name="Tinymail UITest iPad"
  device="iPad Pro 11-inch (M5)"
else
  name="Tinymail UITest"
  device="iPhone 17"
fi
# A simulator of its own, wiped, so every run starts without a login. Only ever one with this name, which this
# script owns: xcodebuild can't tell two apart, and an earlier version of this script made a second by mistake.
found() { xcrun simctl list devices | grep -E "^[[:space:]]*$name[[:space:]]*\("; }
found | grep -oE '[0-9A-Fa-f-]{36}' | tail -n +2 | while read -r old; do xcrun simctl delete "$old"; done
found >/dev/null || xcrun simctl create "$name" "$device"
xcrun simctl shutdown "$name" 2>/dev/null || true
xcrun simctl erase "$name"
mkdir -p build/uitest
log=build/uitest/xcodebuild.log
python3 dev/fakejmap.py > build/uitest/server.log 2>&1 &
trap 'kill $! 2>/dev/null' EXIT
# Until the server answers, however long it takes to start.
i=0; until nc -z 127.0.0.1 8765 2>/dev/null; do i=$((i + 1)); [ $i -lt 240 ] || { echo "the fake server did not start" >&2; exit 1; }; sleep 0.25; done
xcodegen generate -q
# The whole log stays in build/uitest; out prints only what matters.
code=0
xcodebuild test -project TinyMail.xcodeproj -scheme TinyMailUITests \
    -destination "platform=iOS Simulator,name=$name" -derivedDataPath build/uitest > "$log" 2>&1 || code=$?
{ grep -E "error:|failed \(|Test Suite .* (passed|failed)|\*\* TEST (SUCCEEDED|FAILED) \*\*" "$log" || true; } | tail -30
[ $code = 0 ] || { echo "Full log: $log" >&2; exit $code; }