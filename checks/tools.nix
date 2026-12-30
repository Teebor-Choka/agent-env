# checks/tools.nix
# Packaged tools: the codebase-memory watchdog, the context-mode plugin and its option, the statusline.
{
  self,
  nixpkgs,
  lib,
  system,
  pkgs,
}:
{
  # The cbm-heal watchdog (agentic.codebaseMemory): restarts the codebase-memory-mcp daemon on the
  # -32001 wedge error only, and exits quietly when the server is not installed. Runs the packaged
  # script against stub binaries. See tests/cbm-heal-suite.sh.
  cbm-heal =
    let
      cbmHeal = import ../modules/cbm-heal.nix { inherit pkgs; };
    in
    pkgs.runCommand "cbm-heal" { nativeBuildInputs = [ pkgs.bash ]; } ''
      bash ${../tests/cbm-heal-suite.sh} ${cbmHeal}/bin/cbm-heal
      touch "$out"
    '';

  # The packaged context-mode plugin (home.contextMode): store node in every command, the real
  # hook and MCP server run. See tests/context-mode-suite.sh.
  context-mode =
    let
      # ELv2 is an unfree license in nixpkgs: allow this one package, nothing else.
      unfreePkgs = import nixpkgs {
        inherit system;
        config.allowUnfreePredicate = p: lib.getName p == "context-mode-plugin";
      };
      plugin = import ../modules/context-mode.nix { pkgs = unfreePkgs; };
      strippedPlugin = import ../modules/context-mode.nix {
        pkgs = unfreePkgs;
        disableHooks = [
          "UserPromptSubmit"
          "SessionStart"
        ];
      };
    in
    pkgs.runCommand "context-mode"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.jq
          pkgs.coreutils
        ];
      }
      ''
        bash ${../tests/context-mode-suite.sh} ${plugin} ${pkgs.nodejs_24}/bin/node
        jq -e '.hooks | (has("UserPromptSubmit") | not) and (has("SessionStart") | not) and has("PreToolUse") and has("PostToolUse")' \
          ${strippedPlugin}/hooks/claude-code.json >/dev/null
        touch "$out"
      '';

  # home.antigravity: installs the agy CLI only. The profile gets exactly the configured package, and the
  # assertion refuses a package whose mainProgram is not agy (the IDE, which ships an app bundle).
  # Stubs stand in for home-manager's options (this flake has no home-manager input).
  antigravity-cli =
    let
      stubs = {
        options.home.packages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
        };
        options.assertions = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
        };
      };
      agy = pkgs.runCommand "agy" { meta.mainProgram = "agy"; } "mkdir -p $out/bin; touch $out/bin/agy";
      ide = pkgs.runCommand "antigravity" { meta.mainProgram = "antigravity"; } "mkdir -p $out";
      evalWith =
        extra:
        (lib.evalModules {
          specialArgs = { inherit pkgs; };
          modules = [
            ../modules/home/antigravity.nix
            stubs
            { config.home.antigravity = extra; }
          ];
        }).config;
      on = evalWith {
        enable = true;
        package = agy;
      };
      bad = evalWith {
        enable = true;
        package = ide;
      };
      off = evalWith { package = agy; };
      cases = {
        installs-only-the-package = map (p: p.name) on.home.packages == [ "agy" ];
        accepts-agy = builtins.all (a: a.assertion) on.assertions;
        refuses-the-ide = !(builtins.all (a: a.assertion) bad.assertions);
        off-installs-nothing = off.home.packages == [ ];
      };
      failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) cases);
    in
    pkgs.runCommand "antigravity-cli" { } ''
      ${lib.optionalString (failed != [ ]) ''
        echo "failed: ${lib.concatStringsSep ", " failed}" >&2
        exit 1
      ''}
      touch "$out"
    '';

  # home.contextMode.replaceTriggerBytes: the option reaches settings.json's env as
  # CTX_REPLACE_TRIGGER_BYTES, leaves other env keys alone and adds nothing when unset. Evaluated
  # with stubs for the two options it touches (this flake has no home-manager input). A failed
  # evaluation is reported as "eval-error", so a missing option fails an assertion, not the build.
  context-mode-option =
    let
      stubs = {
        options.home.agentPlugins.claudePlugins = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
        };
        options.home.claudeSettings.settings = lib.mkOption {
          type = (pkgs.formats.json { }).type;
          default = { };
        };
      };
      settingsWith =
        extra: more:
        (lib.evalModules {
          specialArgs = { inherit pkgs; };
          modules = [
            ../modules/home/context-mode.nix
            stubs
            {
              config.home.contextMode = {
                enable = true;
                package = pkgs.emptyDirectory;
              }
              // extra;
            }
          ]
          ++ more;
        }).config.home.claudeSettings.settings;
      result =
        x:
        let
          t = builtins.tryEval (builtins.toJSON x);
        in
        if t.success then builtins.fromJSON t.value else "eval-error";
      cases = {
        unset = result (settingsWith { } [ ]);
        set = result (settingsWith { replaceTriggerBytes = 16384; } [ ]);
        merged = result (
          settingsWith { replaceTriggerBytes = 16384; } [
            { config.home.claudeSettings.settings.env.A = "1"; }
          ]
        );
        zero = result (settingsWith { replaceTriggerBytes = 0; } [ ]);
        disabled = result (
          settingsWith {
            enable = false;
            replaceTriggerBytes = 16384;
          } [ ]
        );
        conflict = result (
          settingsWith { replaceTriggerBytes = 16384; } [
            { config.home.claudeSettings.settings.env.CTX_REPLACE_TRIGGER_BYTES = "1"; }
          ]
        );
      };
    in
    pkgs.runCommand "context-mode-option"
      {
        nativeBuildInputs = [
          pkgs.jq
          pkgs.coreutils
        ];
      }
      ''
        fail=0
        ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected $2, got $3"; fail=1; fi; }
        cases='${builtins.toJSON cases}'
        get() { printf '%s' "$cases" | jq -c "$1"; }
        ok "unset adds nothing to settings" '{}' "$(get .unset)"
        ok "set reaches env as a string" '{"env":{"CTX_REPLACE_TRIGGER_BYTES":"16384"}}' "$(get .set)"
        ok "other env keys survive" '{"env":{"A":"1","CTX_REPLACE_TRIGGER_BYTES":"16384"}}' "$(get .merged)"
        ok "zero is rejected" '"eval-error"' "$(get .zero)"
        ok "a disabled module adds nothing" '{}' "$(get .disabled)"
        ok "a second value for the same key is a loud conflict" '"eval-error"' "$(get .conflict)"
        [ "$fail" = 0 ]
        touch "$out"
      '';

  # The Claude Code statusline (home.claudeStatusline): cost, context size, context-mode and
  # headroom savings. The tests run the packaged script against a fake HOME.
  claude-statusline =
    let
      statusline = import ../modules/claude-statusline.nix { inherit pkgs; };
    in
    pkgs.runCommand "claude-statusline" { nativeBuildInputs = [ pkgs.python3 ]; } ''
      python3 -m unittest discover -s ${../modules/claude-statusline} -p 'test_*.py'
      test -x ${statusline}/bin/claude-statusline
      touch "$out"
    '';

  # agentic.codebaseMemory.antigravity: registers codebase-memory-mcp in ~/.gemini/config/mcp_config.json
  # only when the flag is on, and handles missing, 0-byte, existing, idempotent and symlinked files.
  antigravity-mcp =
    let
      fakeSelf = {
        overlays.default = _: _: { };
        homeModules.agentic = { };
      };
      fakePkgs = pkgs // {
        codebase-memory-mcp = pkgs.emptyDirectory;
      };
      hmLib = lib // {
        hm.dag.entryAfter = after: data: { inherit after data; };
      };
      evalWith =
        antigravity:
        lib.evalModules {
          specialArgs = {
            pkgs = fakePkgs;
            lib = hmLib;
          };
          modules = [
            (import ../modules/agentic.nix {
              self = fakeSelf;
              isLinuxHost = true;
            })
            {
              options.assertions = lib.mkOption {
                type = lib.types.listOf lib.types.attrs;
                default = [ ];
              };
              options.nixpkgs.overlays = lib.mkOption {
                type = lib.types.listOf lib.types.unspecified;
                default = [ ];
              };
              options.environment.systemPackages = lib.mkOption {
                type = lib.types.listOf lib.types.package;
                default = [ ];
              };
              options.environment.shellInit = lib.mkOption {
                type = lib.types.lines;
                default = "";
              };
              options.environment.interactiveShellInit = lib.mkOption {
                type = lib.types.lines;
                default = "";
              };
              options.systemd.services = lib.mkOption {
                type = lib.types.attrsOf lib.types.unspecified;
                default = { };
              };
              options.home-manager.sharedModules = lib.mkOption {
                type = lib.types.listOf lib.types.unspecified;
                default = [ ];
              };
              options.home-manager.users = lib.mkOption {
                type = lib.types.attrsOf (
                  lib.types.submoduleWith {
                    specialArgs = {
                      lib = hmLib;
                      pkgs = fakePkgs;
                    };
                    modules = [
                      {
                        options.home.activation = lib.mkOption {
                          type = lib.types.attrsOf lib.types.attrs;
                          default = { };
                        };
                      }
                    ];
                  }
                );
                default = { };
              };
              config.agentic = {
                user = "t";
                codebaseMemory = {
                  enable = true;
                  inherit antigravity;
                };
              };
            }
          ];
        };
      offAct = (evalWith false).config.home-manager.users.t.home.activation;
      onAct = (evalWith true).config.home-manager.users.t.home.activation;
      scriptFile = pkgs.writeText "antigravity-mcp-act.sh" onAct.antigravityMcpCodebaseMemory.data;
    in
    assert lib.assertMsg (
      !(offAct ? antigravityMcpCodebaseMemory)
    ) "codebaseMemory.antigravity=false must not add antigravityMcpCodebaseMemory";
    pkgs.runCommand "antigravity-mcp"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.jq
          pkgs.coreutils
        ];
      }
      ''
        bash ${../tests/antigravity-mcp-suite.sh} ${scriptFile}
        touch "$out"
      '';

  # overlays.default must not let nixpkgs pin CLAUDE_CODE_CERT_STORE=system in claude-code's
  # wrapper (on macOS that reads only /Library/Keychains/System.keychain and drops bundled roots,
  # breaking TLS verification). Leaving the env var unset keeps Claude Code's upstream default
  # (`bundled,system`) while still honoring an explicit caller-set CLAUDE_CODE_CERT_STORE.
  claude-code-cert-store =
    let
      overlaid = import nixpkgs {
        inherit system;
        config.allowUnfreePredicate = p: lib.getName p == "claude-code";
        overlays = [ self.overlays.default ];
      };
      applyOverlay =
        drv:
        let
          fakePrev = pkgs // {
            claude-code = drv;
          };
        in
        (self.overlays.default fakePrev fakePrev).claude-code or drv;
      # Synthetic prev.claude-code variants covering middle flag (nixpkgs-26.05-darwin), quoted
      # trailing flag (no backslash), and postInstall-only (no installPhase attr).
      middlePatched = applyOverlay (
        pkgs.stdenv.mkDerivation {
          pname = "claude-code";
          version = "0.0.0-test";
          dontUnpack = true;
          installPhase = ''
            runHook preInstall
            wrapProgram $out/bin/claude \
              --set USE_BUILTIN_RIPGREP 0 \
              --set-default CLAUDE_CODE_CERT_STORE system \
              --prefix PATH : /bin
            runHook postInstall
          '';
        }
      );
      trailingPatched = applyOverlay (
        pkgs.stdenv.mkDerivation {
          pname = "claude-code";
          version = "0.0.0-test";
          dontUnpack = true;
          installPhase = ''
            runHook preInstall
            wrapProgram $out/bin/claude \
              --set USE_BUILTIN_RIPGREP 0 \
              --set-default 'CLAUDE_CODE_CERT_STORE' 'system'
            runHook postInstall
          '';
        }
      );
      postInstallPatched = applyOverlay (
        pkgs.stdenv.mkDerivation {
          pname = "claude-code";
          version = "0.0.0-test";
          dontUnpack = true;
          postInstall = ''
            wrapProgram $out/bin/claude \
              --set USE_BUILTIN_RIPGREP 0 \
              --set-default "CLAUDE_CODE_CERT_STORE" "system" \
              --prefix PATH : /bin
          '';
        }
      );
      middlePhase = middlePatched.installPhase or "";
      trailingPhase = trailingPatched.installPhase or "";
      postPhase = postInstallPatched.postInstall or "";
      realPhase = (overlaid.claude-code.installPhase or "") + (overlaid.claude-code.postInstall or "");
      cases = {
        strips-middle-flag = !(lib.hasInfix "CLAUDE_CODE_CERT_STORE" middlePhase);
        keeps-other-wrapper-flags = lib.hasInfix "USE_BUILTIN_RIPGREP" middlePhase;
        keeps-prefix-path = lib.hasInfix "--prefix PATH : /bin" middlePhase;
        strips-quoted-trailing-flag = !(lib.hasInfix "CLAUDE_CODE_CERT_STORE" trailingPhase);
        strips-dangling-backslash = !(lib.hasInfix "USE_BUILTIN_RIPGREP 0 \\" trailingPhase);
        strips-postInstall-flag = !(lib.hasInfix "CLAUDE_CODE_CERT_STORE" postPhase);
        does-not-synthesize-installPhase = !(postInstallPatched ? installPhase);
        real-package-clean = !(lib.hasInfix "CLAUDE_CODE_CERT_STORE" realPhase);
        preserves-pname = lib.getName overlaid.claude-code == "claude-code";
      };
      failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) cases);
    in
    pkgs.runCommand "claude-code-cert-store" { nativeBuildInputs = [ pkgs.bash ]; } ''
      ${lib.optionalString (failed != [ ]) ''
        echo "failed: ${lib.concatStringsSep ", " failed}" >&2
        exit 1
      ''}
      bash -n ${pkgs.writeText "middle.sh" middlePhase}
      bash -n ${pkgs.writeText "trailing.sh" trailingPhase}
      bash -n ${pkgs.writeText "post.sh" postPhase}
      touch "$out"
    '';

  # agentic.mcpServers, agentic.memory, and sandbox.mcpServers: renders stdio + Streamable HTTP
  # entries across Claude Code, Antigravity, OpenCode, and Codex, refuses raw bearer literals and
  # plaintext non-loopback URLs, and runs the live activation merge suite in tests/mcp-servers-suite.sh.
  mcp-servers =
    let
      fakeSelf = {
        overlays.default = _: _: { };
        homeModules.agentic = { };
      };
      fakePkgs = pkgs // {
        agentic-tools = pkgs.emptyDirectory;
        claude-code = pkgs.emptyDirectory;
        codebase-memory-mcp = pkgs.emptyDirectory;
        codex = pkgs.emptyDirectory;
        omp = pkgs.emptyDirectory;
        opencode = pkgs.emptyDirectory;
      };
      hmLib = lib // {
        hm.dag.entryAfter = after: data: { inherit after data; };
      };
      agenticStubs = {
        options.assertions = lib.mkOption {
          type = lib.types.listOf lib.types.attrs;
          default = [ ];
        };
        options.nixpkgs.overlays = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
        };
        options.environment.systemPackages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
        };
        options.environment.shellInit = lib.mkOption {
          type = lib.types.lines;
          default = "";
        };
        options.environment.interactiveShellInit = lib.mkOption {
          type = lib.types.lines;
          default = "";
        };
        options.systemd.services = lib.mkOption {
          type = lib.types.attrsOf lib.types.unspecified;
          default = { };
        };
        options.home-manager.sharedModules = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
        };
        options.home-manager.users = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submoduleWith {
              specialArgs = {
                lib = hmLib;
                pkgs = fakePkgs;
              };
              modules = [
                {
                  options.home.activation = lib.mkOption {
                    type = lib.types.attrsOf lib.types.attrs;
                    default = { };
                  };
                  options.home.file = lib.mkOption {
                    type = lib.types.attrsOf (
                      lib.types.submodule {
                        options.text = lib.mkOption {
                          type = lib.types.str;
                          default = "";
                        };
                      }
                    );
                    default = { };
                  };
                }
              ];
            }
          );
          default = { };
        };
      };
      evalAgentic =
        extra:
        (lib.evalModules {
          specialArgs = {
            pkgs = fakePkgs;
            lib = hmLib;
          };
          modules = [
            (import ../modules/agentic.nix {
              self = fakeSelf;
              isLinuxHost = true;
            })
            agenticStubs
            {
              config.agentic = {
                user = "t";
              }
              // extra;
            }
          ];
        }).config;

      hostCfg = evalAgentic {
        ephemeralDisk = false;
        memory = {
          enable = true;
          gatewayUrl = "https://memory.example.internal/";
          tokenCommand = "echo fresh-test-token";
        };
        mcpServers.custom-stdio = {
          transport = "stdio";
          command = "custom-mcp";
          args = [ "--flag" ];
          env.MODE = "ro";
        };
      };
      guestCfg = evalAgentic {
        enable = true;
        ephemeralDisk = true;
        tools = [
          "claude"
          "opencode"
          "codex"
        ];
        memory = {
          enable = true;
          gatewayUrl = "https://memory.example.internal";
        };
      };
      badSecret = evalAgentic {
        mcpServers.leaked = {
          transport = "http";
          url = "https://mcp.example.internal/mcp";
          headers.Authorization = "Bearer literal_secret_value";
        };
      };
      badHttp = evalAgentic {
        mcpServers.plaintext = {
          transport = "http";
          url = "http://mcp.example.internal/mcp";
        };
      };
      badLoopbackSpoofIp = evalAgentic {
        mcpServers.spoof-ip = {
          transport = "http";
          url = "http://127.0.0.1.attacker.example/mcp";
        };
      };
      badLoopbackSpoofHost = evalAgentic {
        mcpServers.spoof-host = {
          transport = "http";
          url = "http://localhost.attacker.example/mcp";
        };
      };
      goodLoopbackPort = evalAgentic {
        mcpServers.local-port = {
          transport = "http";
          url = "http://127.0.0.1:8443/mcp";
        };
      };
      badShellBank = evalAgentic {
        memory = {
          enable = true;
          gatewayUrl = "https://memory.example.internal";
          traceBank = "$(echo pwned)";
        };
      };
      badEnvVar = evalAgentic {
        mcpServers.bad-env = {
          transport = "http";
          url = "https://mcp.example.internal/mcp";
          bearerTokenEnvVar = "1INVALID";
        };
      };
      badMixed = evalAgentic {
        mcpServers.mixed = {
          transport = "stdio";
          command = "foo";
          url = "https://mcp.example.internal/mcp";
        };
      };

      sandboxStubs = {
        options.assertions = lib.mkOption {
          type = lib.types.listOf lib.types.attrs;
          default = [ ];
        };
        options.nixpkgs.overlays = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
        };
        options.nixpkgs.config.allowUnfreePredicate = lib.mkOption {
          type = lib.types.unspecified;
          default = _: false;
        };
        options.users.users = lib.mkOption {
          type = lib.types.attrsOf lib.types.unspecified;
          default = { };
        };
        options.environment.systemPackages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
        };
        options.environment.variables = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
        };
        options.systemd.tmpfiles.rules = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
        options.systemd.services = lib.mkOption {
          type = lib.types.attrsOf lib.types.unspecified;
          default = { };
        };
      };
      sbCfg =
        (lib.evalModules {
          specialArgs = {
            pkgs = fakePkgs;
          };
          modules = [
            (import ../modules/sandbox.nix { self = fakeSelf; })
            sandboxStubs
            {
              config.sandbox = {
                tools = [
                  "claude"
                  "codex"
                ];
                compression = false;
                mcpServers.agent-memory = {
                  transport = "http";
                  url = "https://memory.example.internal/mcp";
                  bearerTokenEnvVar = "MEMORY_TOKEN";
                };
              };
            }
          ];
        }).config;

      tmpfileTarget =
        rel:
        let
          prefix = "C /home/user/${rel} 0644 user users - ";
          matching = lib.filter (r: lib.hasPrefix prefix r) sbCfg.systemd.tmpfiles.rules;
        in
        lib.removePrefix prefix (builtins.head matching);

      refreshPkg = builtins.head (
        lib.filter (p: (p.name or "") == "memory-refresh-token") hostCfg.environment.systemPackages
      );

      claudeAct = pkgs.writeText "mcp-claude-act.sh" hostCfg.home-manager.users.t.home.activation.claudeMcpServers.data;
      agyAct = pkgs.writeText "mcp-agy-act.sh" hostCfg.home-manager.users.t.home.activation.antigravityMcpServers.data;
      guestClaude =
        pkgs.writeText "guest-claude.json"
          guestCfg.home-manager.users.t.home.file.".claude.json".text;
      guestOpencode =
        pkgs.writeText "guest-opencode.json"
          guestCfg.home-manager.users.t.home.file.".config/opencode/opencode.json".text;
      guestCodex =
        pkgs.writeText "guest-codex.toml"
          guestCfg.home-manager.users.t.home.file.".codex/config.toml".text;
      sbClaude = tmpfileTarget ".claude.json";
      sbCodex = tmpfileTarget ".codex/config.toml";

      allOk = xs: builtins.all (a: a.assertion) xs;
      assertionChecks = {
        host-valid = allOk hostCfg.assertions;
        guest-valid = allOk guestCfg.assertions;
        sandbox-valid = allOk sbCfg.assertions;
        rejects-raw-bearer = !(allOk badSecret.assertions);
        rejects-non-loopback-http = !(allOk badHttp.assertions);
        rejects-loopback-spoof-ip = !(allOk badLoopbackSpoofIp.assertions);
        rejects-loopback-spoof-host = !(allOk badLoopbackSpoofHost.assertions);
        accepts-loopback-port = allOk goodLoopbackPort.assertions;
        rejects-shell-metachars-in-bank = !(allOk badShellBank.assertions);
        rejects-invalid-env-var = !(allOk badEnvVar.assertions);
        rejects-mixed-stdio-url = !(allOk badMixed.assertions);
        shell-init-exports-gateway = lib.hasInfix "export MEMORY_GATEWAY_URL=${lib.escapeShellArg "https://memory.example.internal"}" hostCfg.environment.shellInit;
        shell-init-exports-trace-bank = lib.hasInfix "export MEMORY_TRACE_BANK=${lib.escapeShellArg "work/traces"}" hostCfg.environment.shellInit;
        shell-init-quotes-metachars = lib.hasInfix "export MEMORY_TRACE_BANK='$(echo pwned)'" badShellBank.environment.shellInit;
      };
      failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) assertionChecks);
    in
    pkgs.runCommand "mcp-servers"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.jq
          pkgs.coreutils
          pkgs.gnugrep
        ];
      }
      ''
        ${lib.optionalString (failed != [ ]) ''
          echo "assertion checks failed: ${lib.concatStringsSep ", " failed}" >&2
          exit 1
        ''}
        bash ${../tests/mcp-servers-suite.sh} \
          ${claudeAct} \
          ${agyAct} \
          ${guestClaude} \
          ${guestOpencode} \
          ${guestCodex} \
          ${sbClaude} \
          ${sbCodex} \
          ${refreshPkg}/bin/memory-refresh-token
        touch "$out"
      '';

  # Unified sandbox profiles: pure lib.mkAgentBundle + lib.mkProfileCatalog + generic
  # sandbox-stage-inputs + 5-harness (claude, antigravity, omp, codex, opencode) ACP wiring.
  sandbox-profiles =
    let
      demoMarketplace = ../tests/fixtures/sandbox-profiles/marketplace;
      looseSkill = ../tests/fixtures/sandbox-profiles/loose-skill;
      fakeAgentPolicy = pkgs.writeShellScriptBin "agent-policy" "echo single";
      bundle = self.lib.mkAgentBundle {
        inherit pkgs;
        marketplaces = [ { src = "${demoMarketplace}"; } ];
        looseSkills = [ "${looseSkill}" ];
        instructions = pkgs.writeText "AGENTS.md" "# Global Instructions\n";
        policyFile = pkgs.writeText "policy.md" "mode: single\n";
        extraBin = [ fakeAgentPolicy ];
        claudeSettings = {
          env.TEST_KEY = "1";
        };
      };
      catalogRes = self.lib.mkProfileCatalog {
        inherit lib;
        profiles = {
          claude-demo = {
            description = "Claude full ACP profile";
            harness = {
              kind = "claude";
              command = [ "claude-agent-acp" ];
              acp = true;
            };
            models = {
              default = "claude-sonnet-4-6";
              supported = [
                "claude-sonnet-4-6"
                "claude-opus-4-6"
              ];
              tiers = {
                execution = "claude-sonnet-4-6";
                reasoning = "claude-opus-4-6";
              };
            };
            capabilities = [
              "swe"
              "memory"
            ];
            runtime = {
              mem = 2560;
              vcpu = 2;
              egress = [ "api.anthropic.com:443" ];
              auth = {
                kind = "secret-env";
                name = "CLAUDE_CODE_OAUTH_TOKEN";
              };
              memory = {
                enable = true;
                vsockPort = 5005;
              };
            };
          };
          agy-demo = {
            description = "Antigravity ACP profile";
            harness = {
              kind = "antigravity";
              command = [ "agy-acp" ];
              acp = true;
            };
            models = {
              default = "gemini-helium-high";
              supported = [ "gemini-helium-high" ];
              tiers = {
                reasoning = "gemini-helium-high";
              };
            };
            capabilities = [ "swe" ];
            runtime = {
              mem = 2560;
              vcpu = 2;
              egress = [
                "oauth2.googleapis.com:443"
                "cloudcode-pa.googleapis.com:443"
                "daily-cloudcode-pa.googleapis.com:443"
                "generativelanguage.googleapis.com:443"
              ];
              auth = {
                kind = "ro-input-dir";
                name = "agy-auth";
              };
            };
          };
          omp-demo = {
            description = "oh-my-pi profile";
            harness = {
              kind = "omp";
              command = [ "omp" ];
              acp = false;
            };
            models = {
              default = "openrouter/deepseek/deepseek-v4.1-flash-1017";
              supported = [ "openrouter/deepseek/deepseek-v4.1-flash-1017" ];
              tiers = {
                execution = "openrouter/deepseek/deepseek-v4.1-flash-1017";
              };
            };
            capabilities = [ "swe" ];
            runtime = {
              mem = 2560;
              vcpu = 2;
              egress = [ "openrouter.ai:443" ];
              auth = {
                kind = "secret-env";
                name = "OPENROUTER_API_KEY";
              };
            };
          };
        };
      };
      badMemRejected =
        !(builtins.tryEval
          (self.lib.mkProfileCatalog {
            inherit lib;
            profiles.bad-qemu-2gb = {
              description = "Bad exact 2048 MiB QEMU profile";
              harness = {
                kind = "claude";
                command = [ "claude-agent-acp" ];
                acp = true;
              };
              models = {
                default = "m";
                supported = [ "m" ];
                tiers = { };
              };
              capabilities = [ ];
              runtime = {
                mem = 2048;
                vcpu = 2;
                egress = [ ];
                auth = {
                  kind = "none";
                  name = "";
                };
              };
            };
          }).catalogJson
        ).success;

      badPortRejected =
        !(builtins.tryEval
          (self.lib.mkProfileCatalog {
            inherit lib;
            profiles.bad-port = {
              description = "Bad port > 65535";
              harness = {
                kind = "claude";
                command = [ "claude-agent-acp" ];
                acp = true;
              };
              models = {
                default = "m";
                supported = [ "m" ];
                tiers = { };
              };
              capabilities = [ ];
              runtime = {
                mem = 2560;
                vcpu = 2;
                egress = [ "api.anthropic.com:99999" ];
                auth = {
                  kind = "none";
                  name = "";
                };
              };
            };
          }).catalogJson
        ).success;

      fakeSelf = self // {
        overlays.default = _: p: {
          claude-code = pkgs.runCommand "claude-code-stub" { } ''
            mkdir -p $out/bin
            printf '#!/bin/sh\ntrue\n' >$out/bin/claude
            chmod +x $out/bin/claude
          '';
          antigravity-cli = pkgs.writeShellScriptBin "agy" "true";
          claude-agent-acp = pkgs.writeShellScriptBin "claude-agent-acp" "true";
          codex-acp = pkgs.writeShellScriptBin "codex-acp" "true";
          codebase-memory-mcp = pkgs.writeShellScriptBin "codebase-memory-mcp" "true";
          opencode = pkgs.writeShellScriptBin "opencode" "true";
          codex = pkgs.writeShellScriptBin "codex" "true";
          omp = pkgs.writeShellScriptBin "omp" "true";
          agentic-tools = pkgs.writeShellScriptBin "headroom" "true";
        };
      };
      sbStubs = {
        options.nixpkgs.overlays = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
        };
        options.nixpkgs.config.allowUnfreePredicate = lib.mkOption {
          type = lib.types.unspecified;
          default = _: false;
        };
        options.users.users = lib.mkOption {
          type = lib.types.attrsOf lib.types.unspecified;
          default = { };
        };
        options.environment.systemPackages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
        };
        options.environment.variables = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
        };
        options.environment.shellInit = lib.mkOption {
          type = lib.types.lines;
          default = "";
        };
        options.programs.bash.loginShellInit = lib.mkOption {
          type = lib.types.lines;
          default = "";
        };
        options.systemd.tmpfiles.rules = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
        options.systemd.services = lib.mkOption {
          type = lib.types.attrsOf lib.types.unspecified;
          default = { };
        };
        options.assertions = lib.mkOption {
          type = lib.types.listOf lib.types.attrs;
          default = [ ];
        };
      };
      fakePkgs = pkgs // (fakeSelf.overlays.default pkgs pkgs);
      evalSb =
        sandboxCfg:
        (lib.evalModules {
          specialArgs = {
            pkgs = fakePkgs;
          };
          modules = [
            (import ../modules/sandbox.nix { self = fakeSelf; })
            sbStubs
            { config.sandbox = sandboxCfg; }
          ];
        }).config;

      allSb = evalSb {
        tools = [
          "claude"
          "antigravity"
          "omp"
          "codex"
          "opencode"
        ];
        acp = true;
        compression = false;
        inherit bundle;
        targetHomes = [
          {
            home = "/root";
            user = "root";
            group = "root";
          }
          {
            home = "/home/user";
            user = "user";
            group = "users";
          }
        ];
        injectFiles = [
          {
            path = "/etc/sandbox-note";
            text = "hello\n";
            mode = "0644";
            writable = false;
          }
        ];
        stageInputs = [
          {
            from = "agy-auth";
            to = ".gemini/antigravity-cli";
            singleFileName = "oauth_creds.json";
            stripSubdir = "antigravity-cli";
            envOnPresent.AGY_CLI_FORCE_FILE_TOKEN_STORAGE = "1";
          }
        ];
        memory = {
          enable = true;
          gatewayUrl = "http://127.0.0.1:5005";
        };
      };

      findPkg =
        name: builtins.head (lib.filter (p: (p.name or "") == name) allSb.environment.systemPackages);
      claudeAcpPkg = findPkg "claude-agent-acp";
      claudeWrapPkg = findPkg "claude";
      agyAcpPkg = findPkg "agy-acp";
      rulesStr = lib.concatStringsSep "\n" allSb.systemd.tmpfiles.rules;
      catalogFile = pkgs.writeText "sandy-profiles.json" catalogRes.catalogJson;
      allOk = xs: builtins.all (a: a.assertion) xs;
    in
    assert lib.assertMsg badMemRejected "mkProfileCatalog must reject exact 2048 MiB (microvm.nix#171)";
    assert lib.assertMsg badPortRejected "mkProfileCatalog must reject egress ports > 65535";
    assert lib.assertMsg (allOk allSb.assertions) "allSb sandbox assertions failed";
    assert lib.assertMsg (lib.hasInfix "/root/.claude/CLAUDE.md" rulesStr)
      "bundle missing /root/.claude/CLAUDE.md";
    assert lib.assertMsg (lib.hasInfix "/home/user/.gemini/GEMINI.md" rulesStr)
      "bundle missing /home/user/.gemini/GEMINI.md";
    assert lib.assertMsg (lib.hasInfix "/root/.omp/agent/mcp.json" rulesStr)
      "sandbox missing /root/.omp/agent/mcp.json";
    assert lib.assertMsg (lib.hasInfix "/etc/sandbox-note" rulesStr)
      "injectFiles missing /etc/sandbox-note";
    assert lib.assertMsg (
      (allSb.environment.variables.AGY_CLI_FORCE_FILE_TOKEN_STORAGE or "") == "1"
    ) "antigravity sandbox must set AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1";
    assert lib.assertMsg (lib.hasInfix "sandbox-stage-inputs" allSb.programs.bash.loginShellInit)
      "stageInputs must hook loginShellInit";
    pkgs.runCommand "sandbox-profiles"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.jq
          pkgs.coreutils
          pkgs.findutils
          pkgs.gnugrep
        ];
      }
      ''
        bash ${../tests/sandbox-profiles-suite.sh} \
          ${../modules/stage-inputs.sh} \
          ${bundle} \
          ${catalogFile} \
          ${claudeAcpPkg}/bin/claude-agent-acp \
          ${claudeWrapPkg}/bin/claude \
          ${agyAcpPkg}/bin/agy-acp
        touch "$out"
      '';
}
