#!/bin/bash
# Whether an agent host executable runs on this machine as it is signed.
#
#   mac/agent-host/check.sh <executable>
#
# Starts `<executable> --usage <child>` against a minimal POSIX sh stand-in that
# answers `initialize` and `get_usage` over stdio, proving the signed binary
# executes here, spawns a child process, exchanges framed JSON over pipes, and
# prints the filtered usage object unchanged.
set -euo pipefail
executable="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat > "$work/child" <<'EOF'
#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"subtype":"initialize"'*)
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"req_1","response":{}}}\n'
      ;;
    *'"subtype":"get_usage"'*)
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"req_2","response":{"rate_limits_available":true,"subscription_type":"pro","rate_limits":{}}}}\n'
      exit 0
      ;;
  esac
done
EOF
chmod 0755 "$work/child"
said="$(cd "$work" && "$executable" --usage "$work/child")"
expected='{"available":true,"plan":"pro","windows":[]}'
if [ "$said" != "$expected" ]; then
  echo "$executable did not run here as it is signed: it said '$said'" >&2
  exit 1
fi
echo "$executable runs here: it started a child and read its answer"
