#!/bin/sh
# Pass the Debug products directory of the built Mac app and a folder for the test.
set -eu
products=$(cd "$1" && pwd)
mkdir -p "$2/home"
work=$(cd "$2" && pwd)
app="$products/CodeConnect.app/Contents/MacOS"
xcrun swiftc -parse-as-library -I "$products" -F "$products" \
    -Xlinker -rpath -Xlinker "$products" -Xlinker -rpath -Xlinker "$app" \
    "$(dirname "$0")/SettingsSwitchRender.swift" "$app/CodeConnect.debug.dylib" -o "$work/switch-test"
env HOME="$work/home" CFFIXED_USER_HOME="$work/home" CODECONNECT_HOME="$work/home" \
    PACKAGE_RESOURCE_BUNDLE_PATH="$products" DYLD_FRAMEWORK_PATH="$products" "$work/switch-test"
