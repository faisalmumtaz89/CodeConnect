#!/bin/bash
# Whether a macOS agent host is signed with the hardened runtime and carries no entitlements, in every
# architecture's signature. It needs none (it runs no JIT), and any entitlement widens what the signed executable
# may do. An empty list carries none: the Developer ID export of the app re-signs the code inside it with one. An
# executable codesign cannot read is refused, never taken for one that carries none.
#
#   mac/agent-host/entitled.sh <executable>
set -euo pipefail
executable="$1"
for arch in $(lipo -archs "$executable"); do
  if ! signature="$(codesign --display --verbose=2 --arch "$arch" "$executable" 2>&1)"; then
    echo "$executable ($arch) is not signed: $signature" >&2
    exit 1
  fi
  if ! grep -qE '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$signature"; then
    echo "$executable ($arch) is not signed with the hardened runtime" >&2
    exit 1
  fi
  carried="$(codesign --display --entitlements - --xml --arch "$arch" "$executable" 2>/dev/null)"
  if grep -q '<key>' <<<"$carried"; then
    echo "$executable ($arch) carries entitlements, and needs none: $carried" >&2
    exit 1
  fi
done
echo "$executable is signed with the hardened runtime and carries no entitlements in $(lipo -archs "$executable")"
