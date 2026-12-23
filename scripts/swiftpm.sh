#!/bin/bash
# `swift build` / `swift run` with workarounds for a Command Line Tools install that has
# leftover files from an older version. Does nothing extra on a clean install.
# Usage: scripts/swiftpm.sh build -c release
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
clt=/Library/Developer/CommandLineTools
work="$root/.build/toolchain-fix"
command="$1"; shift
extra=()

# 1. An old private interface shadows the new PackageDescription one.
if ls "$clt"/usr/lib/swift/pm/ManifestAPI/PackageDescription.swiftmodule/*.private.swiftinterface >/dev/null 2>&1; then
    rm -rf "$work/pm"; mkdir -p "$work/pm"
    cp -R "$clt/usr/lib/swift/pm/ManifestAPI" "$work/pm/"
    rm "$work"/pm/ManifestAPI/PackageDescription.swiftmodule/*.private.swiftinterface
    export SWIFTPM_CUSTOM_LIBS_DIR="$work/pm"
fi

# 2. Two module maps both define SwiftBridging; hide the old one from the compiler.
include="$clt/usr/include/swift"
if [[ -f "$include/module.modulemap" && -f "$include/bridging.modulemap" ]]; then
    mkdir -p "$work"
    : > "$work/empty.modulemap"
    cat > "$work/overlay.yaml" <<YAML
{"version":0,"roots":[{"type":"directory","name":"$include","contents":[
 {"type":"file","name":"module.modulemap","external-contents":"$work/empty.modulemap"}]}]}
YAML
    extra+=(-Xswiftc -vfsoverlay -Xswiftc "$work/overlay.yaml" -Xcc -ivfsoverlay -Xcc "$work/overlay.yaml")
fi

cd "$root"
exec swift "$command" ${extra[@]+"${extra[@]}"} "$@"
