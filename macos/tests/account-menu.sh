#!/bin/sh
# Pass the Debug products directory of the built Mac app and a folder for the test.
set -eu
products=$(cd "$1" && pwd)
mkdir -p "$2/home"
work=$(cd "$2" && pwd)
app="$products/CodeConnect.app/Contents/MacOS"
xcrun swiftc -parse-as-library -I "$products" -F "$products" \
    -Xlinker -rpath -Xlinker "$products" -Xlinker -rpath -Xlinker "$app" \
    "$(dirname "$0")/AccountMenu.swift" "$app/CodeConnect.debug.dylib" -o "$work/menu-test"
env HOME="$work/home" CFFIXED_USER_HOME="$work/home" CODECONNECT_HOME="$work/home" \
    PACKAGE_RESOURCE_BUNDLE_PATH="$products" DYLD_FRAMEWORK_PATH="$products" \
    "$work/menu-test" -CC_FIXTURE deck -CC_ACCOUNTS_WIRE '{
      "type": "accounts",
      "accounts": [
        {"id":"changed","agent":"claude","label":"Changed","signed_in":true,"provider_id":"original","facts":{"provider_id":"different","read_at":"today"}},
        {"id":"work","agent":"claude","label":"Work subscriptions","signed_in":true},
        {"agent":"codex","id":"work-codex","label":"Work","signed_in":true},
        {"agent":"grok","id":"work-grok","label":"Work","signed_in":true},
        {"agent":"qwen-code","id":"work-qwen-code","label":"Work","signed_in":true},
        {"agent":"antigravity","id":"work-antigravity","label":"Work","signed_in":true},
        {"agent":"copilot","id":"work-copilot","label":"Work","signed_in":true},
        {"agent":"hermes","id":"work-hermes","label":"Work","signed_in":true},
        {"agent":"omp","id":"work-omp","label":"Work","signed_in":true},
        {"agent":"opencode","id":"work-opencode","label":"Work","signed_in":true}
      ],
      "active": [{"agent":"grok","account_id":"work-grok"}],
      "settings": [{"agent":"claude","spread":true,"rows":[{"account_id":"changed","enabled":true},{"account_id":"work","enabled":true}]}]
    }'
