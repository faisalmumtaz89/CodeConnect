#!/bin/sh
# Supply the Debug products directory from xcodebuild and a directory for the PNGs.
set -eu
products=$(cd "${1:?expected Debug products directory}" && pwd)
output=${2:?expected PNG directory}
mkdir -p "$output"
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
lib="$products/CodeConnect.app/Contents/MacOS"
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" \
    -I "$products" -F "$products" -Xlinker -rpath -Xlinker "$lib" -Xlinker -rpath -Xlinker "$products" \
    "$lib/CodeConnect.debug.dylib" "$(dirname "$0")/../tests/SandboxMoveRender.swift" \
    "$(dirname "$0")/../tests/ToolCallMeasure.swift" -o "$scratch/SandboxMoveRender"
mkdir -p "$scratch/home"
export CFFIXED_USER_HOME="$scratch/home" PACKAGE_RESOURCE_BUNDLE_PATH="$products"
"$scratch/SandboxMoveRender" "$products" "$output"
