#!/bin/sh
# Supply the products directory from a Debug Mac build.
set -eu
products=$(cd "${1:?expected Debug products directory}" && pwd)
scratch=$(mktemp -d)
trap 'rm -r "$scratch"' EXIT
lib="$products/CodeConnect.app/Contents/MacOS"
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" \
    -I "$products" -F "$products" -Xlinker -rpath -Xlinker "$lib" -Xlinker -rpath -Xlinker "$products" \
    "$lib/CodeConnect.debug.dylib" "$(dirname "$0")/../tests/ConversationFocus.swift" -o "$scratch/focus"
PACKAGE_RESOURCE_BUNDLE_PATH="$products" "$scratch/focus" "$scratch"
