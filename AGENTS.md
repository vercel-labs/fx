# AGENTS.md

Read `RULES.md` first. It wins over this file, every other guide, and every skill.

## Where the guidance is

- `RULES.md`: identity, priority order, hard lines, and rules with their checks.
- `src/AGENTS.md`: the shape of the code, the code rules with examples, and the folders that save state. Read it before you change code.
- `tests/AGENTS.md`: which kind of test proves what. `tests/tla/`, `tests/e2e/`, and `tests/fuzz/` each say how to write one.
- `docs/reference.md`: how-to details from the old guide: Zig helpers, module owners, settings, permissions, releasing, docs, render bugs.

## Build and test

| Task | Command |
| --- | --- |
| Build | `zig build` |
| Unit tests, filtered | `zig build test-fx -Dtest-filter='<name>' --summary all` |
| All unit tests | `zig build test` |
| Format | `zig fmt --check src/` |
| One E2E file | `cd tests/e2e && bun install && FX_SOUND=0 bun test <file>.test.ts` |
| A TLA+ model | `sh tests/tla/<area>/check.sh` |

Use this checkout's `./zig-out/bin/fx`, never an installed fx. Use the Zig version pinned in `.github/workflows/pr.yml`.

## Before you finish

- Run the checks that the rules you touched name, and report what ran, what it covers, and what it does not (RULES V8).
- For user-facing changes (behavior, commands, flags, settings, env vars, or libfx), link `vercel-labs/fx#<N>` in a companion docs PR for fx.sh/docs and mark unreleased items inline with `<DevBadge since="<next>" />` (or `<DevBadge since="dev" />` for gated experiments). If you lack access to the docs repo, add a short `## Docs` section to the PR description so a maintainer can update it (see `docs/reference.md`).
- Commit, push, or open a PR only when asked.
