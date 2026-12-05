#!/bin/sh
set -eu
products=$(cd "${1:?expected Debug products directory}" && pwd)
lib="$products/CodeConnect.app/Contents/MacOS"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" \
    -I "$products" -F "$products" -Xlinker -rpath -Xlinker "$lib" -Xlinker -rpath -Xlinker "$products" \
    "$lib/CodeConnect.debug.dylib" "$(dirname "$0")/../tests/ExpandedDiffRender.swift" -o "$scratch/diff"
CFFIXED_USER_HOME="$scratch" PACKAGE_RESOURCE_BUNDLE_PATH="$products" "$scratch/diff"
