#!/bin/bash
# Builds build/EQ4mac-<version>.dmg: the app, an Applications shortcut and install steps.
set -euo pipefail
cd "$(dirname "$0")/.."
app=build/EQ4mac.app
bin="$app/Contents/MacOS/EQ4mac"

# Rebuild only if the app is missing or older than its sources: every new build
# makes macOS ask for the recording permission again.
if [ ! -x "$bin" ] || [ -n "$(find Sources Resources Package.swift -type f -newer "$bin")" ]; then
    scripts/build_app.sh
fi

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
dmg="build/EQ4mac-$version.dmg"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

ditto "$app" "$stage/EQ4mac.app"
ln -s /Applications "$stage/Applications"
cat > "$stage/Read me first.txt" <<'TXT'
EQ4mac - needs macOS 14.2 or later on an Apple silicon Mac (M1 or newer).

1. Drag EQ4mac onto the Applications folder.
2. Open it from Applications.
   On a Mac other than the one that built it, macOS will block it the first time,
   because it isn't notarized (checked by Apple). If you trust where you got it:
   System Settings > Privacy & Security > Open Anyway.
3. Press "Turn EQ on" and click Allow when macOS asks to record system audio.
TXT

hdiutil create -quiet -ov -volname EQ4mac -fs HFS+ -format UDZO -srcfolder "$stage" "$dmg"
hdiutil verify -quiet "$dmg"
echo "Built $dmg"
