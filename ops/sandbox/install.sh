#!/bin/bash
# Installs ccd, the codeconnect wrapper it starts Codex with, and cc-agent-host.
# Run as root with versions alongside, e.g. sudo ./install.sh 0.19.70 ubuntu
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=ops/sandbox/versions
. ./versions
version=${1:?expected release version}
account=${2:?expected sandbox account}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $(uname -m) == x86_64 ]]
getent passwd "$account" >/dev/null
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -yqq --no-install-recommends bash ca-certificates curl git openssh-client openssl xz-utils build-essential procps
apt-get clean
usermod -s /bin/bash "$account"

work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
cd "$work"
fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }

# Ed25519 SubjectPublicKeyInfo prefix followed by update_install.rs RELEASE_KEY.
printf '%b' "$(echo 302a300506032b6570032100a2c1a50e98fe9b40b7bd426ce3f5ff156b2d6eee5321a8d73c0caf836536f4bd | sed 's/../\\x&/g')" \
  | openssl pkey -inform DER -pubin -out public.pem
base="https://github.com/faisalmumtaz89/CodeConnect/releases/download/v$version"
dir="codeconnect-$version"
for suffix in '' -agent-host; do
  archive="$dir$suffix-linux-x86_64.tar.gz"
  for file in "$archive" "$archive.sha256" "$archive.sha256.sig"; do
    fetch "$base/$file" "$file"
  done
  openssl pkeyutl -verify -rawin -pubin -inkey public.pem \
    -in "$archive.sha256" -sigfile "$archive.sha256.sig"
  sha256sum "$archive" | cmp - "$archive.sha256"
  tar -xzf "$archive"
done
install -m755 "$dir/ccd" "$dir/codeconnect" "$dir/cc-agent-host" /usr/local/bin/
install -Dm644 -t /usr/local/share/doc/codeconnect "$dir/LICENSE" "$dir/AGENT_HOST_NOTICES"

# Keep provider-installed npm packages out of the release toolchain.
export PATH=/usr/local/bin:$PATH
fetch "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-x64.tar.xz" node.tar.xz
echo "$NODE_SHA256  node.tar.xz" | sha256sum -c -
mkdir -p /opt/node
tar -xJf node.tar.xz --strip-components=1 -C /opt/node
export PATH=/opt/node/bin:$PATH
npm install --cache "$work/npm" --global --prefix /opt/node --no-audit --no-fund \
  "@anthropic-ai/claude-code@$CLAUDE_VERSION" "@openai/codex@$CODEX_VERSION" "pnpm@$PNPM_VERSION"
ln -sfn -t /usr/local/bin /opt/node/bin/*
fetch "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz" uv.tar.gz
echo "$UV_SHA256  uv.tar.gz" | sha256sum -c -
tar -xzf uv.tar.gz
install -m755 uv-x86_64-unknown-linux-gnu/uv{,x} /usr/local/bin/

# Rustup and the registry must be writable by the session account.
fetch "https://static.rust-lang.org/rustup/archive/$RUSTUP_VERSION/x86_64-unknown-linux-gnu/rustup-init" rustup-init
echo "$RUSTUP_SHA256  rustup-init" | sha256sum -c -
chmod 711 "$work"
chmod 755 rustup-init
cd /
runuser -u "$account" -- "$work/rustup-init" -y --no-modify-path --profile minimal \
  --default-toolchain "$RUST_VERSION"
cat > /etc/profile.d/codeconnect.sh <<'PROFILE'
export PATH="/usr/local/bin:$HOME/.cargo/bin:$PATH"
PROFILE
