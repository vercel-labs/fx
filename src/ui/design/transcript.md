# Transcript (`T1` to `T5`)

The transcript holds the permanent conversation and completed work. Every committed transcript block belongs to one of five roles: user message (`T1`), assistant reply (`T2`), tool group (`T3`), turn summary (`T4`), or diff (`T5`).

## `T1` User message and `T2` Assistant reply

```text
┃ Fix the scrollback issue.
┃ Also add regression tests.

I found the problem in the renderer.

The cached transcript splits a tool group
when assistant text arrives between calls.
```

- **UI-T1.1 (Connected user rail):** Every wrapped and multiline row of a submitted user message carries a connected left `┃` rail in `user_card_marker_style`.
- **UI-T1.2 (No user chrome):** Submitted user messages show no username header or timestamp prefix in the inline transcript.
- **UI-T2.1 (Plain assistant text):** Assistant replies draw with no leading prefix or rail, supporting Markdown, code blocks, tables, paths, and links.
- **UI-T2.2 (Abbreviation safety):** If a displayed path or link is visually abbreviated, the underlying link target or copied content stays complete.
- **UI-T2.3 (Append-only streaming):** Streaming extends the active assistant reply without duplicating lines already committed to scrollback.

## `T3` Tool groups, file changes, and failures

```text
● Edited files, ran commands
  ├ Read parse.ts, greet.ts
  ├ Edited greet.ts +12/-3 · 2 edits
  ├ Ran git grep · 3 calls
  └ Couldn't edit test.ts · text not found
```

Sub-roles:

| ID | Role | Example |
| --- | --- | --- |
| `T3` | Group header | `● Edited files, ran commands` |
| `T3a` | Command child | `├ Running git grep · 3 calls` / `├ Ran git grep · 3 calls` |
| `T3b` | Read or search child | `├ Read parse.ts, greet.ts` |
| `T3c` | File edit or write child | `├ Edited greet.ts +12/-3 · 2 edits` |
| `T3e` | Failed tool child | `└ Couldn't edit test.ts · text not found` |

- **UI-T3.1 (Grouped tree structure):** In compact mode, related tool calls share one `●` group header with aligned `├` intermediate children and a `└` final child. Labels describe the real user action, not an internal tool API name.
- **UI-T3.2 (In-place repeat stability):** Repeated matching calls update their existing row in place (`Running git grep · 3 calls` to `Ran git grep · 3 calls`) using the same grouping criteria during and after execution. No temporary duplicate row may appear, even when another tool call intervenes.
- **UI-T3.3 (File change grammar):** File changes format as `<Action> <filename> +<added>/-<removed>` (or `+<added>` / `-<removed>` when one side is zero), with `· <N> edits` when repeated.
- **UI-T3.4 (Failures stay on the child):** A single tool failure renders on its own `T3e` child row. Collapsed tool groups must never hide an unresolved failure.
- **UI-T3.5 (Summary, not raw log):** Compact `T3` summarizes work; individual calls in exact order with full output live in `X2` full transcript. Visible notices may separate groups, but internal non-visible events must never leave a blank row.

## `T4` Turn summary

```text
Fixed the scrollback issue. All tests pass.

  2 files changed +11 -1 · ran 4 commands · 12s
```

- **UI-T4.1 (Single muted recap):** A completed turn renders at most one muted aggregate summary row (`T4`).
- **UI-T4.2 (Unique file accounting):** `T4` counts unique changed files, never raw edit attempts. Proposed, denied, or failed operations never contribute to file counts, additions, or deletions.
- **UI-T4.3 (Saved recap on resume):** Resuming a session restores the saved turn recap rather than recomputing it from visible rows.

## `T5` Diffs

```text
  greet.ts

  11   function greet(name) {
  12 -   return "Hi " + name;
  12 +   return "Hi " + (name || "Guest");
  13   }
```

- **UI-T5.1 (What vs. how):** Compact `T3c` states *what* changed; `T5` shows *how* it changed with line numbers, surrounding context, and explicit `+` / `-` signs in review (`X1`) and full transcript (`X2`).
- **UI-T5.2 (Colorless legibility):** Explicit `+` and `-` markers stay visible even when diff colors are disabled or monochrome defaults are active.

## Source owners

| Behavior | Source |
| --- | --- |
| User message rail and card styling | `src/ui/assistant/user_message_card.zig` |
| Assistant Markdown wrapping and streaming blocks | `src/ui/render_engine/transcript_blocks.zig`, `src/ui/render_engine/assistant_wrap.zig` |
| Tool group projection, repeat keys, and turn recap | `src/ui/transcript/tool_group_projection.zig` |
| Diff formatting | `src/core/output/diff.zig` |
