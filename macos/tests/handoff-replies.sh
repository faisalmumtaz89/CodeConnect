#!/bin/bash
# Run against the products directory of a Debug Mac build.
set -euo pipefail
products=$(cd "${1:?pass the Debug products directory}" && pwd)
source_dir=$(cd "$(dirname "$0")" && pwd)
app="$products/CodeConnect.app/Contents/MacOS"
scratch=$(mktemp -d)
trap 'rm -r "$scratch"' EXIT
mkdir "$scratch/home"
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" -I "$products" -F "$products" \
    -Xlinker -rpath -Xlinker "$app" -Xlinker -rpath -Xlinker "$products" \
    "$app/CodeConnect.debug.dylib" "$source_dir/HandoffReplies.swift" -o "$scratch/handoff-replies"
env HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" PACKAGE_RESOURCE_BUNDLE_PATH="$products" \
    "$scratch/handoff-replies"
