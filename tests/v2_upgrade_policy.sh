#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$TMP_DIR/bin" "$TMP_DIR/profile-stable/projects/sample"
printf 'old-session-sentinel\n' >"$TMP_DIR/profile-stable/projects/sample/session.jsonl"

cat >"$TMP_DIR/fake-claude" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

self_dir="$(cd "$(dirname "$0")" && pwd)"
if [ "${1:-}" = "--version" ]; then
  touch "$self_dir/version-probed"
  printf '2.1.354 (Claude Code)\n'
  exit 0
fi

env | sort >"$self_dir/fake-claude.env"
printf '%s\n' "$@" >"$self_dir/fake-claude.args"
touch "$self_dir/fake-claude.started"
EOF
chmod +x "$TMP_DIR/fake-claude"

cat >"$TMP_DIR/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

args="$*"
printf 'probe\n' >>"$(dirname "$0")/probes"
if printf '%s' "$args" | grep -Eq '(^| )-6( |$)'; then
  exit 7
fi
if printf '%s' "$args" | grep -q '/cdn-cgi/trace'; then
  printf 'h=api.anthropic.com\n'
  printf 'ip=%s\n' "${FAKE_EXIT_IP:-203.0.113.10}"
  printf 'visit_scheme=https\n'
  exit 0
fi
if printf '%s' "$args" | grep -Eq 'https://(ipinfo.io/ip|api.ipify.org)'; then
  printf '%s\n' "${FAKE_EXIT_IP:-203.0.113.10}"
  exit 0
fi
if printf '%s' "$args" | grep -q 'https://api.anthropic.com/'; then
  {
    printf '* CONNECT api.anthropic.com:443 HTTP/1.1\n'
    printf '* CONNECT tunnel established\n'
    printf '* SSL certificate verify ok.\n'
    printf '*  issuer: C=US; O=Google Trust Services; CN=WE1\n'
  } >&2
  exit 0
fi
if printf '%s' "$args" | grep -q 'https://platform.claude.com/'; then
  {
    printf '* CONNECT platform.claude.com:443 HTTP/1.1\n'
    printf '* CONNECT tunnel established\n'
    printf '* SSL certificate verify ok.\n'
    printf '*  issuer: C=US; O=Let'\''s Encrypt; CN=YE1\n'
  } >&2
  exit 0
fi
exit 1
EOF
chmod +x "$TMP_DIR/bin/curl"

cat >"$TMP_DIR/profile-stable/settings.json" <<'EOF'
{
  "model": "fable",
  "disableAgentView": true,
  "disableRemoteControl": true,
  "disableDeepLinkRegistration": "disable",
  "disableAllHooks": true,
  "disableWorkflows": true,
  "env": {
    "DISABLE_UPDATES": "1",
    "CLAUDE_CODE_DISABLE_AGENT_VIEW": "1",
    "CLAUDE_CODE_DISABLE_CRON": "1",
    "CLAUDE_CODE_DISABLE_BG_EXIT_HANDOFF": "1",
    "CLAUDE_DISABLE_ADOPT": "1",
    "CLAUDE_CODE_DISABLE_WORKFLOWS": "1",
    "CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS": "0",
    "CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH": "1",
    "CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS": "3"
  }
}
EOF
printf 'fake ca\n' >"$TMP_DIR/cert.pem"

if command -v shasum >/dev/null 2>&1; then
  client_sha="$(shasum -a 256 "$TMP_DIR/fake-claude" | awk '{print $1}')"
else
  client_sha="$(sha256sum "$TMP_DIR/fake-claude" | awk '{print $1}')"
fi

cat >"$TMP_DIR/config.json" <<EOF
{
  "command": "$TMP_DIR/fake-claude",
  "config_dir": "$TMP_DIR/profile-stable",
  "allowed_ips": ["203.0.113.10"],
  "client_version": "2.1.354",
  "client_sha256": "$client_sha",
  "require_unpinned_model": false
}
EOF

run_guard() {
  PATH="$TMP_DIR/bin:$PATH" \
    CLAUDE_GUARD_CONFIG="$TMP_DIR/config.json" \
    CLAUDE_GUARD_CA_CERT="$TMP_DIR/cert.pem" \
    CLAUDE_GUARD_ASSUME_YES=1 \
    CLAUDE_GUARD_WATCHDOG=0 \
    "$ROOT_DIR/bin/claude-guard" "$@"
}

# Use the real installer output, including its pre-manifest format.
# shellcheck source=scripts/lib/entrypoint-manifest.sh
. "$ROOT_DIR/scripts/lib/entrypoint-manifest.sh"
guard="$ROOT_DIR/bin/claude-guard"
shim_body "$guard" >"$TMP_DIR/entry"
legacy_shim_body "$guard" >"$TMP_DIR/legacy"
chmod +x "$TMP_DIR/entry" "$TMP_DIR/legacy"
ln -s "$guard" "$TMP_DIR/linked-guard"
ln -s entry "$TMP_DIR/linked-entry"
ln -s fake-claude "$TMP_DIR/linked-client"
cp "$TMP_DIR/config.json" "$TMP_DIR/original.json"
for executable in "$guard" "$TMP_DIR/linked-guard" "$TMP_DIR/entry" "$TMP_DIR/legacy" "$TMP_DIR/linked-entry"; do
  jq --arg file "$executable" '.command=$file | del(.client_sha256,.client_version)' \
    "$TMP_DIR/original.json" >"$TMP_DIR/config.json"
  code=0
  run_guard --precheck-only >"$TMP_DIR/recursive.out" 2>&1 || code=$?
  if [ "$code" != 2 ] || ! grep -q '递归' "$TMP_DIR/recursive.out" || [ -e "$TMP_DIR/bin/probes" ]; then
    printf 'recursive client must be rejected before any probe: %s (exit %s)\n' "$executable" "$code" >&2
    exit 1
  fi
done
jq --arg file "$TMP_DIR/linked-client" '.command=$file' "$TMP_DIR/original.json" >"$TMP_DIR/config.json"
run_guard --precheck-only >"$TMP_DIR/linked-client.out" 2>&1
test -s "$TMP_DIR/bin/probes"
rm "$TMP_DIR/version-probed"
mv "$TMP_DIR/original.json" "$TMP_DIR/config.json"

cp "$TMP_DIR/config.json" "$TMP_DIR/verified.json"
jq '.client_sha256 = ("0" * 64)' "$TMP_DIR/verified.json" >"$TMP_DIR/config.json"
code=0
run_guard --precheck-only >"$TMP_DIR/unverified.out" 2>&1 || code=$?
if [ "$code" != 12 ] || [ -e "$TMP_DIR/version-probed" ]; then
  printf 'hash mismatch must reject the client before executing --version\n' >&2
  exit 1
fi
mv "$TMP_DIR/verified.json" "$TMP_DIR/config.json"
run_guard --model claude-opus-5-6 --resume previous-session >"$TMP_DIR/launch.out" 2>&1
test -e "$TMP_DIR/version-probed"
printf '%s\n' --model claude-opus-5-6 --resume previous-session >"$TMP_DIR/expected.args"
tail -n 4 "$TMP_DIR/fake-claude.args" | cmp - "$TMP_DIR/expected.args"
run_guard --precheck-only --desktop >"$TMP_DIR/desktop.out" 2>&1
grep -qx "CLAUDE_CONFIG_DIR=$TMP_DIR/profile-stable" "$TMP_DIR/fake-claude.env"
grep -qx -- '--settings' "$TMP_DIR/fake-claude.args"
grep -qx "$TMP_DIR/profile-stable/settings.json" "$TMP_DIR/fake-claude.args"
grep -qx 'old-session-sentinel' "$TMP_DIR/profile-stable/projects/sample/session.jsonl"

# A custom exec wrapper is not a known shim. Stop its second Guard invocation
# before it can even read a config, while allowing a separate child process.
printf '#!/usr/bin/env bash\nexec "%s" --version\n' "$guard" >"$TMP_DIR/forwarder"
chmod +x "$TMP_DIR/forwarder"
jq --arg file "$TMP_DIR/forwarder" '.command=$file | del(.client_sha256,.client_version)' \
  "$TMP_DIR/config.json" >"$TMP_DIR/forwarder.json"
code=0
PATH="$TMP_DIR/bin:$PATH" CLAUDE_GUARD_CONFIG="$TMP_DIR/forwarder.json" \
  CLAUDE_GUARD_CA_CERT="$TMP_DIR/cert.pem" CLAUDE_GUARD_ASSUME_YES=1 CLAUDE_GUARD_WATCHDOG=0 \
  "$guard" >"$TMP_DIR/reentry.out" 2>&1 || code=$?
if [ "$code" != 2 ] || ! grep -q '递归' "$TMP_DIR/reentry.out"; then
  printf 'same-process exec chain must not re-enter Guard\n' >&2
  exit 1
fi
CLAUDE_GUARD_LAUNCH_PID="$$" "$guard" --version >/dev/null

jq '.require_unpinned_model = true' "$TMP_DIR/config.json" \
  >"$TMP_DIR/config.unpinned.json"
mv "$TMP_DIR/config.unpinned.json" "$TMP_DIR/config.json"
if run_guard --precheck-only >"$TMP_DIR/pinned-model.out" 2>&1; then
  printf 'opt-in unpinned-model policy unexpectedly passed\n' >&2
  exit 1
fi
grep -q '固定 model' "$TMP_DIR/pinned-model.out"
jq '.require_unpinned_model = false' "$TMP_DIR/config.json" \
  >"$TMP_DIR/config.continuity.json"
mv "$TMP_DIR/config.continuity.json" "$TMP_DIR/config.json"

rm -f "$TMP_DIR/fake-claude.started"
jq '.allowed_ips = ["198.51.100.20"]' "$TMP_DIR/config.json" \
  >"$TMP_DIR/config.bad-ip.json"
mv "$TMP_DIR/config.bad-ip.json" "$TMP_DIR/config.json"
if printf 'unsafe\n' | run_guard \
  >"$TMP_DIR/unsafe.out" 2>&1; then
  printf 'unsafe override unexpectedly passed\n' >&2
  exit 1
fi
grep -q '不提供 unsafe 绕过' "$TMP_DIR/unsafe.out"
if [ -e "$TMP_DIR/fake-claude.started" ]; then
  printf 'unsafe override started the client\n' >&2
  exit 1
fi

printf 'v2 continuity policy ok\n'
