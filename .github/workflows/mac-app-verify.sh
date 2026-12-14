#!/usr/bin/env bash
# The Mac app's .dmg, checked as Sparkle and Gatekeeper will check it, each check beside the must-fail that shows it
# can fail: a check that passes everything certifies nothing.
#
#   mac-app-verify.sh <CodeConnect-X.Y.Z.dmg> <appcast.xml> [notarized]
#
# S1: the SUPublicEDKey baked into the app inside the .dmg verifies the .dmg's Sparkle signature (sign_update's,
#     in the feed's enclosure). A wrong key here would strand every install, so it is checked against the built app, never
#     against the secret. Must-fail: a copy of the .dmg with one byte changed, and a throwaway key, are refused.
# S2: the app passes `codesign --verify --deep --strict`; with `notarized` (the release job), Gatekeeper says
#     "Notarized Developer ID" and the .dmg's staple validates. Must-fail: a copy of the app with one byte of its
#     executable changed fails codesign.
#     With `notarized`, each helper the app installs is signed as itself (`identifier "ccd"` …) by the app's own
#     team's Developer ID: macOS keeps a permission a user granted ccd against that identity, identifier included.
#     Must-fail: the app's codeconnect, checked as ccd, is refused.
#     The app can start: every @rpath library its executable loads resolves, through the executable's own LC_RPATHs,
#     to a file inside the app, as dyld resolves it at launch. Must-fail: a copy without that rpath is refused.
#     The agent host the app installs is signed with the hardened runtime and carries no entitlements: it needs none,
#     and any widens what it may do. Must-fail: a copy signed with an entitlement, and one signed without the hardened
#     runtime, are refused.
# S3: the app claims the keychain group it shares with the iPhone app (its team's com.codeconnect.shared, alone),
#     carries the Developer ID provisioning profile for its App ID that allows it, and runs: macOS kills an app that
#     claims the group without such a profile at launch. A copy of the app runs for 3 seconds with an empty
#     environment (no secret of the release step), then is stopped. Must-fail: a copy signed without the group, a
#     copy without the profile, and a copy signed ad hoc with the group are refused.
#
# OPENSSL names an OpenSSL 3 or later (Ed25519 with -rawin); its version is printed.
set -euo pipefail
dmg=$1
item=$2
notarized=${3:-}
openssl=${OPENSSL:-openssl}
work=$(mktemp -d)
mnt="$work/mnt"
cleanup() {
  hdiutil detach -quiet "$mnt" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

"$openssl" version
# One byte of a file, inverted, in a copy.
changed() { cp -R "$1" "$2" && python3 -c 'import sys; p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[len(b)//2]^=0xFF; open(p,"wb").write(b)' "$3"; }

hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mnt" "$dmg"
app="$mnt/CodeConnect.app"

echo "== S1: the app's own key verifies the .dmg"
key=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$app/Contents/Info.plist")
signature=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$item")
[ -n "$key" ] && [ -n "$signature" ] || { echo "::error::no SUPublicEDKey in the app, or no edSignature in $item"; exit 1; }
# An Ed25519 public key in DER: the algorithm's fixed prefix, then the key's 32 bytes.
der() { { printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'; base64 --decode <<<"$1"; } > "$2"; }
der "$key" "$work/app.pub"
base64 --decode <<<"$signature" > "$work/dmg.sig"
verifies() { "$openssl" pkeyutl -verify -pubin -keyform DER -inkey "$1" -rawin -in "$2" -sigfile "$work/dmg.sig" >/dev/null 2>&1; }
verifies "$work/app.pub" "$dmg" || { echo "::error::S1: the app's SUPublicEDKey does not verify the .dmg's signature"; exit 1; }
echo "S1: verified with the app's key $key"
changed "$dmg" "$work/changed.dmg" "$work/changed.dmg"
if verifies "$work/app.pub" "$work/changed.dmg"; then echo "::error::S1 must-fail: a changed .dmg verified"; exit 1; fi
"$openssl" genpkey -algorithm ed25519 -outform DER -out "$work/other.key"
"$openssl" pkey -inform DER -in "$work/other.key" -pubout -outform DER -out "$work/other.pub"
if verifies "$work/other.pub" "$dmg"; then echo "::error::S1 must-fail: another key verified the .dmg"; exit 1; fi
echo "S1 must-fail: a changed .dmg and another key are both refused"

echo "== S2: what Gatekeeper accepts"
codesign --verify --deep --strict --verbose=2 "$app"
changed "$app" "$work/changed.app" "$work/changed.app/Contents/MacOS/CodeConnect"
if codesign --verify --deep --strict "$work/changed.app" 2>/dev/null; then echo "::error::S2 must-fail: a changed app passed codesign"; exit 1; fi
echo "S2 must-fail: a changed app fails codesign"
# resolves <app>: every @rpath library of its executable is a file inside it, through the executable's LC_RPATHs.
resolves() {
  local exe="$1/Contents/MacOS/CodeConnect" rpaths lib r found
  rpaths=$(otool -l "$exe" | awk '/cmd LC_RPATH/ {f=1} f && $1 == "path" {print $2; f=0}')
  for lib in $(otool -L "$exe" | awk 'NR > 1 && $1 ~ /^@rpath\// {print $1}'); do
    found=
    for r in $rpaths; do
      r=${r//@executable_path/$1/Contents/MacOS}
      r=${r//@loader_path/$1/Contents/MacOS}
      case $r in "$1"/*) [ -e "$r/${lib#@rpath/}" ] && found=1 ;; esac
    done
    [ -n "$found" ] || { echo "$lib does not resolve inside the app"; return 1; }
  done
}
resolves "$app" || { echo "::error::S2: the app cannot start: a library it loads is not found inside it"; exit 1; }
cp -R "$app" "$work/norpath.app"
install_name_tool -delete_rpath @executable_path/../Frameworks "$work/norpath.app/Contents/MacOS/CodeConnect"
if resolves "$work/norpath.app" >/dev/null; then echo "::error::S2 must-fail: an app without its rpath passed"; exit 1; fi
echo "S2: every library the app loads is inside it; must-fail: a copy without its rpath is refused"
entitled="$(cd "$(dirname "$0")/../.." && pwd)/mac/agent-host/entitled.sh"
host="$app/Contents/Helpers/cc-agent-host"
"$entitled" "$host" || { echo "::error::S2: the app's agent host is not signed with the hardened runtime and no entitlements"; exit 1; }
/usr/libexec/PlistBuddy -c 'Add :com.apple.security.cs.allow-jit bool true' "$work/wider.plist" >/dev/null
cp "$host" "$work/wider"
codesign --force --options runtime --entitlements "$work/wider.plist" --sign - "$work/wider"
if "$entitled" "$work/wider" 2>/dev/null; then echo "::error::S2 must-fail: an agent host with an entitlement passed"; exit 1; fi
cp "$host" "$work/noruntime"
codesign --force --sign - "$work/noruntime"
if "$entitled" "$work/noruntime" 2>/dev/null; then echo "::error::S2 must-fail: an agent host without the hardened runtime passed"; exit 1; fi
echo "S2: the agent host is signed with the hardened runtime and no entitlements; must-fail: one with an entitlement, and one without the hardened runtime, are refused"
team=$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')
if [ "$notarized" = notarized ]; then
  verdict=$(spctl -a -t exec -vv "$app" 2>&1)
  echo "$verdict"
  grep -q "source=Notarized Developer ID" <<<"$verdict" || { echo "::error::S2: Gatekeeper did not accept the app as Notarized Developer ID"; exit 1; }
  xcrun stapler validate "$dmg"
  signed_as() {
    codesign --verify --strict --all-architectures -R="identifier \"$1\" and anchor apple generic \
      and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
      and certificate leaf[subject.OU] = \"$team\"" "$2"
  }
  for name in ccd codeconnect cc-agent-host; do
    signed_as "$name" "$app/Contents/Helpers/$name" || { echo "::error::S2: the app's $name is not signed as $name by team $team"; exit 1; }
  done
  if signed_as ccd "$app/Contents/Helpers/codeconnect" 2>/dev/null; then echo "::error::S2 must-fail: codeconnect passed as ccd"; exit 1; fi
  echo "S2: each helper the app installs is signed as itself by team $team; must-fail: codeconnect checked as ccd is refused"
fi

echo "== S3: the keychain group the app shares with the iPhone app"
group="$team.com.codeconnect.shared"
# claims <app>: its signature claims the shared group, and no other.
claims() { [ "$(codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -extract keychain-access-groups json -o - - 2>/dev/null)" = "[\"$group\"]" ]; }
# allowed <app>: it carries a Developer ID provisioning profile (for every Mac, no device list) for its own App ID.
allowed() {
  local profile="$1/Contents/embedded.provisionprofile" decoded="$work/profile.plist" id
  [ -f "$profile" ] && security cms -D -i "$profile" > "$decoded" 2>/dev/null || return 1
  id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist")
  [ "$(/usr/libexec/PlistBuddy -c 'Print :ProvisionsAllDevices' "$decoded" 2>/dev/null)" = true ] &&
    [ "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$decoded" 2>/dev/null)" = "$team.$id" ]
}
# launches <app>: its executable is still running 3 seconds after it starts. macOS kills an app whose restricted
# entitlements no profile allows before it runs a line; one that is allowed is stopped here. It starts with no
# environment but a home and a path: the release steps that run this hold signing secrets in theirs.
launches() {
  local pid status
  env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$1/Contents/MacOS/CodeConnect" >/dev/null 2>&1 &
  pid=$!
  sleep 3
  if kill -0 "$pid" 2>/dev/null; then
    kill -9 "$pid"
    wait "$pid" 2>/dev/null || true
    return 0
  fi
  status=0
  wait "$pid" || status=$?
  echo "the app exited with status $status at launch"
  return 1
}
claims "$app" || { echo "::error::S3: the app does not claim the keychain group $group"; exit 1; }
allowed "$app" || { echo "::error::S3: the app carries no Developer ID provisioning profile for its App ID"; exit 1; }
# A copy runs, never the app on the image: what it starts would keep the image from being detached.
cp -R "$app" "$work/run.app"
launches "$work/run.app" || { echo "::error::S3: macOS did not let the app run"; exit 1; }
cp -R "$app" "$work/unclaimed.app"
codesign --force --sign - "$work/unclaimed.app" 2>/dev/null
if claims "$work/unclaimed.app"; then echo "::error::S3 must-fail: an app signed without the group passed"; exit 1; fi
cp -R "$app" "$work/noprofile.app"
rm "$work/noprofile.app/Contents/embedded.provisionprofile"
if allowed "$work/noprofile.app"; then echo "::error::S3 must-fail: an app without its profile passed"; exit 1; fi
cp -R "$app" "$work/adhoc.app"
codesign --force --sign - --preserve-metadata=entitlements "$work/adhoc.app" 2>/dev/null
if launches "$work/adhoc.app"; then echo "::error::S3 must-fail: an app signed ad hoc with the group ran"; exit 1; fi
echo "S3: the app claims $group, carries its Developer ID profile and runs; must-fail: an app without the group, one without the profile, and one signed ad hoc with the group are refused"
echo "S1, S2 and S3 passed"
