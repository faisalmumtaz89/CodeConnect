#!/bin/bash
# Run against the products directory of a Debug Mac build.
set -euo pipefail
products=$(cd "${1:?pass the Debug products directory}" && pwd)
source_dir=$(cd "$(dirname "$0")" && pwd)
app="$products/CodeConnect.app/Contents"
scratch=$(mktemp -d)
trap 'rm -r "$scratch"' EXIT
bundle="$scratch/StartSandboxModel.app/Contents"
mkdir -p "$bundle/MacOS"
ln -s "$app/Resources" "$bundle/Resources"
cat > "$bundle/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>test.codeconnect.start-sandbox-model</string>
<key>CFBundleExecutable</key><string>StartSandboxModel</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" -I "$products" -F "$products" \
    -Xlinker -rpath -Xlinker "$app/MacOS" -Xlinker -rpath -Xlinker "$products" \
    "$app/MacOS/CodeConnect.debug.dylib" "$source_dir/StartSandboxModel.swift" "$source_dir/ToolCallMeasure.swift" -o "$bundle/MacOS/StartSandboxModel"
PACKAGE_RESOURCE_BUNDLE_PATH="$products" "$bundle/MacOS/StartSandboxModel" \
    -CC_FIXTURE picker -CC_START_AGENTS_WIRE picker -CC_MODEL_MENU YES -CC_PICKER_QUERY Opus \
    -CC_FIXTURE_SANDBOXES YES -CC_FIXTURE_SANDBOX_HOME YES
