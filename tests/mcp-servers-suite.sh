#!/usr/bin/env bash
# Suite for agentic.mcpServers, agentic.memory, and sandbox.mcpServers: verifies persistent-host
# activation merges (Claude + Antigravity), ephemeral guest declarative configs (Claude, OpenCode,
# Codex), sandbox guest configs, env-var secret indirection, and token-refresh helper behavior.
set -euo pipefail

CLAUDE_ACT=${1:?usage: mcp-servers-suite.sh <claude-act> <agy-act> <guest-claude> <guest-opencode> <guest-codex> <sandbox-claude> <sandbox-codex> <refresh-bin>}
AGY_ACT=${2:?missing agy-act}
GUEST_CLAUDE=${3:?missing guest-claude}
GUEST_OPENCODE=${4:?missing guest-opencode}
GUEST_CODEX=${5:?missing guest-codex}
SANDBOX_CLAUDE=${6:?missing sandbox-claude}
SANDBOX_CODEX=${7:?missing sandbox-codex}
REFRESH_BIN=${8:?missing refresh-bin}

fail=0
ok() {
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: expected $2, got $3" >&2
    fail=1
  fi
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 1. Persistent host Claude activation: merges declared http+stdio servers while preserving existing state
h_cl="$tmp/claude-host"
mkdir -p "$h_cl"
cat >"$h_cl/.claude.json" <<'EOF'
{"userID":"u-1","mcpServers":{"keep-me":{"type":"stdio","command":"keep","args":[]}}}
EOF
HOME="$h_cl" DRY_RUN_CMD="" bash "$CLAUDE_ACT"
ok "claude host: preserves userID" '"u-1"' "$(jq -c '.userID' "$h_cl/.claude.json")"
ok "claude host: preserves unrelated server" '"keep"' "$(jq -c '.mcpServers["keep-me"].command' "$h_cl/.claude.json")"
ok "claude host: registers agent-memory http with env ref" \
  '{"headers":{"Authorization":"Bearer ${MEMORY_TOKEN}"},"type":"http","url":"https://memory.example.internal/mcp"}' \
  "$(jq -cS '.mcpServers["agent-memory"]' "$h_cl/.claude.json")"
ok "claude host: registers custom stdio server" \
  '{"args":["--flag"],"command":"custom-mcp","env":{"MODE":"ro"},"type":"stdio"}' \
  "$(jq -cS '.mcpServers["custom-stdio"]' "$h_cl/.claude.json")"

# Idempotency (same inode on 2nd run)
ino1=$(stat -c %i "$h_cl/.claude.json" 2>/dev/null || stat -f %i "$h_cl/.claude.json")
HOME="$h_cl" DRY_RUN_CMD="" bash "$CLAUDE_ACT"
ino2=$(stat -c %i "$h_cl/.claude.json" 2>/dev/null || stat -f %i "$h_cl/.claude.json")
ok "claude host: idempotent (inode unchanged)" "$ino1" "$ino2"

# Missing ~/.claude.json is skipped cleanly (never creates partial state)
h_cl_miss="$tmp/claude-missing"
mkdir -p "$h_cl_miss"
HOME="$h_cl_miss" DRY_RUN_CMD="" bash "$CLAUDE_ACT"
ok "claude host: skips missing ~/.claude.json" "absent" "$( [ -e "$h_cl_miss/.claude.json" ] && echo present || echo absent )"

# Symlinked ~/.claude.json is never clobbered
h_cl_sym="$tmp/claude-sym"
mkdir -p "$h_cl_sym"
echo '{"untouched":true}' >"$h_cl_sym/real.json"
ln -s "$h_cl_sym/real.json" "$h_cl_sym/.claude.json"
HOME="$h_cl_sym" DRY_RUN_CMD="" bash "$CLAUDE_ACT"
ok "claude host: skips symlink" '{"untouched":true}' "$(jq -cS . "$h_cl_sym/real.json")"

# 2. Antigravity activation: creates on missing, merges on existing, idempotent, skips symlinks
h_agy="$tmp/agy-missing"
mkdir -p "$h_agy"
HOME="$h_agy" DRY_RUN_CMD="" bash "$AGY_ACT"
ok "agy: creates mcp_config.json with agent-memory" \
  '{"headers":{"Authorization":"Bearer ${MEMORY_TOKEN}"},"url":"https://memory.example.internal/mcp"}' \
  "$(jq -cS '.mcpServers["agent-memory"]' "$h_agy/.gemini/config/mcp_config.json")"

h_agy_ex="$tmp/agy-existing"
mkdir -p "$h_agy_ex/.gemini/config"
echo '{"otherKey":1,"mcpServers":{"codebase-memory-mcp":{"command":"codebase-memory-mcp","args":[]}}}' \
  >"$h_agy_ex/.gemini/config/mcp_config.json"
HOME="$h_agy_ex" DRY_RUN_CMD="" bash "$AGY_ACT"
ok "agy: preserves existing codebase-memory-mcp" \
  '"codebase-memory-mcp"' \
  "$(jq -c '.mcpServers["codebase-memory-mcp"].command' "$h_agy_ex/.gemini/config/mcp_config.json")"
ok "agy: preserves otherKey" '1' "$(jq -c '.otherKey' "$h_agy_ex/.gemini/config/mcp_config.json")"
ino3=$(stat -c %i "$h_agy_ex/.gemini/config/mcp_config.json" 2>/dev/null || stat -f %i "$h_agy_ex/.gemini/config/mcp_config.json")
HOME="$h_agy_ex" DRY_RUN_CMD="" bash "$AGY_ACT"
ino4=$(stat -c %i "$h_agy_ex/.gemini/config/mcp_config.json" 2>/dev/null || stat -f %i "$h_agy_ex/.gemini/config/mcp_config.json")
ok "agy: idempotent (inode unchanged)" "$ino3" "$ino4"

# 3. Ephemeral guest declarative renders (Claude, OpenCode, Codex) preserve codebase-memory-mcp and add agent-memory
ok "guest claude: keeps codebase-memory-mcp" '"codebase-memory-mcp"' "$(jq -c '.mcpServers["codebase-memory-mcp"].command' "$GUEST_CLAUDE")"
ok "guest claude: adds agent-memory" '"https://memory.example.internal/mcp"' "$(jq -c '.mcpServers["agent-memory"].url' "$GUEST_CLAUDE")"
ok "guest opencode: keeps codebase-memory-mcp" '"local"' "$(jq -c '.mcp["codebase-memory-mcp"].type' "$GUEST_OPENCODE")"
ok "guest opencode: adds agent-memory remote with {env:...}" \
  '{"headers":{"Authorization":"Bearer {env:MEMORY_TOKEN}"},"type":"remote","url":"https://memory.example.internal/mcp"}' \
  "$(jq -cS '.mcp["agent-memory"]' "$GUEST_OPENCODE")"
grep -q '\[mcp_servers\.agent-memory\]' "$GUEST_CODEX" && codex_hdr=yes || codex_hdr=no
grep -q 'bearer_token_env_var = "MEMORY_TOKEN"' "$GUEST_CODEX" && codex_tok=yes || codex_tok=no
ok "guest codex: renders [mcp_servers.agent-memory]" "yes" "$codex_hdr"
ok "guest codex: renders bearer_token_env_var" "yes" "$codex_tok"

# 4. Sandbox module declarative renders
ok "sandbox claude: keeps codebase-memory-mcp" '"codebase-memory-mcp"' "$(jq -c '.mcpServers["codebase-memory-mcp"].command' "$SANDBOX_CLAUDE")"
ok "sandbox claude: adds agent-memory" '"https://memory.example.internal/mcp"' "$(jq -c '.mcpServers["agent-memory"].url' "$SANDBOX_CLAUDE")"
grep -q 'url = "https://memory.example.internal/mcp"' "$SANDBOX_CODEX" && sb_codex=yes || sb_codex=no
ok "sandbox codex: adds agent-memory url" "yes" "$sb_codex"

# 5. Token refresh helper binary executes pluggable tokenCommand
ok "memory-refresh-token: runs configured command" "fresh-test-token" "$("$REFRESH_BIN")"

exit "$fail"
