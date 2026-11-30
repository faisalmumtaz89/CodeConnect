#!/bin/bash
# The agent host's tests, run against a built executable.
#
#   mac/agent-host/test.sh <executable>
#
# Runs the Bun test suite (`test/`) against `CC_AGENT_HOST=<executable>`. Uses
# `CC_TEST_BUN` if set, otherwise `bun` from PATH (or `/usr/local/bun/bin/bun`),
# and if none is installed fetches the SHA-256-pinned Bun listed in SOURCES into
# a temporary folder so bare CI runners work without preinstalled Bun.
set -euo pipefail
executable="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
here="$(cd "$(dirname "$0")" && pwd)"

work=""
cleanup() { [ -z "$work" ] || rm -rf "$work"; }
trap cleanup EXIT

case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) zip=bun-darwin-aarch64 ;;
    Darwin-x86_64) zip=bun-darwin-x64 ;;
    Linux-x86_64) zip=bun-linux-x64 ;;
    Linux-aarch64) zip=bun-linux-aarch64 ;;
    *) echo "unsupported system: $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac
pinned_ver="$(awk -v n="$zip" '$1 == n { print $2 }' "$here/SOURCES")"

bun_bin="${CC_TEST_BUN:-}"
if [ -n "$bun_bin" ]; then
    if [[ "$bun_bin" != */* ]]; then
        bun_bin="$(command -v "$bun_bin")"
    fi
    bun_bin="$(cd "$(dirname "$bun_bin")" && pwd)/$(basename "$bun_bin")"
else
    for cand in "$(command -v bun 2>/dev/null || true)" /usr/local/bun/bin/bun; do
        if [ -n "$cand" ] && [ -x "$cand" ] && [ "$("$cand" --version 2>/dev/null || true)" = "$pinned_ver" ]; then
            bun_bin="$(cd "$(dirname "$cand")" && pwd)/$(basename "$cand")"
            break
        fi
    done
fi
if [ -z "$bun_bin" ]; then
    if command -v sha256sum >/dev/null; then sha256="sha256sum"; else sha256="shasum -a 256"; fi
    work="$(mktemp -d)"
    read -r url sum < <(awk -v n="$zip" '$1 == n { print $3, $4 }' "$here/SOURCES") || true
    [ -n "$sum" ] || { echo "SOURCES pins no $zip" >&2; exit 1; }
    curl -fsSL --connect-timeout 30 --retry 3 -o "$work/$(basename "$url")" "$url"
    if [ "$($sha256 "$work/$(basename "$url")" | cut -d' ' -f1)" != "$sum" ]; then
        echo "$zip: $url does not match its pinned SHA-256" >&2
        exit 1
    fi
    unzip -q "$work/$zip.zip" -d "$work/bun"
    bun_bin="$work/bun/$zip/bun"
fi

cd "$here"
CC_AGENT_HOST="$executable" CC_TEST_BUN="$bun_bin" "$bun_bin" test ./test/
