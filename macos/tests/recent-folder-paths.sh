#!/bin/bash
# Run against the products directory of a Debug Mac build.
set -euo pipefail
products=$(cd "${1:?pass the Debug products directory}" && pwd)
source_dir=$(cd "$(dirname "$0")" && pwd)
app="$products/CodeConnect.app/Contents"
scratch=$(mktemp -d)
trap 'rm -r "$scratch"' EXIT
bundle="$scratch/RecentFolderPaths.app/Contents"
mkdir -p "$bundle/MacOS"
ln -s "$app/Resources" "$bundle/Resources"
cat > "$bundle/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>test.codeconnect.recent-folder-paths</string>
<key>CFBundleExecutable</key><string>RecentFolderPaths</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" -I "$products" -F "$products" \
    -Xlinker -rpath -Xlinker "$app/MacOS" -Xlinker -rpath -Xlinker "$products" \
    "$app/MacOS/CodeConnect.debug.dylib" "$source_dir/RecentFolderPaths.swift" -o "$bundle/MacOS/RecentFolderPaths"
PACKAGE_RESOURCE_BUNDLE_PATH="$products" "$bundle/MacOS/RecentFolderPaths" \
    -CC_FIXTURE deck -CC_FOLDER_PANEL YES -CC_FIELD_UNFOCUSED YES
