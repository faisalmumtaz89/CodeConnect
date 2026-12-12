#!/bin/sh
# Draws the approved tool-call boards from the real views into <folder>, dark and light, and measures them.
# Supply the products directory from a Debug Mac build, then the folder for the pictures.
set -eu
products=$(cd "${1:?expected Debug products directory}" && pwd)
out=${2:?expected the folder for the pictures}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
lib="$products/CodeConnect.app/Contents/MacOS"
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" \
    -I "$products" -F "$products" -Xlinker -rpath -Xlinker "$lib" -Xlinker -rpath -Xlinker "$products" \
    "$lib/CodeConnect.debug.dylib" "$(dirname "$0")/../tests/ToolCallRender.swift" "$(dirname "$0")/../tests/ToolCallMeasure.swift" -o "$scratch/render"
mkdir "$scratch/home"
CFFIXED_USER_HOME="$scratch/home" PACKAGE_RESOURCE_BUNDLE_PATH="$products" "$scratch/render" \
    "$products/CodeConnect.app/Contents/Resources/InterVariable.ttf" "$out" \
    -CC_RENDER_WINDOW tool-calls -CC_HOVER session.tool.hover -CC_FORCE session.tool.press=pressed,session.tool.focus=focused
