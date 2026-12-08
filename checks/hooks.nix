# checks/hooks.nix
# Hook manifest, harness tables, shims, settings merge, config compare and e2e render suites.
{ lib, pkgs }:
{
  # Unit test for the plugin marketplace normalizer: evaluated here (the sandbox has no nix),
  # then compared by the suite's jq checks. See tests/agent-plugins-suite.sh.
  agent-plugins-lib =
    let
      fix = "${../tests/fixtures/agent-plugins}";
      l = import ../modules/home/agent-plugins-lib.nix { inherit lib; };
      ps = l.normalize {
        src = fix;
        exclude = [ "skipme" ];
      };
      names = [
        "alpha"
        "swe-workflows"
      ];
      records = pkgs.writeText "agent-plugins.json" (
        builtins.toJSON {
          names = map (p: p.name) ps;
          byName = lib.listToAttrs (map (p: lib.nameValuePair p.name p) ps);
          manifest = l.marketplaceManifest {
            name = "agent-env";
            inherit names;
          };
          codex = l.codexConfig {
            marketplace = "agent-env";
            path = "/store/mk";
            inherit names;
          };
        }
      );
    in
    pkgs.runCommand "agent-plugins-lib"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.jq
        ];
      }
      ''
        bash ${../tests/agent-plugins-suite.sh} ${records} ${fix}
        touch "$out"
      '';

  # Neutral hook manifest -> Claude hooks.json (agent-plugins-lib `renderClaudeHooks`). Cases are
  # evaluated here (the sandbox has no nix), then compared by the suite's jq checks.
  hooks-render =
    let
      fix = "${../tests/fixtures/hooks}";
      cases = pkgs.writeText "hooks-cases.json" (
        builtins.toJSON (import ../tests/hooks-cases.nix { inherit lib fix; })
      );
    in
    pkgs.runCommand "hooks-render"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.jq
        ];
      }
      ''
        bash ${../tests/hooks-render-suite.sh} ${cases} ${fix}
        touch "$out"
      '';

  # Rendered-vs-live Claude config comparison (modules/home/claude-config-compare.sh): generated
  # dirs, declared settings keys, secrets and runtime state. See tests/config-compare-suite.sh.
  config-compare =
    pkgs.runCommand "config-compare"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.jq
          pkgs.diffutils
          pkgs.findutils
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.gnused
        ];
      }
      ''
        bash ${../tests/config-compare-suite.sh} ${../modules/home/claude-config-compare.sh} ${../modules/home/claude-config-classes.json} ${../tests/fixtures/config-compare}
        touch "$out"
      '';
  # Per-harness hook tables, the Codex renderer and the hook x harness coverage matrix
  # (agent-hooks-lib.nix). Cases are evaluated here, compared by the suite's jq checks.
  hooks-harness =
    let
      fix = "${../tests/fixtures/hooks}";
      cases = pkgs.writeText "harness-cases.json" (
        builtins.toJSON (import ../tests/harness-cases.nix { inherit lib fix; })
      );
    in
    pkgs.runCommand "hooks-harness"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.jq
        ];
      }
      ''
        bash ${../tests/harness-suite.sh} ${cases} ${fix}
        touch "$out"
      '';

  # The neutral hook runtime and the oh-my-pi and Pi shims (modules/hooks-runtime): real sh hook
  # scripts against a fake host. See tests/shims-suite.mjs.
  hooks-shims =
    let
      hooksPlugins = import ../modules/home/agent-plugins-lib.nix { inherit lib; };
      hooksLib = import ../modules/home/agent-hooks-lib.nix {
        inherit lib;
        plugins = hooksPlugins;
      };
      # Only the suite and the runtime it imports, not the whole repo.
      shimsSrc = lib.fileset.toSource {
        root = ../.;
        fileset = lib.fileset.unions [
          ../tests/shims-suite.mjs
          ../modules/hooks-runtime
        ];
      };
      # A plugin root with one executable gate; the suite imports the generated omp shim for it.
      shimRoot = pkgs.runCommand "shim-root" { } ''
        mkdir -p $out/hooks
        printf '#!/bin/sh\necho "from the generated shim" >&2\nexit 2\n' > $out/hooks/deny
        chmod +x $out/hooks/deny
      '';
      shimFile = pkgs.writeText "shim.mjs" (
        hooksLib.renderShim {
          harness = "omp";
          manifest.hooks = [
            {
              id = "g";
              event = "tool.before";
              tools = [ "file.edit" ];
              script = "hooks/deny";
              enforce = "block";
            }
          ];
          root = "${shimRoot}";
          runtime = "${../modules/hooks-runtime}";
        }
      );
    in
    pkgs.runCommand "hooks-shims" { nativeBuildInputs = [ pkgs.nodejs ]; } ''
      export HOME=$TMPDIR
      node ${shimsSrc}/tests/shims-suite.mjs ${shimFile}
      touch "$out"
    '';

  # Merge of declared settings into a live settings.json (modules/home/claude-settings-merge.sh):
  # the script suite, plus home.claudeSettings evaluated with stubs for home-manager's options
  # (this flake has no home-manager input) to check the activation line and the rendered hooks.
  settings-merge =
    let
      evalWith =
        hooksFromPlugins:
        lib.evalModules {
          specialArgs = {
            inherit pkgs;
            lib = lib // {
              hm.dag.entryAfter = after: data: { inherit after data; };
            };
          };
          modules = [
            ../modules/home/claude-settings.nix
            {
              options.home.activation = lib.mkOption {
                type = lib.types.attrsOf lib.types.attrs;
                default = { };
              };
              options.home.homeDirectory = lib.mkOption { type = lib.types.str; };
              options.home.agentPlugins.marketplaces = lib.mkOption {
                type = lib.types.listOf lib.types.attrs;
                default = [ ];
              };
              config.home.homeDirectory = "/home/t";
              config.home.agentPlugins.marketplaces = [
                {
                  src = "${../tests/fixtures/hooks/market}";
                  # the fixtures that exist to fail validation
                  exclude = [
                    "badjson"
                    "ghost"
                    "renamed"
                  ];
                }
              ];
              config.home.claudeSettings = {
                enable = true;
                inherit hooksFromPlugins;
                settings = {
                  model = "opus";
                  env.A = "1";
                };
              };
            }
          ];
        };
      line = e: pkgs.writeText "activation" e.config.home.activation.claudeSettings.data;
      off = line (evalWith false);
      on = line (evalWith true);
      disabled =
        (lib.evalModules {
          specialArgs = {
            inherit pkgs;
            lib = lib // {
              hm.dag.entryAfter = after: data: { inherit after data; };
            };
          };
          modules = [
            ../modules/home/claude-settings.nix
            {
              options.home.activation = lib.mkOption {
                type = lib.types.attrsOf lib.types.attrs;
                default = { };
              };
              options.home.homeDirectory = lib.mkOption { type = lib.types.str; };
              options.home.agentPlugins.marketplaces = lib.mkOption {
                type = lib.types.listOf lib.types.attrs;
                default = [ ];
              };
              config.home.homeDirectory = "/home/t";
            }
          ];
        }).config.home.activation;
    in
    assert lib.assertMsg (disabled == { }) "settings-merge: a disabled module adds an activation step";
    pkgs.runCommand "settings-merge"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.jq
          pkgs.diffutils
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.gnused
        ];
      }
      ''
        bash ${../tests/settings-merge-suite.sh} ${../modules/home/claude-settings-merge.sh}
        fail=0
        ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected $2, got $3"; fail=1; fi; }
        path() { grep -o "/nix/store/[^ ]*$2" "$1" | head -1; }
        ok "the activation line targets the home settings.json" 1 "$(grep -c ' /home/t/.claude/settings.json$' ${off})"
        decl=$(path ${off} claude-settings.json)
        ok "the declared settings reach the merge script" '{"env":{"A":"1"},"model":"opus"}' "$(jq -cS . "$decl")"
        ok "hooks are not rendered by default" 0 "$(grep -c -e --hooks ${off} || true)"
        hk=$(path ${on} claude-hooks.json)
        ok "hooks are passed when asked for" 1 "$(grep -c -e --hooks ${on})"
        ok "a plugin hook points at its plugin-dirs link" \
          '"\"$HOME/.claude/plugin-dirs/gated/hooks/gate.sh\""' "$(jq -c '.PreToolUse[0].hooks[0].command' "$hk")"
        ok "no CLAUDE_PLUGIN_ROOT is left in settings hooks" 0 "$(grep -c CLAUDE_PLUGIN_ROOT "$hk" || true)"
        ok "matchers and timeouts carry through" '"startup|resume" 10' \
          "$(jq -r '.SessionStart[0] | "\"\(.matcher)\" \(.hooks[0].timeout)"' "$hk")"
        [ "$fail" = 0 ]
        touch "$out"
      '';

  # End-to-end smoke test of the plugin render (tests/e2e/render.sh) over a fixture marketplace
  # (tests/fixtures/e2e): copies, the agents/commands/output-styles union with its collision error,
  # the hooks.json union, secret and symlink checks, `claude plugin validate` (skipped without a
  # claude binary: the package is unfree) and the compare against an expected tree. The hook
  # manifests are rendered here (the sandbox has no nix); the suite compares them with jq.
  e2e-render =
    let
      src = lib.fileset.toSource {
        root = ../.;
        fileset = lib.fileset.unions [
          ../tests/e2e
          ../tests/fixtures/e2e
          ../modules/home/claude-config-compare.sh
          ../modules/home/claude-config-classes.json
        ];
      };
      l = import ../modules/home/agent-plugins-lib.nix { inherit lib; };
      hooksRendered = pkgs.writeText "e2e-hooks-rendered.json" (
        builtins.toJSON (
          lib.genAttrs [ "hooky" "styled" ] (
            n:
            l.renderClaudeHooks (
              builtins.fromJSON (builtins.readFile ../tests/fixtures/e2e/plugins/${n}/hooks/manifest.json)
            )
          )
        )
      );
      claude =
        if pkgs ? claude-code && (builtins.tryEval pkgs.claude-code.drvPath).success then
          pkgs.claude-code
        else
          null;
    in
    pkgs.runCommand "e2e-render"
      {
        nativeBuildInputs = [
          pkgs.bats
          pkgs.bash
          pkgs.jq
          pkgs.diffutils
          pkgs.findutils
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.gnused
        ];
        E2E_REPO = "${src}";
        E2E_HOOKS_RENDERED = hooksRendered;
        E2E_CLAUDE = if claude == null then "" else "${claude}/bin/claude";
      }
      ''
        bats ${src}/tests/e2e
        touch "$out"
      '';

}
