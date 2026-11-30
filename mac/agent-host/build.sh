#!/bin/bash
# Build the agent host, `cc-agent-host`: the native single-threaded Rust host in `mac/cc-agent-host`.
#
#   mac/agent-host/build.sh <out-dir> [<target>...]
#
# Targets are darwin-arm64, darwin-x86_64, linux-x86_64 and linux-aarch64; with none, this machine's own. Writes
# `<out-dir>/cc-agent-host-<target>` for each, `<out-dir>/cc-agent-host` (universal) when both macOS targets are
# built, and `<out-dir>/AGENT_HOST_NOTICES`.
#
# Preserves the exact artifact layout, macOS ad-hoc hardened-runtime signing with no entitlements, universal `lipo`,
# and byte-for-byte identical cross-platform `AGENT_HOST_NOTICES` expected by `mac/install.sh` and release workflows.
set -euo pipefail
export LC_ALL=C

out="${1:?usage: build.sh <out-dir> [<target>...]}"
shift
here="$(cd "$(dirname "$0")" && pwd)"
mac_dir="$(cd "$here/.." && pwd)"

case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) native=darwin-arm64 ;;
    Darwin-x86_64) native=darwin-x86_64 ;;
    Linux-x86_64) native=linux-x86_64 ;;
    Linux-aarch64) native=linux-aarch64 ;;
    *) echo "unsupported system: $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac
[ "$#" -gt 0 ] || set -- "$native"

rust_target() {
    case "$1" in
        darwin-arm64) echo aarch64-apple-darwin ;;
        darwin-x86_64) echo x86_64-apple-darwin ;;
        linux-x86_64) echo x86_64-unknown-linux-musl ;;
        linux-aarch64) echo aarch64-unknown-linux-musl ;;
        *) echo "unknown target: $1" >&2; return 1 ;;
    esac
}
if command -v sha256sum >/dev/null; then sha256="sha256sum"; else sha256="shasum -a 256"; fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$out" "$work/unsigned"

for target in "$@"; do rust_target "$target" >/dev/null; done

target_root="${CARGO_TARGET_DIR:-$mac_dir/target}"
installed_targets=""
if command -v rustup >/dev/null 2>&1; then
    installed_targets="$(rustup target list --installed 2>/dev/null || true)"
fi

for target in "$@"; do
    triple="$(rust_target "$target")"
    build_env=()
    case "$target" in
        darwin-*) build_env+=(MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}") ;;
    esac
    use_triple=1
    if [ "$target" = "$native" ]; then
        case "$target" in
            linux-*)
                # Prefer static musl whenever its Rust target and a musl C compiler (which sha2-asm's
                # build runs) are installed, as in linux-build.yml CI; build for glibc otherwise.
                if ! printf '%s\n' "$installed_targets" | grep -qx "$triple"; then
                    use_triple=0
                elif ! command -v "${triple%%-*}-linux-musl-gcc" >/dev/null 2>&1 && ! command -v musl-gcc >/dev/null 2>&1; then
                    echo "build.sh: no musl C compiler (${triple%%-*}-linux-musl-gcc or musl-gcc), so the agent host is built for glibc" >&2
                    use_triple=0
                fi
                ;;
            darwin-*)
                use_triple=0
                ;;
        esac
    fi
    if [ "$use_triple" -eq 1 ]; then
        env ${build_env[@]+"${build_env[@]}"} cargo build --release --locked --manifest-path "$mac_dir/Cargo.toml" --target "$triple" --bin cc-agent-host
        built="$target_root/$triple/release/cc-agent-host"
    else
        env ${build_env[@]+"${build_env[@]}"} cargo build --release --locked --manifest-path "$mac_dir/Cargo.toml" --bin cc-agent-host
        built="$target_root/release/cc-agent-host"
    fi
    cp "$built" "$work/unsigned/cc-agent-host-$target"
    cp "$work/unsigned/cc-agent-host-$target" "$out/cc-agent-host-$target"
    chmod 0755 "$out/cc-agent-host-$target"
done

macos=()
for target in "$@"; do
    case "$target" in darwin-*) macos+=("$out/cc-agent-host-$target") ;; esac
done
if [ -e "$work/unsigned/cc-agent-host-darwin-arm64" ] && [ -e "$work/unsigned/cc-agent-host-darwin-x86_64" ]; then
    lipo -create -output "$out/cc-agent-host" \
        "$work/unsigned/cc-agent-host-darwin-arm64" "$work/unsigned/cc-agent-host-darwin-x86_64"
    chmod 0755 "$out/cc-agent-host"
    macos+=("$out/cc-agent-host")
fi
for path in ${macos[@]+"${macos[@]}"}; do
    codesign --force --options runtime --sign - "$path"
done

# Every crate the executable links, with the licence texts it ships: the same bytes for every target.
python3 "$here/notices.py" "$mac_dir" > "$work/AGENT_HOST_NOTICES"
cp "$work/AGENT_HOST_NOTICES" "$out/AGENT_HOST_NOTICES"

for target in "$@"; do $sha256 "$out/cc-agent-host-$target"; done
[ ! -e "$out/cc-agent-host" ] || $sha256 "$out/cc-agent-host"
$sha256 "$out/AGENT_HOST_NOTICES"
