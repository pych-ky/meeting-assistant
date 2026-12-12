#!/bin/sh
# Build and package the meeting executable for local use.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --product Meeting
bin=$(swift build -c release --show-bin-path)
app=.build/Meeting.app
mkdir -p "$app/Contents/MacOS"
install -m 755 "$bin/Meeting" "$app/Contents/MacOS/Meeting"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
codesign --force --sign - --identifier com.pych-ky.meeting "$app"
codesign --verify --strict "$app"
