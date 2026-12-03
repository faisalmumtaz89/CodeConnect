#!/bin/bash
# mac/install.sh against stand-in builds, in a throwaway tree, home and Cargo home.
#
#   mac/install-test.sh
#
# The stand-in `cargo build` writes small scripts where real Cargo would put the
# binaries, asking real `cargo metadata` where that is, and the stand-in agent
# host build finds its binary the way mac/agent-host/build.sh does. So every way
# Cargo can be told to build elsewhere is covered without a release build: the
# default `target`, an absolute CARGO_TARGET_DIR with a space in it, a relative
# one, and `build.target-dir` in the Cargo config of the folder it is run from.
# Each install replaces an earlier one with new files. A build that leaves a
# binary out, or builds one that does not run, must fail the install and leave
# every installed file exactly as it was: same bytes and same inode.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
REAL_CARGO="$(command -v cargo)"
export REAL_CARGO
export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
unset CARGO_TARGET_DIR CARGO_BUILD_TARGET_DIR CARGO_BUILD_TARGET
work="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$work"' EXIT
export CARGO_HOME="$work/cargo-home" FIXTURE_WORK="$work"

mkdir -p "$work/stand-in"
cat > "$work/stand-in/cargo" <<'EOF'
#!/bin/bash
set -euo pipefail
[ "$1" = build ] || exec "$REAL_CARGO" "$@"
bins=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --manifest-path) manifest="$2"; shift ;;
        --bin) bins+=("$2"); shift ;;
    esac
    shift
done
target="$("$REAL_CARGO" metadata --no-deps --format-version 1 --manifest-path "$manifest" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["target_directory"])')"
case "$target" in
    "$FIXTURE_WORK"/*) ;;
    *) echo "stand-in cargo: $target is outside the test's folder" >&2; exit 1 ;;
esac
mkdir -p "$target/release"
for name in "${bins[@]}"; do
    if [ "$name" = "${FIXTURE_MISSING:-}" ]; then rm -f "$target/release/$name"; continue; fi
    status=0
    [ "$name" != "${FIXTURE_BROKEN:-}" ] || status=1
    printf '#!/bin/sh\necho "%s %s"\nexit %s\n' "$name" "$FIXTURE_VERSION" "$status" > "$target/release/$name"
    chmod 0755 "$target/release/$name"
done
EOF
chmod 0755 "$work/stand-in/cargo"

tree="$work/mac tree"
mkdir -p "$tree/agent-host" "$tree/src"
cp "$here/install.sh" "$tree/install.sh"
printf '[package]\nname = "fixture"\nversion = "0.0.0"\nedition = "2021"\n' > "$tree/Cargo.toml"
: > "$tree/src/main.rs"
cat > "$tree/agent-host/build.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
mac_dir="$(cd "$(dirname "$0")/.." && pwd)"
cargo build --release --manifest-path "$mac_dir/Cargo.toml" --bin cc-agent-host
mkdir -p "$1"
cp "${CARGO_TARGET_DIR:-$mac_dir/target}/release/cc-agent-host" "$1/cc-agent-host-fixture"
echo "notices $FIXTURE_VERSION" > "$1/AGENT_HOST_NOTICES"
EOF
printf '#!/bin/sh\nexec "$1"\n' > "$tree/agent-host/check.sh"
chmod 0755 "$tree/agent-host/build.sh" "$tree/agent-host/check.sh"

failed=0
fail() { echo "FAIL $case: $*" >&2; failed=1; }
names="codeconnect ccd cc-agent-host AGENT_HOST_NOTICES"
snapshot() { for name in $names; do ls -i "$store/bin/$name"; cat "$store/bin/$name"; done; }
listing() { ls -A "$1" | LC_ALL=C sort | tr '\n' ' '; }

install() {
    (cd "$from" && env HOME="$work/home" PATH="$work/stand-in:$PATH" CODECONNECT_HOME="$store" "$@" \
        "$tree/install.sh") > "$work/$case.log" 2>&1
}

for case in default absolute relative configured; do
    store="$work/store-$case"
    from="$work"
    rm -rf "$tree/target" "$tree/.cargo" "$tree/configured" "$work/built elsewhere" "$work/relative"
    target_env=()
    case "$case" in
        default) built="$tree/target" ;;
        absolute) built="$work/built elsewhere"; target_env=(CARGO_TARGET_DIR="$built") ;;
        relative) built="$work/relative"; target_env=(CARGO_TARGET_DIR=relative) ;;
        configured) built="$tree/configured"; from="$tree"; mkdir -p "$tree/.cargo"
            printf '[build]\ntarget-dir = "configured"\n' > "$tree/.cargo/config.toml" ;;
    esac
    install FIXTURE_VERSION=v1 ${target_env[@]+"${target_env[@]}"} || { fail "first install exited $?"; cat "$work/$case.log" >&2; continue; }
    before="$(snapshot)"
    install FIXTURE_VERSION=v2 ${target_env[@]+"${target_env[@]}"} || { fail "install exited $?"; cat "$work/$case.log" >&2; continue; }
    for name in codeconnect ccd cc-agent-host; do
        said="$("$store/bin/$name" --version)"
        [ "$said" = "$name v2" ] || fail "$name said '$said'"
        [ "$(cat "$built/release/$name")" = "$(cat "$store/bin/$name")" ] || fail "$name not installed from $built"
        [ "$(ls -i "$store/bin/$name")" != "$(echo "$before" | grep -F "/bin/$name")" ] || fail "$name kept its inode"
    done
    [ "$(cat "$store/bin/AGENT_HOST_NOTICES")" = "notices v2" ] || fail "AGENT_HOST_NOTICES not installed"
    [ "$(listing "$store")" = "bin " ] || fail "store holds: $(listing "$store")"
    [ "$(listing "$store/bin")" = "AGENT_HOST_NOTICES cc-agent-host ccd codeconnect " ] || fail "bin holds: $(listing "$store/bin")"
done
rm -rf "$tree/.cargo"
from="$work"

for case in missing-codeconnect missing-ccd missing-cc-agent-host broken-codeconnect broken-ccd broken-cc-agent-host; do
    store="$work/store-$case"
    install FIXTURE_VERSION=v1 || { fail "first install exited $?"; continue; }
    before="$(snapshot)"
    fault="${case%%-*}"
    name="${case#*-}"
    if [ "$fault" = missing ]; then fault_env=(FIXTURE_MISSING="$name"); else fault_env=(FIXTURE_BROKEN="$name"); fi
    if install FIXTURE_VERSION=v2 "${fault_env[@]}"; then
        fail "install succeeded"
    fi
    [ "$(snapshot 2>&1)" = "$before" ] || fail "installed files changed"
    [ "$(listing "$store")" = "bin " ] || fail "store holds: $(listing "$store")"
    [ "$(listing "$store/bin")" = "AGENT_HOST_NOTICES cc-agent-host ccd codeconnect " ] || fail "bin holds: $(listing "$store/bin")"
done

[ "$failed" -eq 0 ] || exit 1
echo "install.sh: default, absolute, relative and configured target folders install; a missing or broken binary changes nothing"
