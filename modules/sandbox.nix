# modules/sandbox.nix
# nixosModules.sandbox: headless guest environment for coding-agent sandboxes (no home-manager,
# no microvm/hypervisor options). Supports all 5 harnesses (claude, antigravity, omp, codex,
# opencode), optional ACP adapters (`sandbox.acp`), immutable store bundles (`sandbox.bundle` from
# `lib.mkAgentBundle`), multi-home materialization (`sandbox.targetHomes`), generic declarative
# file injection (`sandbox.injectFiles`), generic runtime input staging (`sandbox.stageInputs`),
# extensible MCP servers (`sandbox.mcpServers`), and Memory Seam v2 (`sandbox.memory`).
{ self }:
{
  config,
  lib,
  pkgs,
  options,
  ...
}:
let
  cfg = config.sandbox;
  has = tool: builtins.elem tool cfg.tools;
  shared = import ./shared.nix;
  mcpLib = import ./mcp-lib.nix { inherit lib; };
  inherit (shared) headroomArgs headroomEnv codebaseMemoryMcpCmd;

  claudeMcpServers = mcpLib.renderClaudeServers cfg.mcpServers;
  antigravityMcpServers = mcpLib.renderAntigravityServers cfg.mcpServers;
  ompMcpServers = mcpLib.renderOmpServers cfg.mcpServers;
  opencodeMcpServers = mcpLib.renderOpenCodeServers cfg.mcpServers;
  codexMcpServersToml = mcpLib.renderCodexServersToml cfg.mcpServers;

  defaultHome = "/home/${cfg.user}";
  effectiveTargetHomes =
    if cfg.targetHomes != [ ] then
      cfg.targetHomes
    else
      [
        {
          home = defaultHome;
          user = cfg.user;
          group = "users";
        }
      ];

  routeClaude = cfg.compression && has "claude";
  json = name: value: pkgs.writeText name (builtins.toJSON value);

  bundleMeta =
    if cfg.bundle == null then
      {
        hasInstructions = false;
        hasPolicy = false;
        hasAntigravitySettings = false;
        hasSwePlugin = false;
      }
    else
      {
        hasInstructions = cfg.bundle.hasInstructions or false;
        hasPolicy = cfg.bundle.hasPolicy or false;
        hasAntigravitySettings = cfg.bundle.hasAntigravitySettings or false;
        hasSwePlugin = cfg.bundle.hasSwePlugin or false;
      };

  # Generic runtime input staging helper (replaces per-harness auth bootstrap scripts).
  stageSpecFile = pkgs.writeText "sandbox-stage-spec.json" (builtins.toJSON cfg.stageInputs);
  stageBody = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./stage-inputs.sh);
  stageInputsBin = pkgs.writeShellScriptBin "sandbox-stage-inputs" ''
    export SANDBOX_STAGE_SPEC="''${SANDBOX_STAGE_SPEC:-${stageSpecFile}}"
    ${stageBody}
  '';
  stageInitSnippet = lib.optionalString (
    cfg.stageInputs != [ ]
  ) "source ${stageInputsBin}/bin/sandbox-stage-inputs";

  # Claude OAuth + plugin-dir hygiene shared by `claude` and `claude-agent-acp` wrappers.
  claudeEnvInit = ''
    if [ -z "''${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && [ -r "''${CLAUDE_OAUTH_TOKEN_FILE:-/run/sandy/secrets/CLAUDE_CODE_OAUTH_TOKEN}" ]; then
      CLAUDE_CODE_OAUTH_TOKEN="$(cat "''${CLAUDE_OAUTH_TOKEN_FILE:-/run/sandy/secrets/CLAUDE_CODE_OAUTH_TOKEN}")"
      export CLAUDE_CODE_OAUTH_TOKEN
    fi
    unset ANTHROPIC_API_KEY
    if [ -n "''${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
      unset ANTHROPIC_BASE_URL
    fi
    case "''${CLAUDE_CODE_ENTRYPOINT:-}" in
      "" | *[[:space:]]* | [sS][dD][kK]-*) export CLAUDE_CODE_ENTRYPOINT="sandy" ;;
    esac
  '';

  claudeWrapper = lib.hiPrio (
    pkgs.writeShellScriptBin "claude" ''
      ${stageInitSnippet}
      ${claudeEnvInit}
      plugin_args=()
      if [ -n "''${HOME:-}" ] && [ -d "$HOME/.claude/plugin-dirs" ]; then
        for d in "$HOME/.claude/plugin-dirs"/*; do
          [ -d "$d" ] && plugin_args+=(--plugin-dir "$d")
        done
      fi
      exec ${pkgs.claude-code}/bin/claude "''${plugin_args[@]}" "$@"
    ''
  );

  claudeAgentAcpWrapper = pkgs.writeShellScriptBin "claude-agent-acp" ''
    ${stageInitSnippet}
    ${claudeEnvInit}
    export CLAUDE_CODE_EXECUTABLE="${claudeWrapper}/bin/claude"
    exec ${pkgs.claude-agent-acp}/bin/claude-agent-acp "$@"
  '';

  agyAcpWrapper = pkgs.writeShellScriptBin "agy-acp" ''
    set -euo pipefail
    ${stageInitSnippet}
    export AGY_CLI_FORCE_FILE_TOKEN_STORAGE="''${AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-1}"
    exec ${pkgs.antigravity-cli}/bin/agy acp "$@"
  '';

  codexAcpWrapper = pkgs.writeShellScriptBin "codex-acp" ''
    set -euo pipefail
    ${stageInitSnippet}
    exec ${pkgs.codex-acp}/bin/codex-acp "$@"
  '';

  # Writable files materialized via tmpfiles `C` per target home (harnesses may mutate them).
  writableFiles =
    lib.optionalAttrs (has "claude") {
      ".claude.json" = json "claude.json" {
        hasCompletedOnboarding = true;
        mcpServers = {
          codebase-memory-mcp = {
            type = "stdio";
            command = "codebase-memory-mcp";
            args = [ ];
            alwaysLoad = true;
          };
        }
        // claudeMcpServers;
      };
      ".claude/settings.json" =
        if cfg.bundle != null then
          "${cfg.bundle}/claude/settings.json"
        else
          json "claude-settings.json" {
            env = {
              CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1";
              DISABLE_TELEMETRY = "1";
              DISABLE_ERROR_REPORTING = "1";
              DISABLE_UPDATES = "1";
              CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY = "1";
            };
          };
    }
    // lib.optionalAttrs (has "antigravity") (
      {
        ".gemini/config/mcp_config.json" = json "antigravity-mcp-config.json" {
          mcpServers = {
            codebase-memory-mcp = {
              command = "codebase-memory-mcp";
              args = [ ];
            };
          }
          // antigravityMcpServers;
        };
      }
      // lib.optionalAttrs bundleMeta.hasAntigravitySettings {
        ".gemini/antigravity-cli/settings.json" = "${cfg.bundle}/antigravity/settings.json";
      }
    )
    // lib.optionalAttrs (has "omp") {
      ".omp/agent/mcp.json" = json "omp-mcp.json" {
        mcpServers = {
          codebase-memory-mcp = {
            type = "stdio";
            command = "codebase-memory-mcp";
            args = [ ];
          };
        }
        // ompMcpServers;
      };
    }
    // lib.optionalAttrs (has "opencode") {
      ".config/opencode/opencode.json" = json "opencode.json" {
        "$schema" = "https://opencode.ai/config.schema.json";
        autoupdate = false;
        mcp = {
          codebase-memory-mcp = {
            type = "local";
            command = codebaseMemoryMcpCmd;
          };
        }
        // opencodeMcpServers;
      };
    }
    // lib.optionalAttrs (has "codex") {
      ".codex/config.toml" = pkgs.writeText "codex-config.toml" (
        ''
          check_for_update_on_startup = false

          [analytics]
          enabled = false

          [feedback]
          enabled = false

          [mcp_servers.codebase-memory-mcp]
          command = "sh"
          args = ["-c", ${builtins.toJSON (builtins.elemAt codebaseMemoryMcpCmd 2)}]
        ''
        + lib.optionalString (codexMcpServersToml != "") "\n${codexMcpServersToml}\n"
      );
    };

  # Read-only store symlinks (`L+`) from `sandbox.bundle`, relative to each target home.
  bundleLinks = lib.optionalAttrs (cfg.bundle != null) (
    {
      ".config/agents/skills" = "${cfg.bundle}/agents/skills";
      ".agents/skills" = "${cfg.bundle}/agents/skills";
    }
    // lib.optionalAttrs bundleMeta.hasInstructions {
      ".config/agents/AGENTS.md" = "${cfg.bundle}/agents/AGENTS.md";
    }
    // lib.optionalAttrs bundleMeta.hasPolicy {
      ".config/agents/policy.md" = "${cfg.bundle}/agents/policy.md";
    }
    // lib.optionalAttrs (has "claude") (
      {
        ".claude/plugin-dirs" = "${cfg.bundle}/claude/plugin-dirs";
      }
      // lib.optionalAttrs bundleMeta.hasInstructions {
        ".claude/CLAUDE.md" = "${cfg.bundle}/claude/CLAUDE.md";
      }
    )
    // lib.optionalAttrs (has "antigravity") (
      {
        ".gemini/config/plugins" = "${cfg.bundle}/antigravity/plugins";
        ".gemini/config/skills" = "${cfg.bundle}/antigravity/skills";
      }
      // lib.optionalAttrs bundleMeta.hasInstructions {
        ".gemini/GEMINI.md" = "${cfg.bundle}/antigravity/GEMINI.md";
      }
    )
    // lib.optionalAttrs (has "omp") (
      {
        ".omp/agent/skills" = "${cfg.bundle}/omp/skills";
      }
      // lib.optionalAttrs bundleMeta.hasInstructions {
        ".omp/agent/AGENTS.md" = "${cfg.bundle}/omp/AGENTS.md";
      }
      // lib.optionalAttrs bundleMeta.hasSwePlugin {
        ".omp/agent/hooks/pre/swe-workflows.mjs" = "${cfg.bundle}/omp/hooks/pre/swe-workflows.mjs";
      }
    )
    // lib.optionalAttrs (has "codex") (
      {
        ".codex/marketplace" = "${cfg.bundle}/codex/marketplace";
      }
      // lib.optionalAttrs bundleMeta.hasInstructions {
        ".codex/AGENTS.md" = "${cfg.bundle}/codex/AGENTS.md";
      }
    )
    // lib.optionalAttrs (has "opencode") (
      {
        ".config/opencode/skills" = "${cfg.bundle}/opencode/skills";
      }
      // lib.optionalAttrs bundleMeta.hasInstructions {
        ".config/opencode/AGENTS.md" = "${cfg.bundle}/opencode/AGENTS.md";
      }
      // lib.optionalAttrs bundleMeta.hasSwePlugin {
        ".config/opencode/plugins/swe-workflows.mjs" = "${cfg.bundle}/opencode/plugins/swe-workflows.mjs";
      }
    )
  );

  parentDirs =
    paths:
    lib.unique (
      lib.concatMap (
        path:
        let
          parts = lib.init (lib.splitString "/" path);
        in
        lib.genList (n: lib.concatStringsSep "/" (lib.take (n + 1) parts)) (lib.length parts)
      ) paths
    );

  homeRelDirs = parentDirs (lib.attrNames writableFiles ++ lib.attrNames bundleLinks);

  rulesForHome =
    {
      home,
      user,
      group,
    }:
    let
      fileMode = if user == "root" then "0600" else "0644";
      dirMode = if user == "root" then "0700" else "0755";
    in
    map (dir: "d ${home}/${dir} ${dirMode} ${user} ${group} -") homeRelDirs
    ++ lib.mapAttrsToList (
      path: source: "C ${home}/${path} ${fileMode} ${user} ${group} - ${source}"
    ) writableFiles
    ++ lib.mapAttrsToList (path: target: "L+ ${home}/${path} - - - - ${target}") bundleLinks;

  injectFileRules = lib.concatMap (
    f:
    let
      src =
        if f.source != null then toString f.source else pkgs.writeText "inject-${baseNameOf f.path}" f.text;
      dir = dirOf f.path;
      dirRule = lib.optional (dir != "/" && dir != ".") "d ${dir} 0755 ${f.user} ${f.group} -";
      fileRule =
        if f.writable then
          "C ${f.path} ${f.mode} ${f.user} ${f.group} - ${src}"
        else
          "L+ ${f.path} - - - - ${src}";
    in
    dirRule ++ [ fileRule ]
  ) cfg.injectFiles;

  memoryAssertions = lib.optionals cfg.memory.enable [
    {
      assertion = cfg.memory.gatewayUrl != "" && mcpLib.isSafeEndpointUrl cfg.memory.gatewayUrl;
      message = "sandbox.memory.gatewayUrl must be an https:// (or loopback http://) URL.";
    }
    {
      assertion = lib.hasPrefix "/" cfg.memory.mcpPath;
      message = "sandbox.memory.mcpPath must start with '/'.";
    }
    {
      assertion = cfg.memory.tokenEnvVar == null || mcpLib.isValidEnvVar cfg.memory.tokenEnvVar;
      message = "sandbox.memory.tokenEnvVar must be null or a valid POSIX env var name.";
    }
    {
      assertion =
        mcpLib.isValidBankId cfg.memory.traceBank && mcpLib.isValidBankId cfg.memory.curatedBank;
      message = "sandbox.memory.traceBank and curatedBank must match [a-z0-9][a-z0-9._/-]{0,127}.";
    }
  ];

  injectAssertions = map (f: {
    assertion = lib.hasPrefix "/" f.path && ((f.source != null) != (f.text != null));
    message = "sandbox.injectFiles entry '${f.path}' must use an absolute path and set exactly one of `source` or `text`.";
  }) cfg.injectFiles;
in
{
  options.sandbox = {
    user = lib.mkOption {
      type = lib.types.str;
      default = "user";
      description = "The ordinary account the job runs as.";
    };

    tools = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "claude"
          "antigravity"
          "omp"
          "codex"
          "opencode"
        ]
      );
      default = [ "claude" ];
      description = "Which harnesses to install and preconfigure.";
    };

    acp = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Install ACP (Agent Client Protocol) adapters and wrapped entrypoints (`claude-agent-acp`
        with `CLAUDE_CODE_EXECUTABLE` pointing to the plugin-loading `claude` wrapper, `agy-acp`,
        `codex-acp`).
      '';
    };

    compression = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Run the Headroom context-compression proxy and route Claude through it. The route is
        unconditional (the proxy is part of the image), so a stopped proxy stops Claude.
      '';
    };

    bundle = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = ''
        Store-baked agent bundle produced by `agent-env.lib.mkAgentBundle` carrying global
        instructions, policy, marketplace plugins, loose skills, hooks, settings, and helper
        binaries across all selected harnesses.
      '';
    };

    targetHomes = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            home = lib.mkOption { type = lib.types.str; };
            user = lib.mkOption { type = lib.types.str; };
            group = lib.mkOption {
              type = lib.types.str;
              default = "users";
            };
          };
        }
      );
      default = [ ];
      description = ''
        Home directories that receive the rendered harness configs and bundle symlinks. Defaults
        to `/home/<sandbox.user>` when empty.
      '';
    };

    injectFiles = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            path = lib.mkOption { type = lib.types.str; };
            source = lib.mkOption {
              type = lib.types.nullOr (lib.types.either lib.types.path lib.types.str);
              default = null;
            };
            text = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            mode = lib.mkOption {
              type = lib.types.str;
              default = "0600";
            };
            writable = lib.mkOption {
              type = lib.types.bool;
              default = false;
            };
            user = lib.mkOption {
              type = lib.types.str;
              default = "root";
            };
            group = lib.mkOption {
              type = lib.types.str;
              default = "root";
            };
          };
        }
      );
      default = [ ];
      description = "Generic declarative files materialized at arbitrary guest paths via tmpfiles.";
    };

    stageInputs = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            from = lib.mkOption { type = lib.types.str; };
            to = lib.mkOption {
              type = lib.types.str;
              default = "";
            };
            mode = lib.mkOption {
              type = lib.types.str;
              default = "0600";
            };
            dirMode = lib.mkOption {
              type = lib.types.str;
              default = "0700";
            };
            singleFileName = lib.mkOption {
              type = lib.types.str;
              default = "";
            };
            stripSubdir = lib.mkOption {
              type = lib.types.str;
              default = "";
            };
            envOnPresent = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
            };
          };
        }
      );
      default = [ ];
      description = ''
        Runtime read-only input staging rules executed by `sandbox-stage-inputs` (at login and
        from ACP wrappers). Copies inputs into writable 0700/0600 paths, refuses symlinks
        fail-closed, and preserves refreshed files on rerun.
      '';
    };

    mcpServers = lib.mkOption {
      type = lib.types.attrsOf mcpLib.serverSubmodule;
      default = { };
      description = ''
        Extra MCP servers rendered alongside `codebase-memory-mcp` into the sandbox harness
        configs (Claude, Antigravity, omp, OpenCode, Codex).
      '';
    };

    memory = {
      enable = lib.mkEnableOption ''
        Memory Seam v2 client wiring inside the sandbox (defaults to a loopback host-vsock relay
        at http://127.0.0.1:5005/mcp with no bearer token inside the guest)'';

      gatewayUrl = lib.mkOption {
        type = lib.types.str;
        default = "http://127.0.0.1:5005";
        description = "Base URL of the Memory Seam v2 gateway or local host-vsock relay.";
      };

      mcpPath = lib.mkOption {
        type = lib.types.str;
        default = "/mcp";
      };

      serverName = lib.mkOption {
        type = lib.types.str;
        default = "agent-memory";
      };

      tokenEnvVar = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional env var for direct bearer auth (null when host relay injects auth).";
      };

      traceBank = lib.mkOption {
        type = lib.types.str;
        default = "work/traces";
      };

      curatedBank = lib.mkOption {
        type = lib.types.str;
        default = "org/curated";
      };

      harnesses = lib.mkOption {
        type = lib.types.listOf (lib.types.enum mcpLib.allHarnesses);
        default = mcpLib.allHarnesses;
      };

      alwaysLoad = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };

      package = lib.mkOption {
        type = lib.types.nullOr lib.types.package;
        default = null;
        description = "Optional `org-memory` CLI package to install in the sandbox.";
      };
    };
  };

  config = {
    sandbox.mcpServers = lib.mkIf cfg.memory.enable {
      ${cfg.memory.serverName} = {
        transport = "http";
        url = "${lib.removeSuffix "/" cfg.memory.gatewayUrl}${cfg.memory.mcpPath}";
        bearerTokenEnvVar = cfg.memory.tokenEnvVar;
        alwaysLoad = cfg.memory.alwaysLoad;
        harnesses = cfg.memory.harnesses;
      };
    };

    assertions =
      mcpLib.validateServers "sandbox.mcpServers" cfg.mcpServers ++ memoryAssertions ++ injectAssertions;

    nixpkgs.overlays = [ self.overlays.default ];
    nixpkgs.config.allowUnfreePredicate = lib.mkDefault (
      pkg:
      builtins.elem (lib.getName pkg) [
        "claude-code"
        "context-mode-plugin"
      ]
    );

    users.users.${cfg.user} = {
      isNormalUser = true;
      home = defaultHome;
      shell = pkgs.bashInteractive;
    };

    environment.systemPackages = [
      pkgs.git
      pkgs.curl
      pkgs.jq
      pkgs.ripgrep
      pkgs.codebase-memory-mcp
    ]
    ++ lib.optional (has "claude") pkgs.claude-code
    ++ lib.optionals (has "claude" && cfg.acp) [
      claudeWrapper
      claudeAgentAcpWrapper
    ]
    ++ lib.optional (has "antigravity") pkgs.antigravity-cli
    ++ lib.optional (has "antigravity" && cfg.acp) agyAcpWrapper
    ++ lib.optional (has "omp") pkgs.omp
    ++ lib.optional (has "opencode") pkgs.opencode
    ++ lib.optional (has "codex") pkgs.codex
    ++ lib.optional (has "codex" && cfg.acp) codexAcpWrapper
    ++ lib.optional (cfg.stageInputs != [ ]) stageInputsBin
    ++ lib.optional (cfg.bundle != null) cfg.bundle
    ++ lib.optional (cfg.memory.enable && cfg.memory.package != null) cfg.memory.package;

    systemd.tmpfiles.rules = lib.concatMap rulesForHome effectiveTargetHomes ++ injectFileRules;

    environment.variables =
      lib.optionalAttrs routeClaude { ANTHROPIC_BASE_URL = "http://127.0.0.1:8787"; }
      // lib.optionalAttrs (has "antigravity") { AGY_CLI_FORCE_FILE_TOKEN_STORAGE = "1"; }
      // lib.optionalAttrs (has "claude" && cfg.acp) { CLAUDE_CODE_ENTRYPOINT = lib.mkForce "sandy"; }
      // lib.optionalAttrs bundleMeta.hasPolicy {
        AGENTS_POLICY_GLOBAL = "${cfg.bundle}/agents/policy.md";
      }
      // lib.optionalAttrs cfg.memory.enable {
        MEMORY_GATEWAY_URL = cfg.memory.gatewayUrl;
        MEMORY_TRACE_BANK = cfg.memory.traceBank;
        MEMORY_CURATED_BANK = cfg.memory.curatedBank;
      };

    systemd.services.headroom-proxy = lib.mkIf cfg.compression {
      description = "Headroom compression proxy (anthropic backend)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = {
        HOME = "/var/lib/headroom";
        LITELLM_LOCAL_MODEL_COST_MAP = "True";
      }
      // headroomEnv;
      serviceConfig = {
        DynamicUser = true;
        StateDirectory = "headroom";
        Restart = "on-failure";
        RestartSec = 3;
        ExecStart = "${pkgs.agentic-tools}/bin/headroom proxy ${lib.concatStringsSep " " headroomArgs}";
      };
    };
  }
  //
    lib.optionalAttrs
      (options ? programs && options.programs ? bash && options.programs.bash ? loginShellInit)
      {
        programs.bash.loginShellInit = lib.mkOrder 1500 (
          lib.concatStringsSep "\n" (
            lib.optional (cfg.stageInputs != [ ]) stageInitSnippet
            ++ lib.optional (has "claude" && cfg.acp) claudeEnvInit
          )
        );
      };
}
