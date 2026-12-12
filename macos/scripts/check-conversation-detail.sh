#!/bin/sh
# Supply the products directory from a Debug Mac build.
set -eu
products=$(cd "${1:?expected Debug products directory}" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
lib="$products/CodeConnect.app/Contents/MacOS"
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" \
    -I "$products" -F "$products" -Xlinker -rpath -Xlinker "$lib" -Xlinker -rpath -Xlinker "$products" \
    "$lib/CodeConnect.debug.dylib" "$(dirname "$0")/../tests/ConversationDetail.swift" \
    "$(dirname "$0")/../tests/ToolCallMeasure.swift" -o "$scratch/detail"
PACKAGE_RESOURCE_BUNDLE_PATH="$products" "$scratch/detail" "$scratch"
