# Status Line (`F4`)

The status line is the bottom row of the footer. It owns permission mode, active model metadata, contextual keyboard controls, armed safety cues, and background status.

## Visual specimens

```text
Default     auto · gpt-6.3-astra
Ask mode    ask · gpt-6.3-astra
Full access full access · gpt-6.3-astra
With meta   auto · gpt-6.3-astra · high · ⚡︎ · 12k/200k 6% · fx (main)
Update      auto · gpt-6.3-astra                update ready: ctrl+g to reload
Background  auto · gpt-6.3-astra       1 subagent working · 1 monitor · fx 1/3 ↓
Key armed   auto · gpt-6.3-astra                            esc again to clear
Question    ↑↓ options                         enter answer         esc cancel
```

## Left side layout

Permission mode sits **before** the model name:

| Permission mode | Left prefix | Example |
| --- | --- | --- |
| Ask | `ask` | `ask · gpt-6.3-astra` |
| Auto | `auto` | `auto · gpt-6.3-astra` |
| Full access (yolo) | `full access` | `full access · gpt-6.3-astra` |

`full access` replaces `auto` before the model. It does not live on the right side in steady state.

Optional left segments append with ` · ` only while space permits: reasoning effort (`high`), fast/ultrafast marker (`⚡︎`, yellow for ultrafast), session title, context usage (`12k/200k 6%`), and workspace/branch identity.

## Priority stack (high to low)

```text
Highest
  │
  ├─ 1. Active decision, picker, or sign-in key controls (owns left + right)
  ├─ 2. Armed quit (ctrl+c again), interrupt (esc again), or clear (esc again)
  ├─ 3. One-time full-access entry notice (until acknowledged; full access stays on left)
  ├─ 4. First active status slot:
  │       waiting_note ─► upgrade_status ─► gate_status ─► hook_status
  │       ─► status_note ─► trace_status ─► mcp_status
  └─ 5. Optional background counts (subagents · monitors) + agent label (fx 1/3 ↓)
  │
Lowest
```

## Rules

- **UI-F4.1 (Strictly one row):** `F4` is always a single row. Never stack a second status row when a new status or warning arrives.
- **UI-F4.2 (Mode before model):** Permission mode (`ask`, `auto`, or `full access`) renders on the left before the model name whenever both fit within the row budget.
- **UI-F4.3 (Deterministic priority):** Higher-priority states suppress lower-priority right-side items. Armed interrupt outranks armed clear; armed quit (`press ctrl+c again to exit`) outranks ordinary status.
- **UI-F4.4 (Truthful key hints):** Never advertise a shortcut that the currently focused surface cannot handle.
- **UI-F4.5 (Recompute on exit):** When a cue, warning, picker, or decision clears, fx recomputes `F4` from current live state rather than replaying a cached previous string.
- **UI-F4.6 (Narrow degradation):** Under ordinary status, drop background verbs first, then drop optional background counts before cutting the left model line. Ordinary status must not cut the model line below 8 cells. Critical safety cues (`press ctrl+c again to exit`, `esc esc to interrupt`) may own the full row.

## Source owners

| Behavior | Source |
| --- | --- |
| Left hint builder (`buildHintLine`, `permissionModeStatusLabel`, metadata segments) | `src/ui/render.zig` |
| Right-side priority stack, background fallback, narrow clipping (`composeHintRow`) | `src/ui/footer/input_presentation.zig` |
| Footer hint row selection across pickers and prompts | `src/ui/footer/paint_plan.zig` |
