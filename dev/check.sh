#!/bin/sh
# Builds the JMAP client for macOS and runs it against the fake server.
set -e
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
swiftc -swift-version 6 -default-isolation MainActor -parse-as-library Sources/JMAP.swift Sources/Keychain.swift dev/check.swift -o "$tmp/check"
python3 dev/fakejmap.py > "$tmp/server.log" 2>&1 &
trap 'kill $! 2>/dev/null; rm -rf "$tmp"' EXIT
# Until the server answers, however long it takes to start.
i=0; until nc -z 127.0.0.1 8765 2>/dev/null; do i=$((i + 1)); [ $i -lt 240 ] || { echo "the fake server did not start" >&2; exit 1; }; sleep 0.25; done
"$tmp/check"
