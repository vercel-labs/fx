# Spacing, Shell Lifecycle, Transitions, and Resize

Every blank row has an owner, shell history stays intact by default, and transitions never invent spare rows or duplicate committed scrollback.

## Shell lifecycle (`S0`, `H1`, `S1`) and named gaps (`GT`, `G1`, `G2`, `F3`)

Startup (compact; footer follows content):

```text
S0  Shell       $ pwd
S0  Shell       /work/demo
S0  Shell       $ fx
H1  Welcome     fx 0.0.20 · Run /help for commands
G2  Footer gap
F1  Composer    ┃ █
F3  Spacer
F4  Status      auto · gpt-6.3-astra
```

Active turn (every blank row has one owner):

```text
T1  User        ┃ Fix the empty name in the greeting.
GT  Turn gap
T2  Assistant   I'll check the parser and its tests.
GT  Turn gap
T3  Tool group  ● Read files, ran commands
T3a Command       ├ Running git grep · 3 calls
T3b File read     └ Read parse.ts, greet.ts
G1  Work gap
A1  Activity    • Running (4s)
G2  Footer gap
F1  Composer    ┃ █
F3  Spacer
F4  Status      auto · gpt-6.3-astra
```

Clean exit:

```text
S1  Handoff     Resume with: fx -r sess_42
S0  Shell       $ █
```

- **UI-S0.1 (Preserve shell history):** Launching fx keeps prior terminal output (`S0`) intact by default and renders `H1` inline.
- **UI-S1.1 (Clean exit handoff):** Exiting fx restores terminal modes, leaves the cursor and input with the shell, and optionally prints a one-line resume handoff (`S1`).
- **UI-G1.1 (Named gaps and blank reuse):** Every blank row belongs to `GT` (between transcript blocks), `G1` (before live activity), `G2` (before the footer), or `F3` (between composer and status line). Reuse an existing trailing blank before adding another gap.
- **UI-G1.2 (No phantom reservations):** Never reserve a blank row for an absent component (such as inactive `A1` or closed `F2`).
- **UI-G1.3 (Compact footer placement):** In short conversations, the footer follows conversation content directly with no empty filler rows padding to the bottom of the screen.

## Transitions, narrow windows, resize, and resume

In-place tool completion (zero extra rows):

```text
BEFORE                          AFTER
├ Running git grep · 3 calls    ├ Ran git grep · 3 calls
└ Read parse.ts                 └ Read parse.ts

• Running (4s)                  • Running (5s)

┃ █                             ┃ █

auto · gpt-6.3-astra            auto · gpt-6.3-astra
```

| Transition | Required behavior |
| --- | --- |
| `Running` to `Ran` (matching tool) | Update existing child row in place; zero temporary extra rows |
| `Thinking` to `Running` | Replace `A1` in place; keep `Running` across tool bursts |
| `Retrying` to recovered | Remove retry wording and resume normal phase |
| `Retrying` to permanent failure | Remove `A1` and emit one `N4` error notice |
| Status to armed key cue and back | Temporarily substitute cue on `F4`, then recompute live state |
| Menu open to close | Release `F2` rows and restore draft, cursor, and `F4` |
| Streaming to finished | Preserve every committed line once in order |
| Terminal resize | Reflow wrapped logical content without duplicating or dropping history |
| Session resume | Restore completed transcript and `T4` recaps, never stale live activity or old menus |

- **UI-TR.1 (Zero-flicker routine updates):** A timer tick, hint substitution, selection move, or matching `Running` to `Ran` update must never introduce a spare row at a fixed terminal width. Real content changes (composer growth, menu open, tool failure adding a reason) may move surrounding rows.
- **UI-TR.2 (Scrollback once in order):** At a fixed width, committed transcript rows enter native terminal scrollback once, in exact order. On resize, verify wrapped logical content rather than physical row numbers.
- **UI-TR.3 (Cell-based wrapping):** Wrap by terminal display cells, never raw bytes, keeping wide characters and combining marks intact.
- **UI-TR.4 (Narrow and short window priority):** Preserve active choices and required keys first, then primary content, then secondary metadata. Drop spare spacing before hiding a choice. Permission targets and scopes must stay inspectable in full before acceptance.
- **UI-TR.5 (History-only resume):** Resuming a session restores completed history and saved turn recaps, never transient live progress or stale menus.

## Source owners

| Behavior | Source |
| --- | --- |
| Frame layout, compact placement, and named bands | `src/ui/render_engine/frame_layout.zig`, `src/ui/render_engine/paint_plan.zig` |
| Block gaps and trailing-blank reuse | `src/ui/render_engine/transcript_blocks.zig` |
| Display-cell width and UTF-8 / combining-mark wrapping | `src/core/shared/display_width.zig` |
| In-process VT grid, resize, and scrollback tests | `src/ui/resize_tests.zig` |
| Real tmux resize and native scrollback tests | `tests/e2e/tui-resize.test.ts` |
