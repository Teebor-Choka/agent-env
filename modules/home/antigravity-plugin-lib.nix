# modules/home/antigravity-plugin-lib.nix
# Build an Antigravity-native plugin closure from a normalized marketplace plugin or a dir-mode
# plugin package (such as swe-workflows). Produces a directory that passes `agy plugin validate`:
#   - `.antigravity-plugin/plugin.json` matching https://antigravity.google/schemas/v1/plugin.json
#   - `skills/<name>/SKILL.md` (including converted `commands/*.md` with disable-model-invocation)
#   - `agents/*.md` with Antigravity YAML frontmatter (list `tools` with Antigravity tool names,
#     `tier` mapped to `model`)
#   - `<plugin-root>/hooks.json` rendered from `hooks/manifest.json` via antigravity-adapter.mjs
#   - other-tool manifests/files (.claude-plugin, .codex-plugin, hooks/hooks.json, commands/,
#     output-styles/, root plugin.json/AGENTS.md) omitted so validation emits no multi-tool warnings.
#
# No IFD: when `src` is a derivation (e.g., pkgs.swe-workflows-plugin) and metadata/hooks were not
# pre-evaluated from a flake source tree, fallback metadata and hooks/manifest.json are read at
# build time inside the derivation.
{ lib, pkgs }:
let
  pluginsLib = import ./agent-plugins-lib.nix { inherit lib; };
  hooksLib = import ./agent-hooks-lib.nix {
    inherit lib;
    plugins = pluginsLib;
  };

  sanitizeAuthor =
    author:
    if builtins.isString author then
      author
    else if builtins.isAttrs author then
      lib.filterAttrs (
        k: v:
        builtins.elem k [
          "name"
          "email"
          "url"
        ]
        && builtins.isString v
      ) author
    else
      null;

  # Python build helper: translates Claude-style agents/*.md frontmatter, converts commands/*.md
  # into skills/<name>/SKILL.md, merges fallback plugin metadata, and renders hooks/manifest.json
  # when not already rendered by Nix. Stdlib only (no PyYAML dependency).
  transformScript = pkgs.writeText "antigravity-plugin-transform.py" ''
    import json
    import os
    import re
    import shlex
    import sys

    TIER_TO_MODEL = {
        "light": "flash_lite",
        "execution": "flash",
        "reasoning": "pro",
    }
    TOOL_MAP = {
        "Read": "read_file",
        "Edit": "edit_file",
        "MultiEdit": "edit_file",
        "Write": "write_file",
        "Bash": "run_command",
        "WebFetch": "search_web",
        "WebSearch": "search_web",
        "Agent": "invoke_subagent",
        "AskUserQuestion": "ask_question",
        "SendMessage": "send_message",
        "ScheduleWakeup": "schedule",
        "CronCreate": "schedule",
        # Grep/Glob have no separate CLI tool name in Antigravity; drop rather than widening to run_command.
        "Grep": None,
        "Glob": None,
    }
    HOOK_EVENTS = {
        "session.start": "SessionStart",
        "prompt.submit": "PreInvocation",
        "tool.before": "PreToolUse",
        "tool.after": "PostToolUse",
        "stop": "Stop",
    }
    HOOK_TOOLS = {
        "shell": "run_command",
        "file.read": "read_file",
        "file.edit": "edit_file|write_file",
        "agent.spawn": "invoke_subagent",
        "ask.user": "ask_question",
        "message.send": "send_message",
        "wake.schedule": "schedule",
        "file.search": None,
    }
    GROUPED_EVENTS = {"PreToolUse", "PostToolUse"}
    TOOL_EVENTS = {"tool.before", "tool.after"}

    def split_frontmatter(text):
        if not text.startswith("---\n"):
            return None, text
        end = text.find("\n---\n", 4)
        if end < 0:
            if text.endswith("\n---"):
                end = len(text) - 4
                return text[4:end], ""
            return None, text
        return text[4:end], text[end + 5:]

    def parse_simple_fm(fm):
        entries = []
        lines = fm.splitlines()
        i = 0
        while i < len(lines):
            line = lines[i]
            m = re.match(r"^([A-Za-z0-9_-]+):[ \t]*(.*)$", line)
            if not m:
                i += 1
                continue
            key, val = m.group(1), m.group(2)
            extra = []
            i += 1
            while i < len(lines) and (lines[i].startswith(" ") or lines[i].startswith("\t") or lines[i] == ""):
                extra.append(lines[i])
                i += 1
            entries.append((key, val, extra))
        return entries

    def map_tools(val, extra):
        raw = []
        if val.startswith("[") and val.endswith("]"):
            raw = [t.strip().strip("'\"") for t in val[1:-1].split(",") if t.strip()]
        elif val:
            raw = [t.strip().strip("'\"") for t in val.split(",") if t.strip()]
        else:
            for l in extra:
                s = l.strip()
                if s.startswith("- "):
                    raw.append(s[2:].strip().strip("'\""))
        mapped = []
        saw_mcp = False
        for t in raw:
            if t.startswith("mcp__"):
                saw_mcp = True
                continue
            if t in TOOL_MAP:
                target = TOOL_MAP[t]
                if target and target not in mapped:
                    mapped.append(target)
            elif t and t not in mapped:
                mapped.append(t)
        return mapped, saw_mcp

    def render_fm(entries):
        out = ["---"]
        for key, val, extra in entries:
            if isinstance(val, list):
                out.append(f"{key}:")
                for item in val:
                    out.append(f"  - {item}")
            else:
                out.append(f"{key}: {val}" if val != "" else f"{key}:")
                out.extend(extra)
        out.append("---")
        return "\n".join(out) + "\n"

    def transform_agent(src_path, dst_path):
        with open(src_path, "r", encoding="utf-8") as f:
            text = f.read()
        fm, body = split_frontmatter(text)
        if fm is None:
            os.makedirs(os.path.dirname(dst_path), exist_ok=True)
            with open(dst_path, "w", encoding="utf-8") as f:
                f.write(text)
            return
        entries = parse_simple_fm(fm)
        has_model = any(k == "model" for k, _, _ in entries)
        has_inherit_mcp = any(k == "inheritMcp" for k, _, _ in entries)
        saw_mcp = False
        new_entries = []
        for k, v, extra in entries:
            if k == "tier":
                if not has_model:
                    model = TIER_TO_MODEL.get(v.strip().strip("'\""), "inherit")
                    new_entries.append(("model", model, []))
                    has_model = True
            elif k == "tools":
                tools, mcp_used = map_tools(v, extra)
                saw_mcp = saw_mcp or mcp_used
                if tools:
                    new_entries.append(("tools", tools, []))
            else:
                new_entries.append((k, v, extra))
        if saw_mcp and not has_inherit_mcp:
            new_entries.append(("inheritMcp", "true", []))
        os.makedirs(os.path.dirname(dst_path), exist_ok=True)
        with open(dst_path, "w", encoding="utf-8") as f:
            f.write(render_fm(new_entries))
            f.write(body)

    def convert_command(src_path, skills_dir, stem):
        skill_dir = os.path.join(skills_dir, stem)
        skill_md = os.path.join(skill_dir, "SKILL.md")
        if os.path.exists(skill_md):
            return
        with open(src_path, "r", encoding="utf-8") as f:
            text = f.read()
        fm, body = split_frontmatter(text)
        entries = parse_simple_fm(fm) if fm is not None else []
        keys = {k for k, _, _ in entries}
        out_entries = [("name", stem, [])]
        if "description" not in keys:
            out_entries.append(("description", f'"Run /{stem} command"', []))
        for k, v, extra in entries:
            if k == "name":
                continue
            out_entries.append((k, v, extra))
        if "disable-model-invocation" not in keys:
            out_entries.append(("disable-model-invocation", "true", []))
        os.makedirs(skill_dir, exist_ok=True)
        with open(skill_md, "w", encoding="utf-8") as f:
            f.write(render_fm(out_entries))
            f.write(body)

    def sanitize_author(a):
        if isinstance(a, str) and a:
            return a
        if isinstance(a, dict):
            clean = {k: v for k, v in a.items() if k in ("name", "email", "url") and isinstance(v, str)}
            return clean or None
        return None

    def merge_fallback_manifest(src_dir, manifest_path):
        with open(manifest_path, "r", encoding="utf-8") as f:
            manifest = json.load(f)
        src_meta = None
        for rel in ("plugin.json", os.path.join(".claude-plugin", "plugin.json")):
            p = os.path.join(src_dir, rel)
            if os.path.isfile(p):
                with open(p, "r", encoding="utf-8") as f:
                    src_meta = json.load(f)
                break
        if isinstance(src_meta, dict):
            if "description" not in manifest and isinstance(src_meta.get("description"), str) and src_meta["description"]:
                manifest["description"] = src_meta["description"]
            if "version" not in manifest and isinstance(src_meta.get("version"), str) and src_meta["version"]:
                manifest["version"] = src_meta["version"]
            if "author" not in manifest:
                a = sanitize_author(src_meta.get("author"))
                if a:
                    manifest["author"] = a
        with open(manifest_path, "w", encoding="utf-8") as f:
            json.dump(manifest, f, indent=2)
            f.write("\n")

    def render_hooks(src_dir, out_dir, plugin_name, node_bin, adapter_path):
        hooks_out = os.path.join(out_dir, "hooks.json")
        if os.path.exists(hooks_out):
            return
        manifest_path = os.path.join(src_dir, "hooks", "manifest.json")
        if not os.path.isfile(manifest_path):
            return
        with open(manifest_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        events_map = {}
        for h in data.get("hooks", []):
            ev = HOOK_EVENTS.get(h.get("event"))
            if not ev:
                continue
            if "matcher" in h and h.get("event") in TOOL_EVENTS:
                continue
            if "tools" in h:
                mapped = [HOOK_TOOLS.get(t) for t in h["tools"]]
                mapped = [m for m in mapped if m]
                if not mapped:
                    continue
                matcher = "|".join(mapped)
            else:
                matcher = "*"
            cmd_parts = [
                shlex.quote(node_bin),
                shlex.quote(adapter_path),
                "--event", h["event"],
                "--enforce", h["enforce"],
                "--id", shlex.quote(h["id"]),
            ]
            timeout = h.get("timeout")
            if isinstance(timeout, int) and timeout > 0:
                cmd_parts.extend(["--timeout", str(timeout)])
            cmd_parts.extend(["--script", shlex.quote("./" + h["script"])])
            entry = {"type": "command", "command": " ".join(cmd_parts)}
            if isinstance(timeout, int) and timeout > 0:
                entry["timeout"] = timeout
            if ev in GROUPED_EVENTS:
                groups = events_map.setdefault(ev, [])
                existing = next((g for g in groups if g["matcher"] == matcher), None)
                if existing is None:
                    groups.append({"matcher": matcher, "hooks": [entry]})
                else:
                    existing["hooks"].append(entry)
            else:
                events_map.setdefault(ev, []).append(entry)
        if events_map:
            with open(hooks_out, "w", encoding="utf-8") as f:
                json.dump({plugin_name: events_map}, f, indent=2)
                f.write("\n")

    src_dir, out_dir, plugin_name, node_bin, adapter_path = sys.argv[1:6]
    merge_fallback_manifest(src_dir, os.path.join(out_dir, ".antigravity-plugin", "plugin.json"))
    agents_src = os.path.join(src_dir, "agents")
    if os.path.isdir(agents_src):
        for name in sorted(os.listdir(agents_src)):
            if name.endswith(".md"):
                transform_agent(
                    os.path.join(agents_src, name),
                    os.path.join(out_dir, "agents", name),
                )
    cmds_src = os.path.join(src_dir, "commands")
    if os.path.isdir(cmds_src):
        skills_out = os.path.join(out_dir, "skills")
        for name in sorted(os.listdir(cmds_src)):
            if name.endswith(".md"):
                convert_command(
                    os.path.join(cmds_src, name),
                    skills_out,
                    name[:-3],
                )
    render_hooks(src_dir, out_dir, plugin_name, node_bin, adapter_path)
  '';
in
{
  mkPlugin =
    {
      name,
      src ? null,
      skills ? { },
      description ? "",
      version ? null,
      author ? null,
      hooks ? null,
    }:
    let
      finalAuthor = sanitizeAuthor author;
      nodeBin = "${pkgs.nodejs}/bin/node";
      adapterPath = "${../hooks-runtime}/antigravity-adapter.mjs";

      renderedHooks =
        if hooks != null then
          hooksLib.renderAntigravityHooks {
            inherit name;
            manifest = hooks;
            inherit nodeBin;
            adapter = adapterPath;
          }
        else
          { };

      manifest = {
        "$schema" = "https://antigravity.google/schemas/v1/plugin.json";
        inherit name;
      }
      // lib.optionalAttrs (description != "") { inherit description; }
      // lib.optionalAttrs (version != null) { inherit version; }
      // lib.optionalAttrs (finalAuthor != null && finalAuthor != { }) { author = finalAuthor; };
    in
    pkgs.runCommand "antigravity-plugin-${name}" { } (
      if src == null then
        ''
          mkdir -p "$out/.antigravity-plugin" "$out/skills"
          cp ${pkgs.writeText "plugin.json" (builtins.toJSON manifest)} "$out/.antigravity-plugin/plugin.json"
          ${lib.concatStringsSep "\n" (
            lib.mapAttrsToList (n: path: "ln -s ${lib.escapeShellArg path} \"$out/skills/${n}\"") skills
          )}
        ''
      else
        ''
          mkdir -p "$out/.antigravity-plugin"
          for entry in ${src}/*; do
            [ -e "$entry" ] || continue
            base=$(basename "$entry")
            case "$base" in
              plugin.json|AGENTS.md|GEMINI.md|commands|output-styles|agents|mcp.json)
                continue
                ;;
              hooks)
                mkdir -p "$out/hooks"
                for h in "$entry"/*; do
                  [ -e "$h" ] || continue
                  hb=$(basename "$h")
                  case "$hb" in
                    hooks.json|omp|opencode|claude-code.json|codex.json) continue ;;
                  esac
                  cp -rL "$h" "$out/hooks/$hb"
                done
                ;;
              *)
                cp -rL "$entry" "$out/$base"
                ;;
            esac
          done
          chmod -R u+w "$out"
          install -m 644 ${pkgs.writeText "plugin.json" (builtins.toJSON manifest)} "$out/.antigravity-plugin/plugin.json"
          ${lib.optionalString (renderedHooks != { }) ''
            install -m 644 ${pkgs.writeText "hooks.json" (builtins.toJSON renderedHooks)} "$out/hooks.json"
          ''}
          ${pkgs.python3}/bin/python3 ${transformScript} \
            ${src} "$out" ${lib.escapeShellArg name} ${lib.escapeShellArg nodeBin} ${lib.escapeShellArg adapterPath}
        ''
    );
}
