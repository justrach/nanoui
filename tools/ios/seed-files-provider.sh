#!/bin/sh
# Install a separate Files source on an explicitly selected iOS Simulator.
set -eu

if [ "$#" -ne 2 ] || [ -z "$1" ] || [ "$1" = booted ]; then
    echo "Usage: sh tools/ios/seed-files-provider.sh <simulator-udid> <simulator-app-bundle>" >&2
    exit 2
fi
device="$1"
source_app="$2"
if [ "$(xcrun simctl getenv "$device" SIMULATOR_UDID)" != "$device" ]; then
    echo "Boot the intended test Simulator and pass its UDID." >&2
    exit 2
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
app="$tmp/NanoUIFilesFixture.app"
cp -R "$source_app" "$app"
chmod -R u+w "$app"
plist="$app/Info.plist"
buddy=/usr/libexec/PlistBuddy
if [ "$("$buddy" -c 'Print :CFBundleSupportedPlatforms:0' "$plist")" != iPhoneSimulator ]; then
    echo "The source must be an iOS Simulator application bundle." >&2
    exit 2
fi

id=dev.nanoui.fixture.files-source
plutil -replace CFBundleIdentifier -string "$id" "$plist"
plutil -replace CFBundleDisplayName -string "NanoUI Files Fixture" "$plist"
plutil -replace CFBundleName -string "NanoUI Files Fixture" "$plist"
plutil -replace UIFileSharingEnabled -bool YES "$plist"
plutil -replace LSSupportsOpeningDocumentsInPlace -bool YES "$plist"
chmod +x "$app/$("$buddy" -c 'Print :CFBundleExecutable' "$plist")"
codesign --force --sign - --timestamp=none "$app"
xcrun simctl install "$device" "$app"

data="$(xcrun simctl get_app_container "$device" "$id" data)"
mkdir -p "$data/Documents"
dd if=/dev/zero of="$tmp/zeros" bs=1048576 count=16 2>/dev/null
LC_ALL=C tr '\000' 'Z' < "$tmp/zeros" > "$data/Documents/provider-fixture.txt"
echo "Select On My iPhone (or On My iPad) → NanoUI Files Fixture → provider-fixture.txt."
echo "Expected 16777216 bytes and CRC32 c99c9cf8."
