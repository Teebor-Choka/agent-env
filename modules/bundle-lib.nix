# modules/bundle-lib.nix
# Pure Nix builder (no home-manager, no microvm/sandy): renders one immutable store bundle
# carrying instructions, policy, marketplace plugins, loose skills, hooks, settings, and helper
# binaries across all 5 harnesses (claude, antigravity, omp, codex, opencode).
#
# Reuses modules/home/agent-plugins-lib.nix and modules/home/antigravity-plugin-lib.nix so
# workstations and headless sandboxes consume the exact same plugin/skill transformations.
{
  pkgs,
  lib ? pkgs.lib,
  marketplaces ? [ ],
  looseSkills ? [ ],
  swePlugin ? null,
  contextMode ? null,
  instructions ? null,
  policyFile ? null,
  extraBin ? [ ],
  claudeSettings ? { },
  antigravitySettings ? { },
}:
let
  agentLib = import ./home/agent-plugins-lib.nix { inherit lib; };
  antigravityLib = import ./home/antigravity-plugin-lib.nix { inherit lib pkgs; };

  normalizedPlugins = lib.concatMap (
    m:
    agentLib.normalize {
      src = m.src;
      exclude = m.exclude or [ ];
    }
  ) marketplaces;

  mkClaudeClosure =
    p:
    if p.root != null then
      p.root
    else
      pkgs.runCommand "bundle-plugin-${p.name}" { } ''
        mkdir -p $out/.claude-plugin $out/skills
        cp ${
          pkgs.writeText "plugin.json" (
            builtins.toJSON (
              {
                inherit (p) name description;
              }
              // lib.optionalAttrs (p.version != null) { inherit (p) version; }
              // lib.optionalAttrs (p.author != null) { inherit (p) author; }
            )
          )
        } $out/.claude-plugin/plugin.json
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (n: path: "ln -s ${path} $out/skills/${n}") p.skills
        )}
      '';

  mkAntigravityClosure =
    p:
    antigravityLib.mkPlugin {
      inherit (p)
        name
        description
        version
        author
        skills
        hooks
        ;
      src = p.root;
    };

  claudePlugins =
    lib.listToAttrs (map (p: lib.nameValuePair p.name (mkClaudeClosure p)) normalizedPlugins)
    // lib.optionalAttrs (swePlugin != null) { "swe-workflows" = swePlugin; }
    // lib.optionalAttrs (contextMode != null) { "context-mode" = contextMode; };

  antigravityPlugins =
    lib.listToAttrs (map (p: lib.nameValuePair p.name (mkAntigravityClosure p)) normalizedPlugins)
    // lib.optionalAttrs (swePlugin != null) {
      "swe-workflows" = antigravityLib.mkPlugin {
        name = "swe-workflows";
        src = swePlugin;
      };
    };

  # Flat skill map from all marketplace plugins (for OpenCode + neutral agents/skills).
  pluginSkills = lib.foldl' (acc: p: acc // p.skills) { } normalizedPlugins;
  pluginSkillNames = lib.attrNames pluginSkills;

  # Normalize looseSkills entries: each may be a skill dir (containing SKILL.md) or a directory
  # containing <skill>/SKILL.md children. Scanned at build time to avoid IFD on derivations.
  looseSkillList = map toString looseSkills;

  # Strip host-only keys and merge non-secret sandbox defaults for Claude settings.json.
  mergedClaudeSettings = lib.recursiveUpdate {
    env = {
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1";
      DISABLE_TELEMETRY = "1";
      DISABLE_ERROR_REPORTING = "1";
      DISABLE_UPDATES = "1";
      CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY = "1";
    };
  } claudeSettings;

  claudeSettingsFile = pkgs.writeText "bundle-claude-settings.json" (
    builtins.toJSON mergedClaudeSettings
  );
  antigravitySettingsFile =
    if antigravitySettings == { } then
      null
    else
      pkgs.writeText "bundle-antigravity-settings.json" (builtins.toJSON antigravitySettings);

  codexMarketplaceJson = pkgs.writeText "codex-marketplace.json" (
    builtins.toJSON (
      agentLib.marketplaceManifest {
        name = "agent-env";
        names = lib.attrNames claudePlugins;
      }
    )
  );
in
pkgs.runCommand "agent-bundle"
  {
    nativeBuildInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
    ];
    passthru = {
      hasInstructions = instructions != null;
      hasPolicy = policyFile != null;
      hasAntigravitySettings = antigravitySettingsFile != null;
      hasSwePlugin = swePlugin != null;
    };
  }
  ''
    mkdir -p \
      $out/agents/skills \
      $out/claude/plugin-dirs \
      $out/antigravity/plugins \
      $out/antigravity/skills \
      $out/omp/skills \
      $out/codex/marketplace/.claude-plugin \
      $out/opencode/skills \
      $out/bin

    # 1. Global instructions and policy
    ${lib.optionalString (instructions != null) ''
      cp -L ${instructions} $out/agents/AGENTS.md
      ln -s ../agents/AGENTS.md $out/claude/CLAUDE.md
      ln -s ../agents/AGENTS.md $out/antigravity/GEMINI.md
      ln -s ../agents/AGENTS.md $out/omp/AGENTS.md
      ln -s ../agents/AGENTS.md $out/codex/AGENTS.md
      ln -s ../agents/AGENTS.md $out/opencode/AGENTS.md
    ''}
    ${lib.optionalString (policyFile != null) ''
      cp -L ${policyFile} $out/agents/policy.md
    ''}

    # 2. Settings
    cp ${claudeSettingsFile} $out/claude/settings.json
    ${lib.optionalString (antigravitySettingsFile != null) ''
      cp ${antigravitySettingsFile} $out/antigravity/settings.json
    ''}

    # 3. Claude plugin closures + Codex/omp marketplace
    cp ${codexMarketplaceJson} $out/codex/marketplace/.claude-plugin/marketplace.json
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        name: path:
        let
          qName = lib.escapeShellArg name;
          qPath = lib.escapeShellArg (toString path);
          fallbackPluginJson = pkgs.writeText "fallback-plugin.json" (builtins.toJSON { inherit name; });
        in
        ''
          ln -s ${qPath} "$out/claude/plugin-dirs/"${qName}
          cp -rL ${qPath} "$out/codex/marketplace/"${qName}
          chmod -R u+w "$out/codex/marketplace/"${qName}
          mkdir -p "$out/codex/marketplace/"${qName}"/.claude-plugin" "$out/codex/marketplace/"${qName}"/.codex-plugin"
          [ -e "$out/codex/marketplace/"${qName}"/.claude-plugin/plugin.json" ] || cp ${fallbackPluginJson} "$out/codex/marketplace/"${qName}"/.claude-plugin/plugin.json"
          [ -e "$out/codex/marketplace/"${qName}"/.codex-plugin/plugin.json" ] || cp "$out/codex/marketplace/"${qName}"/.claude-plugin/plugin.json" "$out/codex/marketplace/"${qName}"/.codex-plugin/plugin.json"
        ''
      ) claudePlugins
    )}

    # 4. Antigravity plugin closures
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: path: ''
        ln -s ${lib.escapeShellArg (toString path)} "$out/antigravity/plugins/"${lib.escapeShellArg name}
      '') antigravityPlugins
    )}

    # 5. Plugin skills -> neutral agents/skills + opencode/skills + omp/skills
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        name: path:
        let
          qName = lib.escapeShellArg name;
          qPath = lib.escapeShellArg (toString path);
        in
        ''
          ln -s ${qPath} "$out/agents/skills/"${qName}
          ln -s ${qPath} "$out/opencode/skills/"${qName}
          ln -s ${qPath} "$out/omp/skills/"${qName}
        ''
      ) pluginSkills
    )}

    # 6. swe-workflows hooks for omp and opencode
    ${lib.optionalString (swePlugin != null) ''
      if [ -f ${swePlugin}/hooks/omp/policy-gate.mjs ]; then
        mkdir -p $out/omp/hooks/pre
        ln -s ${swePlugin}/hooks/omp/policy-gate.mjs $out/omp/hooks/pre/swe-workflows.mjs
      fi
      if [ -f ${swePlugin}/hooks/opencode/policy-gate.mjs ]; then
        mkdir -p $out/opencode/plugins
        ln -s ${swePlugin}/hooks/opencode/policy-gate.mjs $out/opencode/plugins/swe-workflows.mjs
      fi
    ''}

    # 7. Loose skills (skip any name already delivered by a plugin) -> loose Claude plugin + agy/agents/opencode/omp
    excluded=" ${lib.concatStringsSep " " pluginSkillNames} "
    have_loose=0
    mkdir -p $out/claude/plugin-dirs/loose/.claude-plugin $out/claude/plugin-dirs/loose/skills
    printf '{"name":"loose","description":"Unpackaged loose skills"}\n' >$out/claude/plugin-dirs/loose/.claude-plugin/plugin.json

    for src in ${lib.escapeShellArgs looseSkillList}; do
      while IFS= read -r -d "" skill_md; do
        dir="''${skill_md%/*}"
        name="$(sed -n 's/^name:[[:space:]]*//p' "$skill_md" | head -n 1 | tr -d '"' | tr -d "'" | tr -d '\r')"
        [ -n "$name" ] || name="$(basename "$dir")"
        case "$excluded" in *" $name "*) continue ;; esac
        if [ ! -e "$out/agents/skills/$name" ]; then
          ln -s "$dir" "$out/agents/skills/$name"
          ln -s "$dir" "$out/antigravity/skills/$name"
          ln -s "$dir" "$out/opencode/skills/$name"
          ln -s "$dir" "$out/omp/skills/$name"
          ln -s "$dir" "$out/claude/plugin-dirs/loose/skills/$name"
          have_loose=1
        fi
      done < <(find -L "$src" -name '.*' -prune -o -type f -name SKILL.md -print0)
    done
    if [ "$have_loose" = "0" ]; then
      rm -rf $out/claude/plugin-dirs/loose
    fi

    # 8. Helper binaries (e.g. agent-policy)
    ${lib.concatMapStringsSep "\n" (pkg: ''
      if [ -d ${pkg}/bin ]; then
        for b in ${pkg}/bin/*; do
          [ -e "$b" ] && ln -sf "$b" "$out/bin/$(basename "$b")"
        done
      fi
    '') extraBin}

    # 9. Hygiene guard: refuse macOS host path leakage (/Users/) in generated settings/instructions/policy.
    if grep -rn '/Users/' $out/claude/settings.json $out/antigravity/settings.json $out/agents/AGENTS.md $out/agents/policy.md 2>/dev/null; then
      echo "mkAgentBundle: refusing /Users/ host path in sandbox bundle" >&2
      exit 1
    fi
  ''
