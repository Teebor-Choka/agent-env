#!/usr/bin/env bash
# Suite for modules/home/antigravity-plugin-lib.nix, home.agentPlugins.antigravity and
# home.swePlugin ("antigravity" target). Runs inside the Nix sandbox (checks.<sys>.antigravity-plugins)
# and optionally runs `agy plugin validate --strict` when `agy` is available on PATH (E2E_AGY).
set -euo pipefail

DIR_PLUGIN=${1:?usage: antigravity-plugins-suite.sh <dir-plugin> <skills-plugin> <meta-json>}
SKILLS_PLUGIN=${2:?}
META_JSON=${3:?}

fail=0
ok() {
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: expected $2, got $3"
    fail=1
  fi
}

# --- dir-mode plugin closure ---
ok "dir: manifest uses antigravity schema" '"https://antigravity.google/schemas/v1/plugin.json"' \
  "$(jq -c '."$schema"' "$DIR_PLUGIN/.antigravity-plugin/plugin.json")"
ok "dir: fallback version merged from .claude-plugin/plugin.json" '"1.2.3"' \
  "$(jq -c '.version' "$DIR_PLUGIN/.antigravity-plugin/plugin.json")"
ok "dir: fallback description merged from .claude-plugin/plugin.json" '"Demo plugin"' \
  "$(jq -c '.description' "$DIR_PLUGIN/.antigravity-plugin/plugin.json")"
ok "dir: author sanitized to allowed schema keys only" '{"name":"Team","url":"https://example.com"}' \
  "$(jq -cS '.author' "$DIR_PLUGIN/.antigravity-plugin/plugin.json")"
ok "dir: no .claude-plugin dir copied" 0 "$(test -e "$DIR_PLUGIN/.claude-plugin" && echo 1 || echo 0)"
ok "dir: no commands dir copied" 0 "$(test -e "$DIR_PLUGIN/commands" && echo 1 || echo 0)"
ok "dir: no hooks/hooks.json copied" 0 "$(test -e "$DIR_PLUGIN/hooks/hooks.json" && echo 1 || echo 0)"
ok "dir: no output-styles dir copied" 0 "$(test -e "$DIR_PLUGIN/output-styles" && echo 1 || echo 0)"
ok "dir: no root AGENTS.md copied" 0 "$(test -e "$DIR_PLUGIN/AGENTS.md" && echo 1 || echo 0)"

# --- command -> skill conversion + collision preservation ---
ok "dir: command converted to skill with disable-model-invocation" 1 \
  "$(grep -c '^disable-model-invocation: true$' "$DIR_PLUGIN/skills/fix/SKILL.md")"
ok "dir: command skill has matching name" 1 "$(grep -c '^name: fix$' "$DIR_PLUGIN/skills/fix/SKILL.md")"
ok "dir: command without description gets default description" 1 \
  "$(grep -c '^description: ' "$DIR_PLUGIN/skills/bare/SKILL.md")"
ok "dir: existing skill is NOT clobbered by same-named command" 1 \
  "$(grep -c 'Original demo body.' "$DIR_PLUGIN/skills/demo/SKILL.md")"

# --- agent frontmatter translation ---
ok "dir: reasoning tier mapped to model: pro" 1 "$(grep -c '^model: pro$' "$DIR_PLUGIN/agents/reviewer.md")"
ok "dir: light tier mapped to model: flash_lite" 1 "$(grep -c '^model: flash_lite$' "$DIR_PLUGIN/agents/watcher.md")"
ok "dir: execution tier mapped to model: flash" 1 "$(grep -c '^model: flash$' "$DIR_PLUGIN/agents/builder.md")"
ok "dir: explicit model preserved over tier" 1 "$(grep -c '^model: inherit$' "$DIR_PLUGIN/agents/explicit.md")"
ok "dir: tier key removed from translated agents" 0 "$(grep -c '^tier:' "$DIR_PLUGIN"/agents/*.md | awk -F: '{s+=$2} END{print s+0}')"
ok "dir: CSV tools mapped to YAML list with read_file only (Grep/Glob dropped)" 1 \
  "$(grep -c '^  - read_file$' "$DIR_PLUGIN/agents/reviewer.md")"
ok "dir: Grep/Glob dropped from tools" 0 "$(grep -cE 'Grep|Glob' "$DIR_PLUGIN/agents/reviewer.md" || true)"
ok "dir: Claude mcp__* tool dropped and inheritMcp: true added" '0 1' \
  "$(grep -c 'mcp__' "$DIR_PLUGIN/agents/reviewer.md" || true) $(grep -c '^inheritMcp: true$' "$DIR_PLUGIN/agents/reviewer.md" || true)"
ok "dir: Bash/Edit/Write/WebSearch/Agent mapped on builder" 5 \
  "$(grep -cE '^  - (read_file|run_command|edit_file|write_file|search_web)$' "$DIR_PLUGIN/agents/builder.md")"
ok "dir: YAML list tools preserved and mapped on watcher" 2 \
  "$(grep -cE '^  - (run_command|read_file)$' "$DIR_PLUGIN/agents/watcher.md")"

# --- root hooks.json ---
ok "dir: root hooks.json rendered with run_command matcher" '"run_command"' \
  "$(jq -c '.demo.PreToolUse[0].matcher' "$DIR_PLUGIN/hooks.json")"
ok "dir: SessionStart rendered as flat array" 'true' \
  "$(jq -c '.demo.SessionStart | type == "array" and (.[0] | has("command"))' "$DIR_PLUGIN/hooks.json")"

# --- skills-mode plugin closure ---
ok "skills-mode: manifest has schema and name" '{"$schema":"https://antigravity.google/schemas/v1/plugin.json","name":"solo"}' \
  "$(jq -cS '{("$schema"): ."$schema", name}' "$SKILLS_PLUGIN/.antigravity-plugin/plugin.json")"
ok "skills-mode: skill linked under skills/<name>/SKILL.md" 1 \
  "$(test -r "$SKILLS_PLUGIN/skills/solo/SKILL.md" && echo 1 || echo 0)"
ok "skills-mode: no hooks.json generated" 0 "$(test -e "$SKILLS_PLUGIN/hooks.json" && echo 1 || echo 0)"

# --- module option gating (evaluated outside sandbox) ---
ok "agentPlugins.antigravity=false writes no .gemini/ files" '[]' "$(jq -c '.offFiles' "$META_JSON")"
ok "agentPlugins.antigravity=true links every non-excluded plugin" \
  '[".gemini/config/plugins/bundle",".gemini/config/plugins/multi",".gemini/config/plugins/solo",".gemini/config/plugins/unversioned"]' \
  "$(jq -c '.onFiles' "$META_JSON")"
ok "swePlugin without antigravity adds nothing to antigravityPlugins" '{}' "$(jq -c '.sweOff' "$META_JSON")"
ok "swePlugin with antigravity registers swe-workflows" 'true' \
  "$(jq -c '.sweOn | has("swe-workflows")' "$META_JSON")"

# --- optional live validator check when agy is on PATH ---
agy_bin=${E2E_AGY:-$(command -v agy || true)}
if [ -n "$agy_bin" ]; then
  if "$agy_bin" plugin validate --strict "$DIR_PLUGIN" >/dev/null 2>&1; then
    echo "ok   agy plugin validate --strict passes on dir-mode fixture"
  else
    echo "FAIL agy plugin validate --strict failed on dir-mode fixture"
    "$agy_bin" plugin validate --strict "$DIR_PLUGIN" || true
    fail=1
  fi
  if "$agy_bin" plugin validate --strict "$SKILLS_PLUGIN" >/dev/null 2>&1; then
    echo "ok   agy plugin validate --strict passes on skills-mode fixture"
  else
    echo "FAIL agy plugin validate --strict failed on skills-mode fixture"
    "$agy_bin" plugin validate --strict "$SKILLS_PLUGIN" || true
    fail=1
  fi
fi

exit "$fail"
