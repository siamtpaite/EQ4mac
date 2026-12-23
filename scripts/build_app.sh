#!/bin/bash
# Builds build/EQ4mac.app and signs it for this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/swiftpm.sh build -c release --product EQ4mac
app=build/EQ4mac.app
mkdir -p "$app/Contents/MacOS"
cp .build/release/EQ4mac "$app/Contents/MacOS/EQ4mac"
cp Resources/Info.plist "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"
echo "Built $app"
