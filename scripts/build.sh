#!/bin/sh
# Build and package the meeting executable for local use.
set -eu
cd "$(dirname "$0")/.."
# SwiftPM can't create its own sandbox inside Codex's, which still applies.
swift build ${CODEX_SANDBOX:+--disable-sandbox} -c release --product Meeting
bin=$(swift build ${CODEX_SANDBOX:+--disable-sandbox} -c release --show-bin-path)
app=.build/Meeting.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/Meeting" "$app/Contents/MacOS/Meeting"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
# Ad hoc signatures change with every build, so macOS would ask for permissions again.
identity="Meeting Local Signing"
./scripts/create-signing-identity.sh "$identity"
if ! codesign --force --sign "$identity" --identifier com.pych-ky.meeting "$app"; then
    echo "署名できませんでした。もう一度実行し、キーチェーンの確認画面でMacのパスワードを入れて「常に許可」を押してください。" >&2
    exit 1
fi
codesign --verify --strict "$app"

installed=/Applications/Meeting.app
if [ -e "$installed" ] &&
    [ "$(plutil -extract CFBundleIdentifier raw "$installed/Contents/Info.plist" 2>/dev/null)" != com.pych-ky.meeting ]; then
    echo "別のアプリが $installed にあるため、置き換えませんでした。移動してから、もう一度実行してください。" >&2
    exit 1
fi
# Finish copying before replacing the app that opens the floating icon.
staged=/Applications/com.pych-ky.meeting.new
rm -rf "$staged"
ditto "$app" "$staged"
rm -rf "$installed"
mv "$staged" "$installed"
