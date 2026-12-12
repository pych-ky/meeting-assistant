#!/bin/sh
# Build and run turn checks in a temporary terminal.
set -eu
cd "$(dirname "$0")/.."
out=$(mktemp -d "${TMPDIR:-/tmp}/meeting-turns.XXXXXX")
printf '%s\n' "$out"
set --
for source in Sources/Meeting/*.swift; do
    if [ "$source" != Sources/Meeting/MeetingApp.swift ]; then
        set -- "$@" "$source"
    fi
done
swiftc -O -target arm64-apple-macosx26.0 -swift-version 6 -parse-as-library \
    -DMEETING_TESTING "$@" verification/turns.swift -o "$out/turns"
MEETING_TEST_DISPLAYS="$out/displays.jsonl" MEETING_TEST_TRACE="$out/timing.jsonl" \
    /usr/bin/script -q "$out/terminal.txt" "$out/turns"
