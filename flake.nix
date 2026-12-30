{
  description = "Nix packaging for agentic-tooling PyPI packages with no nixpkgs equivalent (headroom-ai)";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    # Source of the packages the agentic overlay grafts in (codebase-memory-mcp, omp). A consumer
    # on a stable nixpkgs follows its own unstable tree here.
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";

    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.uv2nix.follows = "uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-unstable,
      pyproject-nix,
      uv2nix,
      pyproject-build-systems,
      ...
    }:
    let
      inherit (nixpkgs) lib;

      # headroom-ai and its onnxruntime chain ship no macOS wheel (confirmed:
      # PyPI only publishes manylinux_2_28_{x86_64,aarch64} for 0.41.0) -- this flake
      # only ever needs to run on the Linux dev microVM guests that actually install
      # these tools, which are aarch64-linux on this Apple Silicon host (the Mac's
      # vfkit/Virtualization.framework guests) with x86_64-linux kept too since it is a
      # real, independently reachable builder (ws01).
      systems = [
        "aarch64-linux"
        "x86_64-linux"
      ];

      forEachSystem = lib.genAttrs systems;

      mkAgenticTools =
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};

          workspace = uv2nix.lib.workspace.loadWorkspace { workspaceRoot = ./.; };

          overlay = workspace.mkPyprojectOverlay {
            sourcePreference = "wheel";
          };

          pythonSet =
            (pkgs.callPackage pyproject-nix.build.packages {
              python = pkgs.python313;
            }).overrideScope
              (
                lib.composeManyExtensions [
                  pyproject-build-systems.overlays.wheel
                  overlay
                ]
              );
        in
        # One environment carrying headroom and its entry-point scripts on PATH. The name stays
        # `agentic-tools` so the consuming flake's overlay needs no change.
        pythonSet.mkVirtualEnv "agentic-tools-env" workspace.deps.default;

      agenticToolsBySystem = forEachSystem mkAgenticTools;

      # nixpkgs wraps claude-code with `--set-default CLAUDE_CODE_CERT_STORE system`. On macOS,
      # Claude's system store loader reads only /Library/Keychains/System.keychain (missing
      # SystemRootCertificates.keychain), so dropping `bundled` breaks all HTTPS verification.
      # Removing that flag restores Claude Code's upstream default (`bundled,system`) without
      # overriding an explicit CLAUDE_CODE_CERT_STORE set by the caller.
      stripClaudeCertStore =
        let
          isCertLine =
            line:
            builtins.match "[[:space:]]*--set-default[[:space:]]+['\"]?CLAUDE_CODE_CERT_STORE['\"]?[[:space:]]+['\"]?system['\"]?[[:space:]]*\\\\?[[:space:]]*" line
            != null;
          stripTrailingBackslash =
            line:
            let
              m = builtins.match "(.*)\\\\[[:space:]]*" line;
            in
            if m == null then line else builtins.head m;
          stripFlag =
            text:
            let
              step =
                acc: line:
                if isCertLine line then
                  if lib.hasSuffix "\\" (lib.trim line) || acc == [ ] then
                    acc
                  else
                    lib.init acc ++ [ (stripTrailingBackslash (lib.last acc)) ]
                else
                  acc ++ [ line ];
            in
            lib.concatStringsSep "\n" (lib.foldl' step [ ] (lib.splitString "\n" text));
        in
        pkg:
        pkg.overrideAttrs (
          old:
          lib.optionalAttrs (old ? installPhase) { installPhase = stripFlag old.installPhase; }
          // lib.optionalAttrs (old ? postInstall) { postInstall = stripFlag old.postInstall; }
        );

      # Packages every agentic guest or host needs, keyed to prev's platform so one overlay serves the
      # darwin host and the linux guests. agentic-tools is lazily bound: it exists for linux only, and
      # the darwin host runs headroom through uvx instead.
      overlay =
        _final: prev:
        let
          system = prev.stdenv.hostPlatform.system;
          unstable = nixpkgs-unstable.legacyPackages.${system};
          unstableUnfree = import nixpkgs-unstable {
            inherit system;
            config.allowUnfree = true;
          };
        in
        {
          # C11 MCP server that indexes a codebase into a knowledge graph, plus omp and ACP adapters.
          inherit (unstable)
            codebase-memory-mcp
            omp
            codex-acp
            ;
          claude-code = stripClaudeCertStore prev.claude-code;
          # `claude-agent-acp` pulls in unfree `claude-code`; `antigravity-cli` is unfree itself.
          # Evaluate both from `unstableUnfree` so consumers do not hit legacyPackages unfree refusal.
          inherit (unstableUnfree)
            antigravity-cli
            claude-agent-acp
            ;
          agentic-tools = self.packages.${system}.agentic-tools;
          # Headless `t3 serve` for the t3-connect layer, with Claude on its PATH. The desktop wrapper is
          # removed so electron leaves the runtime closure; on darwin the .app bundle symlinks to it, so
          # the removal is Linux only. Its own unstable instance allows the unfree claude-code.
          t3-server =
            let
              unfree = import nixpkgs-unstable {
                inherit system;
                config.allowUnfree = true;
                overlays = [ (_: p: { claude-code = stripClaudeCertStore p.claude-code; }) ];
              };
            in
            unfree.t3code.override {
              t3code-unwrapped = unfree.t3code.unwrapped.overrideAttrs (old: {
                postFixup =
                  (old.postFixup or "")
                  + lib.optionalString prev.stdenv.hostPlatform.isLinux ''
                    rm -f "$out"/bin/t3code-desktop
                  '';
              });
              enableClaude = true;
            };
        };
    in
    {
      overlays.default = overlay;

      # Pure Nix builders (no home-manager, no microvm/sandy): build one store-baked agent bundle
      # across all 5 harnesses and validate/emit JSON profile catalogs for schedulers.
      lib = {
        mkAgentBundle = import ./modules/bundle-lib.nix;
        mkProfileCatalog = import ./modules/profile-lib.nix;
      };

      # The agentic environment (modules/agentic.nix), once per platform: the option trees for
      # services (systemd vs launchd) and shell init differ, so the platform is fixed per export.
      nixosModules.agentic = import ./modules/agentic.nix {
        inherit self;
        isLinuxHost = true;
      };
      # The thinnest agent sandbox (modules/sandbox.nix): the chosen harnesses preconfigured in system
      # locations, no home-manager and no user. For builders that supply only a bare guest, such as
      # `sandy run --flake <this flake> --kind nixos-module --attr sandbox`.
      nixosModules.sandbox = import ./modules/sandbox.nix { inherit self; };
      # The t3-connect layer (docs/decisions/t3-connect-layer.md), guest side: off unless
      # `t3Connect.enable`.
      nixosModules.t3-connect = import ./modules/t3-connect/guest.nix { inherit self; };
      # The whole t3 guest in one import: `sandbox` plus `t3-connect`, wired together. Set
      # `t3Connect.mesh.loginServer`; import it instead of the two it combines.
      nixosModules.t3-sandbox = import ./modules/t3-connect/sandbox.nix { inherit self; };
      # The image-side pieces of a T3 guest only (user, t3, readiness probe, github credential helper):
      # no service, secret or mesh. For builders that start `t3 serve` themselves, such as sandy.
      nixosModules.t3-guest = import ./modules/t3-connect/t3-guest.nix { inherit self; };
      # The same layer's host side, optional and separate: a bridge, NAT and a firewall that give
      # guests public egress only. A guest never imports it.
      nixosModules.t3-connect-host = import ./modules/t3-connect/host.nix { inherit self; };
      darwinModules.agentic = import ./modules/agentic.nix {
        inherit self;
        isLinuxHost = false;
      };
      # home.agentPlugins, home.skillLink, home.swePlugin. Also registered by the modules above.
      homeModules.agentic = ./modules/home;
      # t3-link-vm and t3-unlink-vm, for the machine that runs the T3 app (the delegator). Needs the consumer to apply
      # overlays.default (t3-server) or pass `t3Connect.delegator.package`.
      homeModules.t3-connect-delegator = import ./modules/t3-connect/delegator.nix { inherit self; };

      packages =
        forEachSystem (
          system:
          let
            t3Pkgs = import nixpkgs {
              inherit system;
              overlays = [ self.overlays.default ];
            };
          in
          {
            default = agenticToolsBySystem.${system};
            agentic-tools = agenticToolsBySystem.${system};
            t3-link-vm = import ./modules/t3-connect/link-vm.nix { pkgs = t3Pkgs; };
            t3-unlink-vm = import ./modules/t3-connect/unlink-vm.nix { pkgs = t3Pkgs; };
            t3-mesh-forget = import ./modules/t3-connect/mesh-forget.nix { pkgs = t3Pkgs; };
            t3-run-vm = import ./modules/t3-connect/run-vm.nix { pkgs = t3Pkgs; };
          }
          # Runtime proof of the host network module in two VMs. Needs KVM, so it is a package to run by
          # hand on a KVM host (`nix build .#t3-connect-host-test -L`), not a check.
          // lib.optionalAttrs (system == "x86_64-linux") {
            t3-connect-host-test = nixpkgs.legacyPackages.${system}.testers.runNixOSTest (
              import ./tests/t3-connect-host-vm.nix { inherit self; }
            );
          }
        )
        # The delegator's tools run on the machine with the T3 app, which is the Mac. Scripts only: the
        # t3 CLI must match the app, so pass `T3_BIN` or `t3Connect.delegator.package`.
        // {
          aarch64-darwin =
            let
              t3Pkgs = import nixpkgs {
                system = "aarch64-darwin";
                overlays = [ self.overlays.default ];
              };
            in
            {
              t3-link-vm = import ./modules/t3-connect/link-vm.nix { pkgs = t3Pkgs; };
              t3-unlink-vm = import ./modules/t3-connect/unlink-vm.nix { pkgs = t3Pkgs; };
              t3-mesh-forget = import ./modules/t3-connect/mesh-forget.nix { pkgs = t3Pkgs; };
              t3-run-vm = import ./modules/t3-connect/run-vm.nix { pkgs = t3Pkgs; };
            };
        };

      checks = forEachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};

          # Shared by the t3-* checks: the stub that lets a module set evaluate as a whole system, an
          # option read that returns a default instead of aborting, and "this configuration is refused".
          stubSystem = {
            nixpkgs.hostPlatform = system;
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "/dev/null";
              fsType = "ext4";
            };
            system.stateVersion = "24.05";
          };
          get =
            sys: path: default:
            lib.attrByPath path default sys.config;
          evalFails = sys: !(builtins.tryEval sys.config.system.build.toplevel.drvPath).success;

          # Merge the check groups; a name defined in two groups is an error, not a silent last-wins.
          disjointUnion = lib.foldl' (
            acc: g:
            let
              dup = builtins.intersectAttrs acc g;
            in
            assert lib.assertMsg (dup == { }) "duplicate check name(s): ${toString (lib.attrNames dup)}";
            acc // g
          ) { };
        in
        disjointUnion [
          {
            build = agenticToolsBySystem.${system};

            # nixosModules.sandbox must evaluate into a complete NixOS system for every tool choice, with
            # the user and the home files each tool needs. Forcing each system's drvPath at eval time fails the
            # check on any option, assertion or overlay error; the live boot (sandy) is run by hand,
            # see README.
            sandbox-eval =
              let
                evalWith =
                  tools:
                  nixpkgs.lib.nixosSystem {
                    modules = [
                      self.nixosModules.sandbox
                      {
                        sandbox.tools = tools;
                        nixpkgs.hostPlatform = system;
                        boot.loader.grub.enable = false;
                        fileSystems."/" = {
                          device = "/dev/null";
                          fsType = "ext4";
                        };
                        system.stateVersion = "24.05";
                      }
                    ];
                  };
                claudeOnly = evalWith [ "claude" ];
                all = evalWith [
                  "claude"
                  "opencode"
                  "codex"
                ];
                rulesOf = sys: lib.concatStringsSep "\n" sys.config.systemd.tmpfiles.rules;
                has = sys: path: lib.hasInfix "/home/user/${path} " (rulesOf sys);
                ok =
                  builtins.all (path: has all path) [
                    ".claude.json"
                    ".claude/settings.json"
                    ".config/opencode/opencode.json"
                    ".codex/config.toml"
                  ]
                  # an ordinary account with a home, owned by it
                  && all.config.users.users.user.isNormalUser
                  && all.config.users.users.user.home == "/home/user"
                  # a tool that is not selected leaves no config behind
                  && !(has claudeOnly ".codex/config.toml")
                  && !(has claudeOnly ".config/opencode/opencode.json");
                systems' = [
                  claudeOnly
                  (evalWith [ "opencode" ])
                  (evalWith [ "codex" ])
                  all
                ];
              in
              assert ok;
              pkgs.writeText "sandbox-eval" (
                builtins.unsafeDiscardStringContext (
                  lib.concatMapStringsSep "\n" (sys: sys.config.system.build.toplevel.drvPath) systems'
                )
              );

          }
          (import ./checks/t3.nix {
            inherit
              self
              nixpkgs
              lib
              system
              pkgs
              stubSystem
              get
              evalFails
              ;
          })
          (import ./checks/hooks.nix { inherit lib pkgs; })
          (import ./checks/tools.nix {
            inherit
              self
              nixpkgs
              lib
              system
              pkgs
              ;
          })
          (import ./checks/meta.nix { inherit lib pkgs; })
        ]
      );

      # Live boot test for nixosModules.sandbox (needs sandy, vfkit or qemu; not run in CI).
      apps = lib.genAttrs (systems ++ [ "aarch64-darwin" ]) (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          test-sandbox = {
            type = "app";
            program = "${pkgs.writeShellScript "test-sandbox" (builtins.readFile ./tests/sandbox-boot.sh)}";
          };
        }
      );

      formatter = forEachSystem (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}
