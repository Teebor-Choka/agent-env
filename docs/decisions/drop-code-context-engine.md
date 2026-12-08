---
title: Drop code-context-engine
status: accepted
project: agent-env
updated: 2026-12-08
---

**Context.** `pkgs.agentic-tools` carried `headroom-ai[proxy]` and `code-context-engine[local]`.
The fleet replaced the code-indexing MCP server with `codebase-memory-mcp`, so nothing installs
or calls `cce` any more. Its `[local]` extra still pulled `fastembed`, `pillow`, the tree-sitter
grammars and about 17 other locked packages into every guest, and held the pillow advisories open
(see [^pillow]).

**Decision.** Remove `code-context-engine[local]` from `pyproject.toml` and regenerate `uv.lock`.
The environment keeps the name `agentic-tools` so the consuming overlay does not change; it now
holds `headroom` only.

**Consequences.** `uv.lock` goes from 118 to 101 packages and the `aarch64-linux` environment
closure from 907 MiB to 834 MiB. `pillow` and `fastembed` leave the lock, so the 13 pillow
advisories close. The remaining weight (transformers, onnxruntime, litellm, numpy) is
`headroom-ai[proxy]`'s own dependency set, not removable without dropping the proxy extra.
The earlier choice of one combined environment over a package per tool no longer has a split to
consider: there is one tool.[^combined]

[^pillow]: The lock resolved `pillow==12.3.0`, flagged by Dependabot. Forcing `pillow>=13.0.0` through `[tool.uv] constraint-dependencies` was tried and dropped:
    `uv lock` failed because `fastembed` caps `pillow<13.0` on every Python branch. The 13 advisories
    (2 critical, 8 high, 3 moderate) stayed open until this decision removed `fastembed` from the lock. Dropping only the local-embedding extra would
    have meant requiring a running Ollama server for embeddings.
[^combined]: A multi-member uv workspace (one `pyproject.toml` per tool) was dropped as unneeded
    complexity for two always-co-installed tools that did not conflict on `PATH`, and uv2nix builds
    one package set regardless; one `agentic-tools` environment over
    `workspace.deps.default` was built instead. It still holds, now with `headroom` alone.
