#!/bin/bash
# run.sh KEYCHAIN [PROFILE]: the probe app, Developer ID signed from KEYCHAIN with the hardened runtime, run as
#   A  no entitlements
#   B  keychain-access-groups only, no profile (the entitlements file PB-1 adds)
#   D  what Xcode signs beside a profile (application-identifier, team-identifier, the group), no profile
#   C  D's entitlements with PROFILE embedded (only when PROFILE is given)
#   E  B's entitlements, signed ad hoc (as the Mac app's Debug configuration signs)
# For each: the signed entitlements, the exit status (137 = killed at launch) and what AMFI logged.
set -u
keychain=$1
profile=${2:-}
work=$(mktemp -d)
group=2XL2264MC8.com.codeconnect.shared

sw_vers
security find-certificate -c "Developer ID Application" -p "$keychain" \
  | openssl x509 -noout -subject -serial -enddate
swiftc -O "$(dirname "$0")/main.swift" -o "$work/probe" || exit 1

plist() { # plist FILE KEY TYPE VALUE ...
  local file=$1; shift
  while [ $# -gt 0 ]; do /usr/libexec/PlistBuddy -c "Add :$1 $2 $3" "$file" >/dev/null; shift 3; done
}
plist "$work/B.plist" keychain-access-groups array "" keychain-access-groups:0 string "$group"
plist "$work/D.plist" com.apple.application-identifier string 2XL2264MC8.com.codeconnect.mac \
  com.apple.developer.team-identifier string 2XL2264MC8 \
  keychain-access-groups array "" keychain-access-groups:0 string "$group"
cp "$work/D.plist" "$work/C.plist"

probe() { # probe NAME [ENTITLEMENTS] [PROFILE]
  local app="$work/$1/Probe.app" start status
  mkdir -p "$app/Contents/MacOS"
  cp "$work/probe" "$app/Contents/MacOS/Probe"
  plist "$app/Contents/Info.plist" CFBundleIdentifier string com.codeconnect.mac CFBundleExecutable string Probe \
    CFBundlePackageType string APPL CFBundleVersion string 1 CFBundleShortVersionString string 1.0
  [ -n "${3:-}" ] && cp "$3" "$app/Contents/embedded.provisionprofile"
  codesign --force --options runtime --keychain "$keychain" --sign "${SIGN:-Developer ID Application}" \
    ${2:+--entitlements "$2"} "$app" || return
  echo "== $1: entitlements signed"
  codesign -d --entitlements - "$app" 2>&1 | grep -v '^Executable='
  [ -n "${3:-}" ] && echo "profile embedded: $(ls "$app/Contents/embedded.provisionprofile")"
  start=$(date '+%Y-%m-%d %H:%M:%S')
  "$app/Contents/MacOS/Probe"
  status=$?
  echo "== $1: exit $status"
  sleep 2
  log show --style compact --start "$start" \
    --predicate 'process == "amfid" OR sender == "AppleMobileFileIntegrity" OR process == "taskgated-helper"' \
    | grep -v '^Timestamp' | grep -v 'SecTrustCopyAppleTrustAnchors\|unable to accelerate\|_process_matches_constraint' | tail -12
}

probe A
probe B "$work/B.plist"
probe D "$work/D.plist"
SIGN=- probe E "$work/B.plist"
if [ -n "$profile" ]; then
  echo "== the profile's entitlements, team and certificate serials"
  security cms -D -i "$profile" > "$work/profile.plist"
  plutil -extract Entitlements xml1 -o - "$work/profile.plist" | plutil -p -
  plutil -extract TeamIdentifier xml1 -o - "$work/profile.plist" | plutil -p -
  n=0
  while plutil -extract "DeveloperCertificates.$n" raw -o - "$work/profile.plist" > "$work/cert.b64" 2>/dev/null; do
    base64 --decode -i "$work/cert.b64" | openssl x509 -inform DER -noout -subject -serial
    n=$((n + 1))
  done
  probe C "$work/C.plist" "$profile"
fi
rm -rf "$work"
