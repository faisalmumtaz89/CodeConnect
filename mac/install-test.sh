#!/bin/bash
# mac/install.sh against stand-in builds, in a throwaway tree and home.
#
#   mac/install-test.sh
#
# The stand-in `cargo build` writes small scripts where real Cargo would put the
# binaries, asking real `cargo metadata` where that is, so every way Cargo can be
# told to build elsewhere is covered without a release build: the default
# `target`, an absolute CARGO_TARGET_DIR with a space in it, a relative one, and
# `build.target-dir` in the Cargo config of the folder it is run from. A build that leaves a binary out must fail
# the install and leave every installed file exactly as it was: same bytes, same
# inode, and no staging folder behind.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
REAL_CARGO="$(command -v cargo)"
export REAL_CARGO
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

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
mkdir -p "$target/release"
for name in "${bins[@]}"; do
    if [ "$name" = "${FIXTURE_MISSING:-}" ]; then rm -f "$target/release/$name"; continue; fi
    printf '#!/bin/sh\necho "%s %s"\n' "$name" "$FIXTURE_VERSION" > "$target/release/$name"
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
mkdir -p "$1"
printf '#!/bin/sh\necho "cc-agent-host %s"\n' "$FIXTURE_VERSION" > "$1/cc-agent-host-fixture"
chmod 0755 "$1/cc-agent-host-fixture"
echo "notices $FIXTURE_VERSION" > "$1/AGENT_HOST_NOTICES"
EOF
printf '#!/bin/sh\n"$1" >/dev/null\n' > "$tree/agent-host/check.sh"
chmod 0755 "$tree/agent-host/build.sh" "$tree/agent-host/check.sh"

failed=0
fail() { echo "FAIL $case: $*" >&2; failed=1; }
names="codeconnect ccd cc-agent-host AGENT_HOST_NOTICES"
snapshot() { for name in $names; do ls -i "$store/bin/$name" | awk '{ print $1 }'; cat "$store/bin/$name"; done; }

install() {
    (cd "$from" && env HOME="$work/home" PATH="$work/stand-in:$PATH" CODECONNECT_HOME="$store" "$@" \
        "$tree/install.sh") > "$work/$case.log" 2>&1
}

for case in default absolute relative configured; do
    store="$work/store-$case"
    from="$work"
    rm -rf "$tree/target" "$tree/.cargo" "$work/built elsewhere" "$work/relative"
    target_env=()
    case "$case" in
        absolute) target_env=(CARGO_TARGET_DIR="$work/built elsewhere") ;;
        relative) target_env=(CARGO_TARGET_DIR=relative) ;;
        configured) from="$tree"; mkdir -p "$tree/.cargo"; printf '[build]\ntarget-dir = "configured"\n' > "$tree/.cargo/config.toml" ;;
    esac
    install FIXTURE_VERSION=v1 ${target_env[@]+"${target_env[@]}"} || { fail "install exited $?"; cat "$work/$case.log" >&2; continue; }
    for name in codeconnect ccd cc-agent-host; do
        said="$("$store/bin/$name" --version)"
        [ "$said" = "$name v1" ] || fail "$name said '$said'"
    done
    [ "$(cat "$store/bin/AGENT_HOST_NOTICES")" = "notices v1" ] || fail "AGENT_HOST_NOTICES not installed"
    [ "$(ls -A "$store/bin" | sort | tr '\n' ' ')" = "AGENT_HOST_NOTICES cc-agent-host ccd codeconnect " ] ||
        fail "bin holds: $(ls -A "$store/bin" | tr '\n' ' ')"
done
rm -rf "$tree/.cargo"
from="$work"

for missing in codeconnect ccd; do
    case="missing-$missing"
    store="$work/store-$case"
    install FIXTURE_VERSION=v1 || { fail "first install exited $?"; continue; }
    before="$(snapshot)"
    if install FIXTURE_VERSION=v2 FIXTURE_MISSING="$missing"; then
        fail "install succeeded without $missing"
    fi
    [ "$(snapshot 2>&1)" = "$before" ] || fail "installed files changed: $(ls -A "$store/bin" | tr '\n' ' ')"
    [ "$(ls -A "$store/bin" | sort | tr '\n' ' ')" = "AGENT_HOST_NOTICES cc-agent-host ccd codeconnect " ] ||
        fail "bin holds: $(ls -A "$store/bin" | tr '\n' ' ')"
done

[ "$failed" -eq 0 ] || exit 1
echo "install.sh: default, absolute, relative and configured target folders install; a missing binary changes nothing"
