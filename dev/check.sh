#!/bin/sh
# Builds the JMAP client for macOS and runs it against the fake server.
set -e
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
swiftc -swift-version 6 -default-isolation MainActor -parse-as-library Sources/JMAP.swift Sources/Keychain.swift dev/check.swift -o "$tmp/check"
python3 dev/fakejmap.py > "$tmp/server.log" 2>&1 &
trap 'kill $! 2>/dev/null; rm -rf "$tmp"' EXIT
sleep 1
"$tmp/check"
