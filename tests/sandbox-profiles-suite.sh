#!/usr/bin/env bash
# Acceptance and unit tests for agent-env's unified sandbox bundle, generic stage-inputs
# runtime helper, profile catalog JSON, and 5-harness ACP sandbox wiring.
set -euo pipefail

STAGE_SCRIPT="${1:?usage: $0 <stage-inputs.sh> <bundle-dir> <catalog-json> <claude-acp-bin> <claude-bin> <agy-acp-bin>}"
BUNDLE_DIR="${2:?missing bundle-dir}"
CATALOG_JSON="${3:?missing catalog-json}"
CLAUDE_ACP_BIN="${4:?missing claude-acp-bin}"
CLAUDE_BIN="${5:?missing claude-bin}"
AGY_ACP_BIN="${6:?missing agy-acp-bin}"

fail=0
ok() { echo "  ok: $1"; }
bad() { echo "  FAIL: $1" >&2; fail=1; }
assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$2', got '$3'"; fi
}

# --- 1. Bundle structure across all 5 harnesses (claude, antigravity, omp, codex, opencode) ---
for rel in \
  agents/AGENTS.md \
  agents/policy.md \
  claude/CLAUDE.md \
  claude/settings.json \
  claude/plugin-dirs/demo-plug/.claude-plugin/plugin.json \
  claude/plugin-dirs/loose/skills/loose-skill/SKILL.md \
  antigravity/GEMINI.md \
  antigravity/plugins/demo-plug/.antigravity-plugin/plugin.json \
  antigravity/skills/loose-skill/SKILL.md \
  omp/AGENTS.md \
  codex/AGENTS.md \
  codex/marketplace/.claude-plugin/marketplace.json \
  opencode/AGENTS.md \
  opencode/skills/demo-skill/SKILL.md \
  bin/agent-policy; do
  if [ -e "$BUNDLE_DIR/$rel" ]; then
    ok "bundle contains $rel"
  else
    bad "bundle missing $rel"
  fi
done

if grep -rn '/Users/' "$BUNDLE_DIR/claude" "$BUNDLE_DIR/antigravity" "$BUNDLE_DIR/agents" >/dev/null 2>&1; then
  bad "bundle leaked /Users/ host path"
else
  ok "bundle contains zero /Users/ host paths"
fi

# --- 2. Profile catalog JSON schema ---
assert_eq "catalog schemaVersion is 1" "1" "$(jq -r '.schemaVersion' "$CATALOG_JSON")"
assert_eq "claude profile harness is claude" "claude" "$(jq -r '.profiles["claude-demo"].harness.kind' "$CATALOG_JSON")"
assert_eq "claude profile mem is 2560" "2560" "$(jq -r '.profiles["claude-demo"].runtime.mem' "$CATALOG_JSON")"
assert_eq "agy profile harness is antigravity" "antigravity" "$(jq -r '.profiles["agy-demo"].harness.kind' "$CATALOG_JSON")"
assert_eq "agy profile auth kind is ro-input-dir" "ro-input-dir" "$(jq -r '.profiles["agy-demo"].runtime.auth.kind' "$CATALOG_JSON")"
assert_eq "omp profile harness is omp" "omp" "$(jq -r '.profiles["omp-demo"].harness.kind' "$CATALOG_JSON")"
assert_eq "memory relay port is 5005" "5005" "$(jq -r '.profiles["claude-demo"].runtime.memory.vsockPort' "$CATALOG_JSON")"

# --- 3. ACP wrapper contracts ---
if grep -q 'CLAUDE_CODE_EXECUTABLE=' "$CLAUDE_ACP_BIN"; then
  ok "claude-agent-acp wrapper exports CLAUDE_CODE_EXECUTABLE to wrapped claude"
else
  bad "claude-agent-acp wrapper does not export CLAUDE_CODE_EXECUTABLE"
fi

if grep -q -- '--plugin-dir' "$CLAUDE_BIN"; then
  ok "claude wrapper injects --plugin-dir flags from plugin-dirs"
else
  bad "claude wrapper missing --plugin-dir injection"
fi

if grep -q 'unset ANTHROPIC_API_KEY' "$CLAUDE_BIN" && grep -q 'CLAUDE_CODE_ENTRYPOINT' "$CLAUDE_BIN"; then
  ok "claude wrapper unsets ANTHROPIC_API_KEY and enforces CLAUDE_CODE_ENTRYPOINT"
else
  bad "claude wrapper missing OAuth/entrypoint hygiene"
fi

if grep -q 'sandbox-stage-inputs' "$AGY_ACP_BIN" && grep -q 'AGY_CLI_FORCE_FILE_TOKEN_STORAGE' "$AGY_ACP_BIN"; then
  ok "agy-acp wrapper stages inputs and forces file token storage"
else
  bad "agy-acp wrapper missing stage-inputs or AGY_CLI_FORCE_FILE_TOKEN_STORAGE"
fi

# --- 4. Generic stage-inputs.sh runtime tests ---
tmp="$(mktemp -d)"
trap 'chmod -R u+w "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT

spec="$tmp/spec.json"
cat >"$spec" <<'JSON'
[
  {
    "from": "agy-auth",
    "to": ".gemini/antigravity-cli",
    "mode": "0600",
    "dirMode": "0700",
    "singleFileName": "oauth_creds.json",
    "stripSubdir": "antigravity-cli",
    "envOnPresent": {
      "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1"
    }
  },
  {
    "from": "google-adc.json",
    "to": "",
    "mode": "0600",
    "dirMode": "0700",
    "envOnPresent": {
      "AGY_ADC_AUTH": "true",
      "GOOGLE_APPLICATION_CREDENTIALS": "{input_path}"
    }
  }
]
JSON

# Case A: absent inputs -> clean no-op
h1="$tmp/h1" in1="$tmp/in1"
mkdir -p "$h1" "$in1"
out1="$(HOME="$h1" SANDBOX_INPUTS_DIR="$in1" SANDBOX_STAGE_SPEC="$spec" bash "$STAGE_SCRIPT" 2>&1)"
assert_eq "stage-inputs absent inputs produce no output" "" "$out1"
if [ ! -e "$h1/.gemini" ]; then ok "stage-inputs absent inputs leave HOME untouched"; else bad "unexpectedly created $h1/.gemini"; fi

# Case B: read-only dir -> writable 0600 + exports envOnPresent + preserves refreshed token on rerun
h2="$tmp/h2" in2="$tmp/in2"
mkdir -p "$h2" "$in2/agy-auth/cache"
printf '{"tok":"canary-secret"}\n' >"$in2/agy-auth/antigravity-oauth-token-unified"
printf '{"ok":true}\n' >"$in2/agy-auth/cache/onboarding.json"
chmod 0444 "$in2/agy-auth/antigravity-oauth-token-unified" "$in2/agy-auth/cache/onboarding.json"
chmod 0555 "$in2/agy-auth/cache" "$in2/agy-auth"

env2="$(HOME="$h2" SANDBOX_INPUTS_DIR="$in2" SANDBOX_STAGE_SPEC="$spec" bash -c 'source "$1"; printf "%s" "${AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-}"' _ "$STAGE_SCRIPT" 2>&1)"
case "$env2" in
  *canary-secret*) bad "stage-inputs leaked secret bytes" ;;
  *) ok "stage-inputs never prints secret bytes" ;;
esac
assert_eq "stage-inputs exports envOnPresent when sourced" "1" "$env2"
mode2="$(stat -c '%a' "$h2/.gemini/antigravity-cli/antigravity-oauth-token-unified")"
assert_eq "stage-inputs copied file mode is 600" "600" "$mode2"
if [ -f "$h2/.gemini/antigravity-cli/cache/onboarding.json" ]; then ok "stage-inputs preserves nested cache subdir"; else bad "missing nested cache/onboarding.json"; fi

# Preserve refreshed token across re-invocation
printf '{"tok":"refreshed"}\n' >"$h2/.gemini/antigravity-cli/antigravity-oauth-token-unified"
HOME="$h2" SANDBOX_INPUTS_DIR="$in2" SANDBOX_STAGE_SPEC="$spec" bash "$STAGE_SCRIPT"
assert_eq "stage-inputs preserves refreshed token on rerun" '{"tok":"refreshed"}' "$(cat "$h2/.gemini/antigravity-cli/antigravity-oauth-token-unified")"

# Case C: env-only rule with {input_path} placeholder (google-adc.json)
h3="$tmp/h3" in3="$tmp/in3"
mkdir -p "$h3" "$in3"
printf '{"type":"service_account"}\n' >"$in3/google-adc.json"
env3="$(HOME="$h3" SANDBOX_INPUTS_DIR="$in3" SANDBOX_STAGE_SPEC="$spec" bash -c 'source "$1"; printf "%s|%s" "${AGY_ADC_AUTH:-}" "${GOOGLE_APPLICATION_CREDENTIALS:-}"' _ "$STAGE_SCRIPT")"
assert_eq "stage-inputs expands {input_path} in envOnPresent" "true|$in3/google-adc.json" "$env3"

# Case D: symlink inside input is refused fail-closed
h4="$tmp/h4" in4="$tmp/in4" outside="$tmp/outside"
mkdir -p "$h4" "$in4/agy-auth"
printf 'nope\n' >"$outside"
ln -s "$outside" "$in4/agy-auth/antigravity-oauth-token-unified"
rc4=0
HOME="$h4" SANDBOX_INPUTS_DIR="$in4" SANDBOX_STAGE_SPEC="$spec" bash "$STAGE_SCRIPT" 2>/dev/null || rc4=$?
if [ "$rc4" -ne 0 ] && [ ! -e "$h4/.gemini/antigravity-cli/antigravity-oauth-token-unified" ]; then
  ok "stage-inputs refuses symlinks fail-closed"
else
  bad "stage-inputs did not refuse symlink (rc=$rc4)"
fi

# Case E: path traversal in `from` or `to` is refused fail-closed
trav_spec="$tmp/trav.json"
printf '[{"from":"../outside","to":".gemini/out"}]\n' >"$trav_spec"
rc5=0
HOME="$h4" SANDBOX_INPUTS_DIR="$in4" SANDBOX_STAGE_SPEC="$trav_spec" bash "$STAGE_SCRIPT" 2>/dev/null || rc5=$?
if [ "$rc5" -ne 0 ]; then
  ok "stage-inputs refuses path traversal in from"
else
  bad "stage-inputs did not refuse path traversal in from"
fi

# Case F: command injection via invalid envOnPresent key is refused before indirect expansion
inj_marker="$tmp/pwned"
inj_spec="$tmp/inj.json"
cat >"$inj_spec" <<JSON
[{"from":"google-adc.json","to":"","envOnPresent":{"a[\$(touch $inj_marker)]":"1"}}]
JSON
rc6=0
HOME="$h3" SANDBOX_INPUTS_DIR="$in3" SANDBOX_STAGE_SPEC="$inj_spec" bash "$STAGE_SCRIPT" 2>/dev/null || rc6=$?
if [ "$rc6" -ne 0 ] && [ ! -e "$inj_marker" ]; then
  ok "stage-inputs refuses invalid envOnPresent key without executing command"
else
  bad "stage-inputs failed envOnPresent guard (rc=$rc6, marker=$([ -e "$inj_marker" ] && echo present || echo absent))"
fi

if [ "$fail" -ne 0 ]; then
  echo "sandbox-profiles-suite: FAIL" >&2
  exit 1
fi
echo "sandbox-profiles-suite: PASS"
