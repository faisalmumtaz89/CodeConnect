#!/bin/sh
# Supply the Debug products directory from xcodebuild and a directory for the PNGs.
set -eu
products=$(cd "${1:?expected Debug products directory}" && pwd)
output=${2:?expected PNG directory}
mkdir -p "$output"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
lib="$products/CodeConnect.app/Contents/MacOS"
for test in FleetLineRender FleetBranchRender SessionsMenuLayout SidebarDividerRender; do
    xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" \
        -I "$products" -F "$products" -Xlinker -rpath -Xlinker "$lib" -Xlinker -rpath -Xlinker "$products" \
        "$lib/CodeConnect.debug.dylib" "$(dirname "$0")/../tests/$test.swift" -o "$scratch/$test"
done
mkdir -p "$scratch/home"
export CFFIXED_USER_HOME="$scratch/home" PACKAGE_RESOURCE_BUNDLE_PATH="$products"
"$scratch/FleetLineRender" "$products" "$output"
"$scratch/FleetBranchRender" "$scratch" "$products"
"$scratch/SessionsMenuLayout" "$products"
"$scratch/SidebarDividerRender" "$scratch" -CC_FIXTURE empty
