#!/bin/sh
set -eu
products=$(cd "${1:?expected Debug products directory}" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
lib="$products/CodeConnect.app/Contents/MacOS"
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" \
    -I "$products" -F "$products" -Xlinker -rpath -Xlinker "$lib" -Xlinker -rpath -Xlinker "$products" \
    "$lib/CodeConnect.debug.dylib" "$(dirname "$0")/../tests/ConversationActions.swift" \
    "$(dirname "$0")/../tests/ToolCallMeasure.swift" -o "$scratch/check"
mkdir -p "$scratch/home"
CFFIXED_USER_HOME="$scratch/home" PACKAGE_RESOURCE_BUNDLE_PATH="$products" "$scratch/check" "$scratch/cache" \
    "$products/CodeConnect.app/Contents/Resources/InterVariable.ttf"
