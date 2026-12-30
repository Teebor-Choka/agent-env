# AGENTS.md

The agentic environment for agent sandboxes: Nix packaging (via
[uv2nix](https://github.com/pyproject-nix/uv2nix)) for the PyPI tool `headroom-ai`, plus the
NixOS and nix-darwin modules that configure the harnesses around it. See [`docs/overview.md`](docs/overview.md)
for the full writeup and [`docs/decisions/`](docs/decisions/) for why this exists and why it is
built the way it is.

## Layout

| Path | Purpose |
|------|---------|
| `flake.nix` | uv2nix wiring: loads the workspace, builds the python package set, exposes `packages.{aarch64-linux,x86_64-linux}.{default,agentic-tools,t3-link-vm,t3-unlink-vm,t3-mesh-forget,t3-run-vm}` and `packages.x86_64-linux.t3-connect-host-test` (and the t3 scripts on `aarch64-darwin`); merges the check groups below |
| `checks/{t3,hooks,tools,meta}.nix` | The `checks.<system>` groups: t3-connect, hooks and settings, packaged tools, and `suites-wired` (fails on a `.sh`, `.mjs` or `.bats` file under `tests/` that no check references by path; a name clash between groups fails at eval) |
| `modules/agentic.nix` | The environment module, exported as `nixosModules.agentic` and `darwinModules.agentic` (platform fixed per export) |
| `modules/sandbox.nix` | `nixosModules.sandbox`: headless guest environment (no home-manager) for all 5 harnesses (`claude`, `antigravity`, `omp`, `codex`, `opencode`), optional ACP wrappers (`sandbox.acp`), store bundles (`sandbox.bundle`), multi-home materialization (`sandbox.targetHomes`), generic `injectFiles`/`stageInputs`, `mcpServers`, and `memory` |
| `modules/bundle-lib.nix`, `modules/profile-lib.nix`, `modules/stage-inputs.sh` | Pure builders exported as `lib.mkAgentBundle` and `lib.mkProfileCatalog` + generic runtime input stager (`checks.<system>.sandbox-profiles`, `tests/sandbox-profiles-suite.sh`) |
| `modules/t3-connect/` | The t3-connect layer (`docs/decisions/t3-connect-layer.md`): `guest.nix` (`nixosModules.t3-connect`), `host.nix` (`nixosModules.t3-connect-host`, the one module that knows about a bridge and a firewall), `delegator.nix` (`homeModules.t3-connect-delegator`), `sandbox.nix` (`nixosModules.t3-sandbox`, the one-import guest: `sandbox` plus `t3-connect`), `link-vm.nix` (`t3-link-vm`) |
| `modules/shared.nix` | Proxy flags and MCP wrapper shared by `agentic.nix` and `sandbox.nix` |
| `modules/mcp-lib.nix` | Neutral MCP server declarations (`stdio` + Streamable `http`) and per-harness renderers backing `agentic.mcpServers`, `agentic.memory`, and `sandbox.mcpServers` (`checks.<system>.mcp-servers`, `tests/mcp-servers-suite.sh`) |
| `modules/cbm-heal.sh`, `modules/cbm-heal.nix` | The codebase-memory-mcp wedge watchdog (`agentic.codebaseMemory`): the script, and its packaging with bash and python3 pinned to the store |
| `tests/sandbox-boot.sh` | Live boot test, `nix run .#test-sandbox` (needs sandy; never run in CI) |
| `modules/home/` | home-manager modules: `home.agentPlugins`, `home.skillLink`, `home.swePlugin`, `home.contextMode`, `home.claudeStatusline`, `home.antigravity` (the CLI only, no GUI app) |
| `modules/context-mode.nix` | The context-mode Claude Code plugin from its pinned release tarball, with `node` rewritten to the store path (`home.contextMode`; ELv2, so a consumer needs `allowUnfree` or a predicate for `context-mode-plugin`). Bump `version` and `hash` together |
| `modules/claude-statusline.nix`, `modules/claude-statusline/` | The Claude Code statusLine script (cost, ctx size, `cm`, `hr total`) and its tests, packaged with a pinned python3 (`home.claudeStatusline`; `checks.<system>.claude-statusline`) |
| `tests/` | `agent-plugins-suite.sh` and its fixtures, run as `checks.<system>.agent-plugins-lib` |
| `tests/hooks-render-suite.sh`, `tests/hooks-cases.nix` | The neutral hook manifest (`hooks/manifest.json`): `validateHooks` and `renderClaudeHooks` in `agent-plugins-lib.nix`, run as `checks.<system>.hooks-render` |
| `modules/home/claude-config-compare.sh`, `claude-config-classes.json`, `tests/config-compare-suite.sh` | Compare a rendered Claude config dir with the live `~/.claude` by class (generated, merged, secret, state); run as `checks.<system>.config-compare` |
| `modules/home/agent-hooks-lib.nix`, `tests/harness-suite.sh`, `tests/harness-cases.nix` | Per-harness hook tables (claude, codex, omp, opencode, pi), the Codex renderer and the hook x harness coverage matrix; run as `checks.<system>.hooks-harness` |
| `modules/hooks-runtime/`, `tests/shims-suite.mjs` | The neutral hook runtime (`hook-core.mjs`) and the oh-my-pi and Pi tool.before shims (`adapters.mjs`); run as `checks.<system>.hooks-shims` |
| `modules/home/claude-settings.nix`, `claude-settings-merge.sh`, `tests/settings-merge-suite.sh` | `home.claudeSettings` (opt-in): merge declared top-level keys over the live `~/.claude/settings.json` (a real file; undeclared keys survive, `hooks` merge by event, a corrupt file moves to `.bak-<n>`, secret names are refused as targets); `hooksFromPlugins` renders plugin hooks into it (off: `--plugin-dir` plugins already fire their own); run as `checks.<system>.settings-merge` |
| `tests/e2e/render.sh`, `tests/e2e/render.bats`, `tests/fixtures/e2e/` | Render plugin roots into a scratch Claude config (`plugin-dirs` copies, `agents`/`commands`/`output-styles` union, `settings.json` hooks union) and the smoke test over a fixture marketplace; run as `checks.<system>.e2e-render`, or `E2E_PLUGIN_ROOTS=a:b bats tests/e2e` for real roots |
| `tests/context-mode-suite.sh` | The packaged plugin: store node in every command, the real hook and MCP server run (`checks.<system>.context-mode`) |
| `checks/tools.nix` (`checks.<system>.context-mode-option`) | `home.contextMode.replaceTriggerBytes` reaches settings.json `env` as `CTX_REPLACE_TRIGGER_BYTES`, keeps other env keys, adds nothing when unset, rejects zero |
| `tests/cbm-heal-suite.sh` | The watchdog against stub binaries, run as `checks.<system>.cbm-heal` |
| `tests/t3-link-vm.sh`, `tests/t3-unlink-vm.sh`, `tests/t3-connect-host-vm.nix` | the `t3-link-vm` and `t3-unlink-vm` suites (`checks.<system>.t3-link-vm`) and the two-VM proof of the host rules (`packages.x86_64-linux.t3-connect-host-test`, needs KVM, never in CI) |
| `pyproject.toml` | Pins the package version (the only "dependency" this project has) |
| `uv.lock` | Full resolved dependency tree, regenerated with `uv lock` |
| `.github/workflows/ci.yml` | `nix flake check` + `nix build` + `nix fmt --check` on every push/PR |
| `renovate.json` | Bumps `flake.lock` automatically; `pyproject.toml` version pins get PRs too, but `uv lock` must be re-run by hand after accepting one |

## Build / check

```sh
nix build .#packages.x86_64-linux.default   # or aarch64-linux -- no macOS wheel for headroom-ai
nix flake check --all-systems
nix fmt
```

## Bumping a package version

1. Edit the version pin in `pyproject.toml`.
2. `uv lock` to regenerate `uv.lock`.
3. `nix build .#packages.x86_64-linux.default` (and `aarch64-linux`) to confirm it still resolves and builds.
4. Commit both files together — an `uv.lock` out of sync with `pyproject.toml` is a broken state.

## Conventions

- Conventional commits.
- Packages are Linux only, deliberately (`aarch64-linux` + `x86_64-linux`) — see
  `docs/decisions/linux-only-no-macos.md`. The modules evaluate on darwin too.
- The modules know nothing about how a sandbox is built (no microvm, share or trust options); see
  `docs/decisions/environment-modules.md`. The one exception is `nixosModules.t3-connect-host` (a bridge and
  a firewall, still no microvm, qemu or sandy); see `docs/decisions/t3-connect-layer.md`.
- One `agentic-tools` environment (headroom only since `docs/decisions/drop-code-context-engine.md`).
