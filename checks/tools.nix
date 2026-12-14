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
}
