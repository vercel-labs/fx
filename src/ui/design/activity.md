# Activity Line (`A1`)

The activity line shows work happening right now in one mutable slot between the transcript (`G1`) and the footer (`G2`).

## Activity states

```text
• Working (2s)
• Thinking (5s) (↑1.2k ↓450)
• Generating (8s) (↑1.2k ↓820)
• Running (12s)
• Compacting 42% (3s)
• Stopping compaction (4s)
• Gateway error · retrying (try 2)
```

State lifecycle:

```text
Working ─► Thinking ─► Running ─► Generating ─► Completed (removed)
                           │
                           └─► Retrying ─► Recovered (resume) or N4 Error
```

- **UI-A1.1 (Single mutable slot):** Activity states replace one another in place on the `A1` row rather than accumulating separate rows.
- **UI-A1.2 (Exact phase labels):** Turn phases use the exact marked labels `• Working`, `• Thinking`, `• Generating`, and `• Running`, plus `• Compacting <pct>%`, `• Stopping compaction`, and retry status labels.
- **UI-A1.3 (Elapsed clock and token progress):** Timed turns format elapsed durations as `(<N>s)`, `(<M>m<S>s)`, or `(<H>h<M>m<S>s)` (dropping leading zero units), followed by optional compact token progress `(↑<in> ↓<out>)` when tokens are non-zero.
- **UI-A1.4 (Clock-locked blink):** The `•` marker blinks on a 500ms half-period locked to the elapsed counter so it relights exactly when the seconds digit advances. Only the marker animates; surrounding layout never shifts.
- **UI-A1.5 (Wait-clock freeze):** While waiting on user input (`D1`, `D2`) or compaction, the turn clock freezes, the wait duration is excluded when work resumes, and the `•` marker stays steady-on rather than stranding dark.
- **UI-A1.6 (Burst stability):** Across back-to-back tool bursts, `shownTurnPhase` keeps `• Running` instead of flickering `Running` to `Working` to `Running`.
- **UI-A1.7 (Never enters scrollback):** Activity ticks, compaction progress, and retry countdowns never commit to permanent terminal scrollback. Successful compaction leaves one transcript notice (`Context compacted (<elapsed>)`). Permanent request failure removes `A1` and emits one `N4` error notice.

## Source owners

| Behavior | Source |
| --- | --- |
| Phase labels, elapsed clock, blink lock, wait freeze, burst stability, compaction notice | `src/core/output/activity_status.zig` |
| Frame activity projection and blink wiring | `src/ui/footer/render_input.zig` |
| Activity band reservation and overlay placement | `src/ui/render_engine/activity_overlay.zig`, `src/ui/render_engine/activity_placement.zig` |
| Burst stability TLA+ model | `tests/tla/activity_row/ActivityRow.tla` |
