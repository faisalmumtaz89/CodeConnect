#!/usr/bin/env bash
# agents.yml's three jobs, over the list of approved agent versions: `approved.json` on the branch `agents`.
#
#   agents.sh check   which agents have a version to test, to $GITHUB_OUTPUT. AGENT and VERSION, when set, name one
#                     instead: how a version is withdrawn.
#   agents.sh test <claude|codex> <version> <previous version or ''> <ccd version>
#                     that version through that release's ccd, against a stub model API (agents-test.py)
#   agents.sh sign <private key PEM> <agent_copies.rs of the checkout>
#                     the versions CLAUDE and CODEX name (empty: kept as listed) signed into the list, with CCD the
#                     lowest ccd it is for, and pushed. Only with the key that file pins as AGENTS_KEY.
#
# check and sign run in a checkout with `origin`; check and test take GITHUB_REPOSITORY from the environment.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=version-order.sh
. "$here/version-order.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

claude_releases=https://downloads.claude.ai/claude-code-releases
codex_releases=https://github.com/openai/codex/releases/download

fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }

# The vendor's own file of <agent> <version> for <platform> (the list's name for it), written to <file> and matched
# against the checksum the vendor publishes for that release.
vendor() {
  local agent="$1" version="$2" platform="$3" file="$4" name want
  case "$agent-$platform" in
    claude-macos-aarch64) name=darwin-arm64 ;;
    claude-macos-x86_64) name=darwin-x64 ;;
    claude-linux-x86_64) name=linux-x64 ;;
    claude-linux-aarch64) name=linux-arm64 ;;
    codex-macos-aarch64) name=aarch64-apple-darwin ;;
    codex-macos-x86_64) name=x86_64-apple-darwin ;;
    codex-linux-x86_64) name=x86_64-unknown-linux-musl ;;
    codex-linux-aarch64) name=aarch64-unknown-linux-musl ;;
    *) echo "::error::no $agent build for $platform" >&2; return 1 ;;
  esac
  if [ "$agent" = claude ]; then
    fetch "$claude_releases/$version/manifest.json" "$work/manifest.json"
    want="$(jq -r --arg name "$name" '.platforms[$name].checksum' "$work/manifest.json")"
    fetch "$claude_releases/$version/$name/claude" "$file"
  else
    fetch "$codex_releases/rust-v$version/codex-package_SHA256SUMS" "$work/sums"
    name="codex-package-$name.tar.gz"
    want="$(awk -v name="$name" '$2 == name { print $1 }' "$work/sums")"
    fetch "$codex_releases/rust-v$version/$name" "$file"
  fi
  if [ "$(sha256_of "$file")" != "$want" ]; then
    echo "::error::$agent $version for $platform is not the file its vendor published (sha256 '$want')" >&2
    return 1
  fi
}

sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }

# The list's payload at <commit of the branch>, decoded.
payload_at() { git show "$1:approved.json" | jq -r .payload | openssl base64 -d -A; }

# The branch's commit in `listed`, empty while there is no branch.
read_branch() {
  local status=0
  git ls-remote --exit-code --heads origin agents > /dev/null || status=$?
  listed=""
  case "$status" in
    0) git fetch -q origin agents && listed="$(git rev-parse FETCH_HEAD)" ;;
    2) ;;
    *) echo "::error::could not ask origin for the agents branch" >&2; return 1 ;;
  esac
}

# A version is tested when the vendor's newest is past every version the list has ever named, so a withdrawn one does
# not come back by itself. Its previous version is the listed one, when that is older: a session it wrote is resumed.
check() {
  local ccd agent commit top current candidate previous version
  if [ -n "${AGENT:-}${VERSION:-}" ]; then
    case "${AGENT:-}" in claude | codex) ;; *) echo "::error::name the agent: claude or codex" >&2; exit 1 ;; esac
    valid_version "${VERSION:-}" || { echo "::error::name the version to list, as X.Y.Z" >&2; exit 1; }
  fi
  ccd="$(gh api "repos/$GITHUB_REPOSITORY/releases/latest" --jq .tag_name)"
  ccd="${ccd#v}"
  valid_version "$ccd" || { echo "::error::the latest release is '$ccd', not a version" >&2; exit 1; }
  echo "ccd=$ccd" >> "$GITHUB_OUTPUT"
  read_branch
  for agent in claude codex; do
    top="" current="" candidate="" previous=""
    if [ -n "$listed" ]; then
      current="$(payload_at "$listed" | jq -r --arg a "$agent" '.agents[$a].version // empty')"
      for commit in $(git rev-list "$listed"); do
        version="$(payload_at "$commit" | jq -r --arg a "$agent" '.agents[$a].version // empty')"
        if [ -n "$version" ] && { [ -z "$top" ] || version_strictly_newer "$version" "$top"; }; then
          top="$version"
        fi
      done
    fi
    if [ -n "${AGENT:-}${VERSION:-}" ]; then
      if [ "$agent" = "$AGENT" ]; then candidate="$VERSION"; fi
    else
      if [ "$agent" = claude ]; then
        fetch "$claude_releases/latest" "$work/newest"
        version="$(cat "$work/newest")"
      else
        version="$(gh api repos/openai/codex/releases/latest --jq .tag_name)"
        version="${version#rust-v}"
      fi
      valid_version "$version" || { echo "::error::$agent's newest is '$version', not a version" >&2; exit 1; }
      if [ -z "$top" ] || version_strictly_newer "$version" "$top"; then candidate="$version"; fi
    fi
    if [ -n "$candidate" ] && [ -n "$current" ] && version_strictly_newer "$candidate" "$current"; then
      previous="$current"
    fi
    echo "$agent: listed ${current:-none}, to test ${candidate:-none}"
    { echo "$agent=$candidate"; echo "${agent}_previous=$previous"; } >> "$GITHUB_OUTPUT"
  done
}

# The CLI of <agent> <version> for this machine, in <dir>: its path is left in `cli`.
install_cli() {
  local agent="$1" version="$2" dir="$3"
  mkdir -p "$dir"
  if [ "$agent" = claude ]; then
    vendor claude "$version" "$platform" "$dir/claude"
    chmod +x "$dir/claude"
    cli="$dir/claude"
  else
    vendor codex "$version" "$platform" "$dir/package.tar.gz"
    tar -xzf "$dir/package.tar.gz" -C "$dir"
    cli="$dir/bin/codex"
  fi
}

run_test() {
  local agent="$1" version="$2" previous="$3" ccd="$4" os archive old=""
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) platform=macos-aarch64 os=macos-universal ;;
    Linux-x86_64) platform=linux-x86_64 os=linux-x86_64 ;;
    *) echo "::error::no test runs on $(uname -s) $(uname -m)" >&2; exit 1 ;;
  esac
  mkdir "$work/release"
  for archive in "codeconnect-$ccd-$os" "codeconnect-$ccd-agent-host-$os"; do
    fetch "https://github.com/$GITHUB_REPOSITORY/releases/download/v$ccd/$archive.tar.gz" "$work/$archive.tar.gz"
    tar -xzf "$work/$archive.tar.gz" -C "$work/release"
  done
  if [ -n "$previous" ]; then
    install_cli "$agent" "$previous" "$work/previous"
    old="$cli"
  fi
  install_cli "$agent" "$version" "$work/candidate"
  python3 "$here/agents-test.py" "$agent" "$work/release/codeconnect-$ccd" "$cli" ${old:+"$old"}
}

sign() {
  local key="$1" source="$2" pinned held agent version platform entry
  : "${CCD:?}"
  pinned="$(sed -n '/^[a-z() ]*const AGENTS_KEY/,/];/p' "$source" \
    | grep -o '0x[0-9a-f][0-9a-f]' | sed 's/^0x//' | tr -d '\n')" || true
  if [ "${#pinned}" != 64 ]; then
    echo "::error::$source pins no 32-byte AGENTS_KEY"
    exit 1
  fi
  held="$(openssl pkey -in "$key" -pubout -outform DER | tail -c 32 | od -An -v -tx1 | tr -d ' \n')"
  if [ "$held" != "$pinned" ]; then
    echo "::error::the signing key is not the key ccd trusts (AGENTS_KEY); nothing was signed"
    exit 1
  fi
  openssl pkey -in "$key" -pubout -out "$work/public.pem"

  # What the list keeps is taken from it only under this key's signature.
  read_branch
  echo '{"serial": 0, "agents": {}}' > "$work/old.json"
  if [ -n "$listed" ]; then
    payload_at "$listed" > "$work/old.json"
    git show "$listed:approved.json" | jq -r .signature | openssl base64 -d -A > "$work/old.sig"
    openssl pkeyutl -verify -rawin -pubin -inkey "$work/public.pem" -in "$work/old.json" -sigfile "$work/old.sig" \
      > /dev/null || { echo "::error::the list on the agents branch is not signed by AGENTS_KEY"; exit 1; }
  fi
  jq -c --arg ccd "$CCD" '.serial += 1 | .ccd = $ccd' "$work/old.json" > "$work/payload"

  for agent in claude codex; do
    if [ "$agent" = claude ]; then version="${CLAUDE:-}"; else version="${CODEX:-}"; fi
    [ -n "$version" ] || continue
    valid_version "$version" || { echo "::error::'$version' is not a version"; exit 1; }
    entry="$(jq -cn --arg version "$version" '{version: $version, files: {}}')"
    for platform in macos-aarch64 macos-x86_64 linux-x86_64 linux-aarch64; do
      vendor "$agent" "$version" "$platform" "$work/download"
      entry="$(jq -c --arg p "$platform" --arg sha "$(sha256_of "$work/download")" '.files[$p] = {sha256: $sha}' \
        <<<"$entry")"
      rm "$work/download"
    done
    jq -c --arg a "$agent" --argjson entry "$entry" '.agents[$a] = $entry' "$work/payload" > "$work/next"
    mv "$work/next" "$work/payload"
    echo "$agent $version"
  done

  openssl pkeyutl -sign -rawin -inkey "$key" -in "$work/payload" -out "$work/sig"
  openssl pkeyutl -verify -rawin -pubin -inkey "$work/public.pem" -in "$work/payload" -sigfile "$work/sig" > /dev/null
  jq -cn --arg payload "$(openssl base64 -A -in "$work/payload")" --arg signature "$(openssl base64 -A -in "$work/sig")" \
    '{payload: $payload, signature: $signature}' > "$work/approved.json"

  # One commit on the branch, by a plain push: a list that moved meanwhile refuses it.
  local blob tree commit
  blob="$(git hash-object -w "$work/approved.json")"
  tree="$(printf '100644 blob %s\tapproved.json\n' "$blob" | git mktree)"
  commit="$(git commit-tree "$tree" ${listed:+-p "$listed"} -m "Approve agents, serial $(jq -r .serial "$work/payload")")"
  git push origin "$commit:refs/heads/agents"
}

case "${1:-}" in
  check) check ;;
  test) run_test "$2" "$3" "$4" "$5" ;;
  sign) sign "$2" "$3" ;;
  *) echo "usage: agents.sh check | test <agent> <version> <previous> <ccd> | sign <key> <agent_copies.rs>" >&2; exit 2 ;;
esac
