# AGENTS.md

Instructions for work under `src/ui/`. They supplement the repository-level [AGENTS.md](../../AGENTS.md) and [RULES.md](../../RULES.md).

## Read the design system first

Before adding, moving, restyling, or changing any visible terminal UI element, read [DESIGN.md](DESIGN.md) and the relevant modular spec under `src/ui/design/`:

| Change | Spec to read |
| --- | --- |
| User/assistant messages, tool groups, diffs, turn summaries | [design/transcript.md](design/transcript.md) |
| Transcript notices and warning placement | [design/notices.md](design/notices.md) |
| Live activity, elapsed clock, compaction, retries | [design/activity.md](design/activity.md) |
| Composer input, multiline drafts, pending steering | [design/composer.md](design/composer.md) |
| Status line layout, permission mode, right-side priority | [design/statusline.md](design/statusline.md) |
| Menus, pickers, questions, approvals, wait cards, Ctrl+O | [design/menus-and-decisions.md](design/menus-and-decisions.md) |
| Symbols, theme slots, monochrome defaults, accessibility | [design/tokens.md](design/tokens.md) |
| Shell lifecycle, gaps, transitions, wrapping, resize, resume | [design/spacing-and-transitions.md](design/spacing-and-transitions.md) |

## Rules for UI changes

1. **Choose destination from the design system.** Do not invent a new surface, duplicate a warning across regions, or add a second status row. Cite the relevant `UI-*` rule IDs in plans, tests, and pull requests.
2. **Keep `src/ui/` stateless with respect to product state (R1.3).** `src/ui/` renders projections and handles terminal interaction; product state stays in `src/core/`.
3. **Update specs and contract tests together.** Any intentional change to a UI contract updates the matching `src/ui/design/*.md` file and its tests in `src/ui/design_contract_tests.zig` in the same change.
4. **Verify transitions, not just final frames.** Check the screen before, during, and after state changes at narrow, normal, and wide widths, and check native scrollback in tmux when changing transcript output.

## Checks to run

```sh
python3 -m scripts.check_ui_design
zig build test-fx -Dtest-filter='UI-' --summary all
```
