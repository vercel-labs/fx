# fx Terminal UI Design System

This specification is the source of truth for every visible surface in the fx terminal interface. Read it before adding, moving, restyling, or testing any terminal UI element.

The region and component IDs below name permanent UI roles for documentation and tests. fx never prints these IDs on screen.

## Master skeleton

```text
 ID    COMPONENT        TERMINAL
 ───────────────────────────────────────────────────────────────
 S0    Shell            $ fx
 H1    Welcome          fx 0.0.20 · Run /help for commands
 GT    Turn gap
 T1    User message     ┃ Fix the empty name in the greeting.
 GT    Turn gap
 T2    Assistant        I'll check the parser and its tests.
 GT    Turn gap
 T3    Tool group       ● Read files, ran commands
 T3a   Command            ├ Running git grep · 3 calls
 T3b   File read          └ Read parse.ts, greet.ts
 G1    Work gap
 A1    Activity         • Running (4s)
 G2    Footer gap
 F1    Composer         ┃ █
 F3    Spacer
 F4    Status line      auto · gpt-6.3-astra       update ready
 ───────────────────────────────────────────────────────────────
```

Read from the bottom up when diagnosing layout movement. `F4` shows the symptom; compare the rows above it to find which region changed height.

## Region families

| Prefix | Region | Responsibility | Specification |
| --- | --- | --- | --- |
| `S` | Shell | Terminal output before launch (`S0`) and exit handoff (`S1`) | [spacing-and-transitions.md](design/spacing-and-transitions.md) |
| `H` | Header | Inline startup welcome (`H1`) | [spacing-and-transitions.md](design/spacing-and-transitions.md) |
| `T` | Transcript | Conversation (`T1`, `T2`), tool groups (`T3`), turn recap (`T4`), diffs (`T5`) | [transcript.md](design/transcript.md) |
| `N` | Notices | Neutral, info, success, warning, error, and cancelled notices (`N0` to `N5`) | [notices.md](design/notices.md) |
| `A` | Activity | Live work in progress, compaction progress, and retries (`A1`) | [activity.md](design/activity.md) |
| `G` | Gaps | Named blank rows between regions (`GT`, `G1`, `G2`) | [spacing-and-transitions.md](design/spacing-and-transitions.md) |
| `F` | Footer | Pending steering (`F0`), composer (`F1`), pickers (`F2`), spacer (`F3`), status line (`F4`) | [composer.md](design/composer.md), [statusline.md](design/statusline.md), [menus-and-decisions.md](design/menus-and-decisions.md) |
| `D` | Decisions | Questions (`D1`), permission prompts (`D2`), subagent wait cards (`D3`) | [menus-and-decisions.md](design/menus-and-decisions.md) |
| `X` | Expanded views | Alternate-screen approval review (`X1`) and full transcript (`X2`) | [menus-and-decisions.md](design/menus-and-decisions.md) |

Additional cross-cutting specifications:

- [tokens.md](design/tokens.md): Symbols, built-in and custom themes, semantic slots, and accessibility.
- [spacing-and-transitions.md](design/spacing-and-transitions.md): Zero-flicker transitions, cell-based wrapping, narrow windows, resize, and resume.

## Choose a destination

**Severity is not a destination.** Pick the destination from lifetime and required user action first, then choose the tone.

```text
What does the person need to know?
│
├─ Must they decide before work continues?   D1 question / D2 permission / D3 wait
├─ Are they typing or choosing something?    F1 composer / F2 picker / F4 keys
├─ What is happening right now?              A1 live work / F4 mode, cue, or status
├─ What happened to one file or command?     T3 tool child (action and failure together)
├─ What changed across the whole turn?       T4 turn summary
├─ What else must remain in history?         N0 to N5 transcript notice or T2 reply
└─ Do they need full output or diagnostics?  X2 full transcript (with T5 diffs)
```

| Event | Destination | Example | Lifecycle |
| --- | --- | --- | --- |
| Permission mode (`ask`, `auto`, `full access`) | `F4` left (before model) | `full access · gpt-6.3-astra` | Updates whenever permission mode changes |
| Armed interrupt, quit, or clear cue | `F4` cue | `esc again to clear` | Clears when confirmed, dismissed, or disarmed; recompute row |
| Update available or background status | `F4` right | `update ready: ctrl+g to reload` | Clears when applied or idle |
| Live work, compaction, or retry | `A1` activity | `• Thinking (5s) (↑1.2k ↓450)` | Replaced in place; removed on completion; never saved to scrollback |
| File read, edit, write, or command | `T3` child | `Edited greet.ts +12/-3 · 2 edits` | Updates in place; keeps final summary |
| Single tool failure | `T3e` child | `Couldn't edit test.ts · text not found` | Stays on the failed action; no duplicate standalone warning unless a different user action is needed |
| Completed turn totals | `T4` summary | `2 files changed +11 -1 · ran 4 commands · 12s` | One aggregate line per turn; restored on resume |
| Persistent warning, error, or command outcome | `N0` to `N5` | `! skills: 1 discovery issue` | Persists in transcript; long diagnostics go to `X2` |
| Pending follow-up while agent works | `F0` pending | `┋ Also check the CLI tests.` | Removed when delivered or withdrawn |
| Choice, command/file consent, or subagent wait | `D1`, `D2`, `D3` | `Permission needed · Choose one · Command` | Owns keyboard until resolved or cancelled |
| Proposed edit review | `X1` + `T5` + `D2` | `Edit src/greet.ts +1 -1` | Must confirm before any write is reported |
| Full command output, timestamps, raw errors | `X2` full transcript | `esc close · pgup/pgdn scroll` | Closes back to exact inline view |

## Universal rules

- **UI-CORE-1 (One home per event):** Do not broadcast the same event to multiple regions unless a second surface requires a distinct user action.
- **UI-CORE-2 (Temporary stays ephemeral):** Live activity (`A1`), retry countdowns, menus (`F2`), and armed key cues (`F4`) never enter permanent scrollback.
- **UI-CORE-3 (Permanent stays durable):** Committed transcript blocks (`T1` to `T5`, `N0` to `N5`) never disappear when temporary UI opens or closes, and enter native scrollback once in order.
- **UI-CORE-4 (Intentional blanks):** Every blank row belongs to a named region (`GT`, `G1`, `G2`, `F3`). Never reserve a row for an absent component or stack extra status rows.
- **UI-CORE-5 (Consistent symbols):** Each glyph owns one semantic meaning across the product. Color reinforces wording and symbols and never replaces them.
- **UI-CORE-6 (Zero-flicker transitions):** Routine updates (timer ticks, hint swaps, selection moves, matching `Running` to `Ran` tool updates) never create a temporary extra row at a fixed terminal width.
- **UI-CORE-7 (Safe narrow degradation):** Every component defines its behavior at narrow and short terminal sizes, keeping active choices and required keys visible first.

## Enforcement

Run these checks after any change to `src/ui/` or this design system:

```sh
python3 -m scripts.check_ui_design
zig build test-fx -Dtest-filter='UI-' --summary all
```

- `scripts/check_ui_design.py` verifies unique `UI-*` rule IDs, links, source pointers, and contract test references.
- `src/ui/design_contract_tests.zig` verifies the real fx renderer, presentation logic, and theme tokens against the rules in this specification.
- `src/ui/resize_tests.zig` and `tests/e2e/tui-resize.test.ts` verify grid stability, transitions, resize reflow, and native tmux scrollback.
