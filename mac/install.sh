#!/bin/bash
# Build and install the CodeConnect Mac binaries into ~/.codeconnect/bin.
#
# Every file is staged in a folder inside the bin folder, checked there, and only
# then renamed over the installed one, so a build that fails or leaves a binary
# out changes nothing installed. The rename is not cosmetic either. macOS caches
# a binary's ad-hoc code signature against its inode; overwriting an installed
# binary in place leaves the cached signature pointing at different bytes, and
# the kernel then SIGKILLs every subsequent exec with no diagnostic at all
# (observed: exit 137, no output). Replacing the inode avoids it, and the
# re-sign makes it explicit.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
prefix="${CODECONNECT_HOME:-$HOME/.codeconnect}"
bin="$prefix/bin"
# Wherever Cargo builds: CARGO_TARGET_DIR, a Cargo config's `build.target-dir`,
# or `target` beside the workspace. Exported, absolute, so the agent host's build
# writes to the same place.
CARGO_TARGET_DIR="$(cargo metadata --no-deps --format-version 1 --manifest-path "$here/Cargo.toml" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["target_directory"])')"
export CARGO_TARGET_DIR

echo "building release binaries…"
# Named explicitly rather than building the whole workspace, which also builds
# binaries that never ship (demo-daemon, push-relay): no reason for
# `./install.sh` to spend LTO on them.
cargo build --release --manifest-path "$here/Cargo.toml" \
    --bin codeconnect --bin ccd

echo "building the agent host…"
# ccd runs it from beside itself for every Claude run started from the app. Its
# build compiles it with cargo and signs a macOS executable with the
# entitlements it needs, so it is installed as built, never re-signed here.
mkdir -p "$bin"
stage="$(mktemp -d "$bin/.install.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
"$here/agent-host/build.sh" "$stage"
mv "$stage"/cc-agent-host-* "$stage/cc-agent-host"
"$here/agent-host/check.sh" "$stage/cc-agent-host" >/dev/null || {
    echo "built cc-agent-host does not run" >&2
    exit 1
}

for binary in codeconnect ccd; do
    cp "$CARGO_TARGET_DIR/release/$binary" "$stage/$binary"
    codesign --force --sign - "$stage/$binary" 2>/dev/null || true
    "$stage/$binary" --version </dev/null >/dev/null || {
        echo "built $binary does not run" >&2
        exit 1
    }
done
for name in codeconnect ccd cc-agent-host AGENT_HOST_NOTICES; do
    mv -f "$stage/$name" "$bin/$name"
done

echo "installed to $bin"
echo


# **The restart is part of the install, not advice at the bottom of it.**
#
# This script used to end with "already installed? \`codeconnect daemon
# restart\` picks up these binaries" — and twice in one day the binaries were
# rebuilt, that line went unread, and the running daemon quietly stayed on
# yesterday's build while every visible sign said the deploy had happened.
# A deploy step a human has to remember is a deploy step that silently does
# not happen. Sessions survive the restart by architecture: ccd is never a
# session's parent, and the soak harness kills it mid-session to prove the
# log comes back gap-free.
# Gated on the service's file — the plist, or on Linux the systemd user unit —
# not on running the binary: the kernel can refuse the freshly signed inode
# exactly once (observed: Abort trap: 6 on the first exec, healthy ever after),
# and a file test cannot be refused. The same transient gets one
# settle-and-retry around the restart itself.
if [ -f "$HOME/Library/LaunchAgents/com.codeconnect.ccd.plist" ] \
    || [ -f "$HOME/.config/systemd/user/com.codeconnect.ccd.service" ]; then
    echo "restarting the daemon onto these binaries…"
    "$bin/codeconnect" daemon restart || { sleep 1; "$bin/codeconnect" daemon restart; }
else
    echo "next:"
    echo "  export PATH=\"$bin:\$PATH\""
    echo "  codeconnect daemon install   # start the daemon now and at login (restarts on crash)"
    echo "  codeconnect pair            # QR code to pair the phone"
fi
