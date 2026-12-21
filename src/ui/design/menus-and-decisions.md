# Menus (`F2`), Decisions (`D1` to `D3`), and Expanded Views (`X1`, `X2`)

Interactive overlays share consistent structure, focus ownership, and restoration rules so they never corrupt drafts or leak into scrollback.

## `F2` Menus and pickers

Slash command completion:

```text
┃ /mo█

commands

  /model    choose what model and reasoning effort to use

↑↓ navigate     enter use     esc close
```

File completion (`@`) and agent switcher:

```text
┃ Inspect @gre█                    agents

  src/greet.ts                       fx 1       Greeting fix          working
  tests/greet.test.ts                └ scout    Check callers         working
                                     fx 2       Release notes         idle
↑↓ navigate   enter use   esc close
                                   ↑↓ preview   enter switch   esc back
```

Shared anatomy across `/slash`, `@file`, inline settings, model catalog, session resume, and agent switcher:

```text
[Optional search input]
[Title]

[Selected item]
[Other items]
[Optional more indicator]

[F4 contextual keyboard controls]
```

- **UI-F2.1 (Unified menu anatomy):** Every inline picker or catalog menu uses the shared structure (optional search, title, selectable rows, optional overflow indicator, contextual `F4` controls).
- **UI-F2.2 (Clean space release):** `F2` claims only its allocated rows while open and releases them immediately on close.
- **UI-F2.3 (Draft and scrollback preservation):** Opening, filtering, or closing a menu never destroys the user's draft, loses cursor position, or commits menu rows to scrollback.

## `D1` to `D3` Decision panels

`D1` Question:

```text
What should replace an empty name?

  ❯ 1. Guest
    2. The account name

    Type an answer

↑↓ options     enter answer     esc cancel
```

`D2` Command approval:

```text
Permission needed · Choose one · Command

Would you like to run the following command?

  bun test tests/greet.test.ts

  ❯ 1. Yes
    2. Yes, and don't ask again for this exact command
    3. No

1–3 choose now     enter confirm     esc cancel
```

`D3` Subagent wait card:

```text
! signer: Sign-in expired
  waiting 1s

  ❯ 1. Retry
    2. Sign in
    3. Change model
    4. Open signer's screen
    5. Stop signer

↑↓ choose     enter run     esc cancel this turn
```

- **UI-D1.1 (Exclusive focus):** Active decision panels (`D1`, `D2`, `D3`) own keyboard focus until answered or cancelled.
- **UI-D2.1 (Complete decision context):** Every prompt identifies who is asking (such as a subagent name), the exact target or command, the full scope before acceptance, explicit numbered/selectable choices, and the cancel/exit key.
- **UI-D2.2 (No accidental consent):** Draft text typed before a prompt appeared can never accidentally answer it, and a disappearing status hint never acts as consent.
- **UI-D3.1 (Named wait owner):** Subagent wait cards (`D3`) always identify which agent is waiting, why it stopped, and direct recovery actions.

## `X1` Approval review and `X2` Full transcript

`X1` File or command approval review (alternate screen):

```text
Edit src/greet.ts +1 -1
───────────────────────────────────────────────────────────────
  11   function greet(name) {
  12 -   return "Hi " + name;
  12 +   return "Hi " + (name || "Guest");
  13   }
───────────────────────────────────────────────────────────────
  ❯ 1. Apply once
    2. Apply for this session
    3. Don't apply

1–3 choose now    ↑↓ options    wheel scroll    enter confirm    esc cancel
```

`X2` Full transcript (`Ctrl+O`, alternate screen):

```text
┃ Fix the empty name in the greeting.

  14:02  ● Ran git grep greet
           src/greet.ts:12: return "Hi " + name;
           exit 0

  14:02  ● Edited src/greet.ts +1/-1
           12 -   return "Hi " + name;
           12 +   return "Hi " + (name || "Guest");

  14:02  ! skills: 1 discovery issue
           Check the name in SKILL.md.

  esc close · pgup/pgdn scroll
```

- **UI-X1.1 (Review before write):** `X1` displays the proposed `T5` diff (or scrollable `  $ <command>`) and `D2` choices before any write or execution occurs. Rejection never counts as a change.
- **UI-X2.1 (Complete chronological evidence):** `X2` (`Ctrl+O`) displays individual calls in chronological order with timestamps, untruncated paths, full command stdout/stderr, full diffs, live streaming tail, and full-only notices. Its bottom row is 2-space indented gray navigation keys with no divider bar.
- **UI-X2.2 (Exclusive alternate screen and clean restore):** Only one `AlternateScreenOwner` holds the alternate screen at a time (R1.6). Closing `X1` or `X2` restores the previous inline view, selection, draft, cursor, terminal modes, and native scrollback.

## Source owners

| Behavior | Source |
| --- | --- |
| Menu frame layout and selection | `src/ui/footer/menu_frame.zig`, `src/ui/render_engine/footer_layout.zig` |
| Inline approval and wait cards | `src/ui/footer/approval_ui.zig`, `src/ui/footer/wait_card_ui.zig` |
| Alternate-screen file/command approval review (`X1`) | `src/ui/approval_screen.zig` |
| Alternate-screen full transcript (`X2`) | `src/ui/full_transcript_screen.zig`, `src/ui/footer/paint_plan.zig` |
| Alternate-screen ownership and mode restoration | `src/ui/shell_runtime.zig` |
