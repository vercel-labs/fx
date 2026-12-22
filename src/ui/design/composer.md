# Composer (`F1`) and Pending Steering (`F0`)

The composer is the user's editable input region inside the footer. Pending steering previews follow-up input submitted while the agent is still working.

## Visual specimens

Empty composer (`F1`):

```text
┃ █
```

Multiline draft with attachments (`F1`):

```text
┃ Fix the renderer.
┃ Compare [Image 1] with [Image 2].
┃ Keep the footer unchanged.█
```

Pending steering above an editable draft (`F0` + `F1`):

```text
• Running (4s)

┋ Also check the CLI tests.

┃ Then check the documentation.█

auto · gpt-6.3-astra
```

## Rules

- **UI-F1.1 (Connected editable rail):** Every wrapped and multiline row of `F1` carries a connected `┃` rail in `user_card_marker_style`.
- **UI-F1.2 (Cursor visibility):** The active cursor stays inside the visible input window as the user edits, moves across lines, or resizes the terminal.
- **UI-F1.3 (Atomic badges and pastes):** Pasted block placeholders and image badges (`[Image 1]`) behave as indivisible editing units and never split mid-token.
- **UI-F1.4 (Draft survival):** Background transcript updates, activity ticks, and opening/closing menus (`F2`) preserve the draft text and cursor position.
- **UI-F0.1 (Distinct pending rail):** Undelivered steering/follow-up messages sit above `F1` with the dotted `┋` rail so they are visually distinct from both submitted `T1` messages and the editable `F1` draft.
- **UI-F0.2 (Bounded pending preview):** `F0` shows at most the first 2 preview lines, remains strictly separate from the editable draft, and disappears as soon as it is delivered or withdrawn.

## Source owners

| Behavior | Source |
| --- | --- |
| Multiline visual layout, wrapping, cursor projection, paste/image units | `src/ui/input/visual_layout.zig` |
| Input window sizing and composer presentation | `src/ui/footer/input_presentation.zig` |
| Composer and pending steering row painting | `src/ui/footer/paint_plan.zig` |
