---
title: Checks live in checks/, one file per group
status: accepted
project: agent-env
updated: 2026-12-08
---

**Context.** `flake.nix` held the uv2nix wiring and about 1,200 lines of checks, so reading the
wiring meant scrolling past every suite.

**Decision.** `flake.nix` keeps the outputs and the shared stub helpers. The checks sit in
`checks/t3.nix` (t3-connect), `checks/hooks.nix` (hook manifest, harnesses, settings, e2e),
`checks/tools.nix` (packaged tools) and `checks/meta.nix`, merged into `checks.<system>`.

**Consequences.** A move must keep every `checks.*` and `packages.*` derivation path identical on
both Linux systems; compare `nix eval --raw .#checks.<sys>.<name>.drvPath` before and after. Path
literals in `checks/` start with `../`. Two guards keep the split honest:

- The groups merge through `disjointUnion`, so a check name defined in two groups fails at eval
  instead of one silently replacing the other.
- `suites-wired` fails when a `.sh`, `.mjs` or `.bats` file under `tests/` (fixtures excluded) has
  no `tests/<path>` reference, or no reference to a directory above it, in the non-comment text of
  `flake.nix` or `checks/*.nix`. It has its own logic cases for substring, comment and directory
  matches. It checks that a reference exists, not that the reference runs the file.
