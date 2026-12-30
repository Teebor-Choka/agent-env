# modules/mcp-lib.nix
# Neutral MCP server declarations and per-harness renderers shared by modules/agentic.nix and
# modules/sandbox.nix. Keeps stdio and Streamable HTTP MCP registration consistent across Claude
# Code, Antigravity (agy), OpenCode, and Codex without ever baking bearer secrets into /nix/store.
{ lib }:
let
  allHarnesses = [
    "claude"
    "antigravity"
    "omp"
    "opencode"
    "codex"
  ];

  isValidEnvVar = s: builtins.match "[A-Za-z_][A-Za-z0-9_]*" s != null;

  isValidBankId = s: builtins.match "[a-z0-9][a-z0-9._/-]{0,127}" s != null;

  isSafeEndpointUrl =
    u:
    builtins.match "https://[^[:space:]/]+(/.*)?" u != null
    || builtins.match "http://(127[.]0[.]0[.]1|localhost|[[]::1[]])(:[0-9]+)?(/.*)?" u != null;

  # Reject literal `Bearer <secret>` header values that do not use an env-var template, so raw
  # credentials can never land in world-readable /nix/store derivations.
  hasRawBearerLiteral =
    headers:
    lib.any (
      v:
      let
        trimmed = lib.trim v;
        lower = lib.toLower trimmed;
      in
      lib.hasPrefix "bearer " lower && !(lib.hasInfix "\${" trimmed) && !(lib.hasInfix "{env:" trimmed)
    ) (lib.attrValues headers);

  enabledFor =
    harness: servers: lib.filterAttrs (_: s: s.enable && builtins.elem harness s.harnesses) servers;

  httpHeadersFor =
    envRefFn: server:
    server.headers
    // lib.optionalAttrs (server.bearerTokenEnvVar != null) {
      Authorization = "Bearer ${envRefFn server.bearerTokenEnvVar}";
    };

  renderClaudeServer =
    server:
    if server.transport == "stdio" then
      {
        type = "stdio";
        inherit (server) command args;
      }
      // lib.optionalAttrs (server.env != { }) { inherit (server) env; }
      // lib.optionalAttrs server.alwaysLoad { alwaysLoad = true; }
    else
      let
        headers = httpHeadersFor (v: "\${${v}}") server;
      in
      {
        type = "http";
        inherit (server) url;
      }
      // lib.optionalAttrs (headers != { }) { inherit headers; }
      // lib.optionalAttrs server.alwaysLoad { alwaysLoad = true; };

  renderAntigravityServer =
    server:
    if server.transport == "stdio" then
      {
        inherit (server) command args;
      }
      // lib.optionalAttrs (server.env != { }) { inherit (server) env; }
    else
      let
        headers = httpHeadersFor (v: "\${${v}}") server;
      in
      {
        inherit (server) url;
      }
      // lib.optionalAttrs (headers != { }) { inherit headers; };

  renderOpenCodeServer =
    server:
    if server.transport == "stdio" then
      {
        type = "local";
        command = [ server.command ] ++ server.args;
      }
      // lib.optionalAttrs (server.env != { }) { environment = server.env; }
    else
      let
        headers = httpHeadersFor (v: "{env:${v}}") server;
      in
      {
        type = "remote";
        inherit (server) url;
      }
      // lib.optionalAttrs (headers != { }) { inherit headers; };

  tomlKey = name: if builtins.match "[A-Za-z0-9_-]+" name != null then name else builtins.toJSON name;

  renderCodexServerToml =
    name: server:
    let
      k = tomlKey name;
    in
    if server.transport == "stdio" then
      lib.concatStringsSep "\n" (
        [
          "[mcp_servers.${k}]"
          "command = ${builtins.toJSON server.command}"
          "args = ${builtins.toJSON server.args}"
        ]
        ++ lib.optionals (server.env != { }) (
          [ "[mcp_servers.${k}.env]" ]
          ++ lib.mapAttrsToList (ek: ev: "${tomlKey ek} = ${builtins.toJSON ev}") server.env
        )
      )
    else
      lib.concatStringsSep "\n" (
        [
          "[mcp_servers.${k}]"
          "url = ${builtins.toJSON server.url}"
        ]
        ++ lib.optional (
          server.bearerTokenEnvVar != null
        ) "bearer_token_env_var = ${builtins.toJSON server.bearerTokenEnvVar}"
        ++ lib.optionals (server.headers != { }) (
          [ "[mcp_servers.${k}.http_headers]" ]
          ++ lib.mapAttrsToList (hk: hv: "${tomlKey hk} = ${builtins.toJSON hv}") server.headers
        )
      );
in
{
  inherit
    allHarnesses
    isValidEnvVar
    isValidBankId
    isSafeEndpointUrl
    ;

  serverSubmodule = lib.types.submodule {
    options = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether this MCP server entry is rendered to the selected harnesses.";
      };

      transport = lib.mkOption {
        type = lib.types.enum [
          "stdio"
          "http"
        ];
        default = "stdio";
        description = "MCP transport: local `stdio` subprocess or remote Streamable `http`.";
      };

      command = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Executable name or store path when `transport = \"stdio\"`.";
      };

      args = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Argument vector passed to `command` when `transport = \"stdio\"`.";
      };

      env = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "Non-secret environment variables passed to a `stdio` MCP server.";
      };

      url = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Streamable HTTP endpoint URL (`https://...` or loopback `http://...`) when `transport = \"http\"`.";
      };

      headers = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "Extra HTTP headers for `transport = \"http\"`. Raw `Bearer <secret>` literals are refused; use `bearerTokenEnvVar` instead.";
      };

      bearerTokenEnvVar = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "MEMORY_TOKEN";
        description = "Environment variable name holding a bearer token for `transport = \"http\"`, rendered using each harness's native env-var reference so no secret enters /nix/store.";
      };

      alwaysLoad = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Set Claude Code's `alwaysLoad = true` flag on this MCP server entry.";
      };

      harnesses = lib.mkOption {
        type = lib.types.listOf (lib.types.enum allHarnesses);
        default = allHarnesses;
        description = "Which harnesses receive this MCP server entry.";
      };
    };
  };

  renderClaudeServers = servers: lib.mapAttrs (_: renderClaudeServer) (enabledFor "claude" servers);

  renderAntigravityServers =
    servers: lib.mapAttrs (_: renderAntigravityServer) (enabledFor "antigravity" servers);

  renderOmpServers = servers: lib.mapAttrs (_: renderClaudeServer) (enabledFor "omp" servers);

  renderOpenCodeServers =
    servers: lib.mapAttrs (_: renderOpenCodeServer) (enabledFor "opencode" servers);

  renderCodexServersToml =
    servers:
    lib.concatStringsSep "\n\n" (lib.mapAttrsToList renderCodexServerToml (enabledFor "codex" servers));

  validateServers =
    prefix: servers:
    lib.concatLists (
      lib.mapAttrsToList (
        name: s:
        lib.optionals s.enable [
          {
            assertion =
              s.transport != "stdio"
              || (s.command != null && lib.trim s.command != "" && s.url == null && s.bearerTokenEnvVar == null);
            message = "${prefix}.${name}: transport = \"stdio\" requires non-empty `command` and must not set `url` or `bearerTokenEnvVar`.";
          }
          {
            assertion =
              s.transport != "http"
              || (s.url != null && isSafeEndpointUrl s.url && s.command == null && s.args == [ ] && s.env == { });
            message = "${prefix}.${name}: transport = \"http\" requires an https:// (or loopback http://) `url` and must not set `command`, `args`, or `env`.";
          }
          {
            assertion = s.bearerTokenEnvVar == null || isValidEnvVar s.bearerTokenEnvVar;
            message = "${prefix}.${name}.bearerTokenEnvVar must be a valid POSIX env var name ([A-Za-z_][A-Za-z0-9_]*).";
          }
          {
            assertion = !(hasRawBearerLiteral s.headers);
            message = "${prefix}.${name}.headers must not contain a literal Bearer secret (it would enter /nix/store); use `bearerTokenEnvVar` instead.";
          }
        ]
      ) servers
    );

  # In-place jq merge into persistent ~/.claude.json (never overwrites live state, skips symlinks
  # or absent files, backs up before rewrite, chmod 600, idempotent).
  mkClaudeMergeScript =
    pkgs: renderedServers:
    let
      desiredJson = builtins.toJSON renderedServers;
    in
    ''
      f="$HOME/.claude.json"
      if [ -f "$f" ] && [ ! -L "$f" ]; then
        desired=${lib.escapeShellArg desiredJson}
        changed=$(${pkgs.jq}/bin/jq -n --argjson desired "$desired" --slurpfile cur "$f" '
          ($cur[0].mcpServers // {}) as $ms |
          ($desired | to_entries | any(. as $e | ($ms[$e.key] // null) != $e.value))
        ' 2>/dev/null || echo "false")
        if [ "$changed" = "true" ]; then
          $DRY_RUN_CMD cp -p "$f" "/tmp/claude.json.mcp-bak.$(date +%Y%m%d-%H%M%S)"
          tmp="$(mktemp "$f.mcp.XXXXXX")"
          if ${pkgs.jq}/bin/jq --argjson desired "$desired" '.mcpServers = ((.mcpServers // {}) + $desired)' "$f" > "$tmp"; then
            chmod 600 "$tmp"
            $DRY_RUN_CMD mv "$tmp" "$f"
          fi
          rm -f "$tmp"
        fi
      fi
    '';

  # In-place jq merge into ~/.gemini/config/mcp_config.json (creates if absent/0-byte, preserves
  # unrelated servers and top-level keys, skips symlinks, chmod 600, idempotent).
  mkAntigravityMergeScript =
    pkgs: renderedServers:
    let
      desiredJson = builtins.toJSON renderedServers;
    in
    ''
      dir="$HOME/.gemini/config"
      f="$dir/mcp_config.json"
      if [ ! -L "$f" ]; then
        $DRY_RUN_CMD mkdir -p "$dir"
        desired=${lib.escapeShellArg desiredJson}
        if [ -s "$f" ] && ${pkgs.jq}/bin/jq -e 'type == "object"' "$f" >/dev/null 2>&1; then
          base="$f"
          changed=$(${pkgs.jq}/bin/jq -n --argjson desired "$desired" --slurpfile cur "$f" '
            ($cur[0].mcpServers // {}) as $ms |
            ($desired | to_entries | any(. as $e | ($ms[$e.key] // null) != $e.value))
          ' 2>/dev/null || echo "true")
        else
          base=""
          changed="true"
        fi
        if [ "$changed" = "true" ]; then
          tmp="$(mktemp "$dir/mcp_config.json.mcp.XXXXXX")"
          if [ -n "$base" ]; then
            ${pkgs.jq}/bin/jq --argjson desired "$desired" '.mcpServers = ((.mcpServers // {}) + $desired)' "$base" > "$tmp"
          else
            ${pkgs.jq}/bin/jq -n --argjson desired "$desired" '{mcpServers: $desired}' > "$tmp"
          fi
          chmod 600 "$tmp"
          $DRY_RUN_CMD mv "$tmp" "$f"
          rm -f "$tmp"
        fi
      fi
    '';
}
