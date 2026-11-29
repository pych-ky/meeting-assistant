#!/bin/sh
# Build the fixture-enabled executable outside the project tree.
set -eu
cd "$(dirname "$0")/.."
out=${1:?"usage: verification/build.sh <temporary directory>"}
mkdir -p "$out/.build/Meeting.app/Contents/MacOS"
app="$out/.build/Meeting.app"
swiftc -O -target arm64-apple-macos26.0 -swift-version 6 -parse-as-library \
    -DMEETING_TESTING Sources/Meeting/*.swift -o "$app/Contents/MacOS/Meeting"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
install -m 755 meeting "$out/meeting"
