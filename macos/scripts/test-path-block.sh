#!/bin/sh
# Builds PathBlock with its tests and runs them: the Mac app has no test target, so this is its check.
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -o "$out/path-block-tests" "$here/../CodeConnect/Install/PathBlock.swift" "$here/path-block-tests/main.swift"
"$out/path-block-tests"
