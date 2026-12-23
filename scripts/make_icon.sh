#!/bin/bash
# Rebuilds Resources/AppIcon.icns from Resources/icon-art.png.
# Usage: scripts/make_icon.sh [A|B]
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Same toolchain workaround as swiftpm.sh, if that has set one up.
extra=()
overlay="$PWD/.build/toolchain-fix/overlay.yaml"
if [ -f "$overlay" ]; then
    extra=(-vfsoverlay "$overlay" -Xcc -ivfsoverlay -Xcc "$overlay")
fi

swiftc ${extra[@]+"${extra[@]}"} scripts/make_icon.swift -o "$work/make_icon"
"$work/make_icon" Resources/icon-art.png "$work/AppIcon.iconset" "${1:-B}"
iconutil -c icns "$work/AppIcon.iconset" -o Resources/AppIcon.icns
mkdir -p build
cp "$work/AppIcon.iconset/icon_512x512@2x.png" build/icon-preview.png
echo "Built Resources/AppIcon.icns (preview: build/icon-preview.png)"
