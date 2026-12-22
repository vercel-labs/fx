# Notices (`N0` to `N5`) and Warning Placement

Transcript notices record persistent events, command outcomes, warnings, errors, and cancellations inside the transcript stream.

## Notice tones (`N0` to `N5`)

```text
N0  Neutral       » session: renamed to "greetings"
N1  Information   i background: command 7 started
N2  Success       ✓ update: fx has been updated
N3  Warning       ! skills: 1 discovery issue
                    Check the name in SKILL.md.
N4  Error         ✗ session: usage: /rename <title>
N5  Cancelled     ⊘ Cancelled
```

| ID | Tone | Glyph | Meaning |
| --- | --- | --- | --- |
| `N0` | Neutral | `»` | Quiet state or command confirmation |
| `N1` | Information | `i` | Informational background or session fact |
| `N2` | Success | `✓` | Completed operation (update, compaction, setting) |
| `N3` | Warning | `!` | Persistent warning that matters after the moment passes |
| `N4` | Error | `✗` | Permanent failure or invalid command usage |
| `N5` | Cancelled | `⊘` | User-initiated cancellation (or plain `Cancelled` turn line) |

- **UI-N0.1 (Exact glyphs):** Semantic notices always lead with their exact tone glyph: `»` neutral, `i` information, `✓` success, `!` warning, `✗` error, `⊘` cancelled. Tool groups own `●`; notices never use `●`.
- **UI-N1.1 (Glyph and topic styling):** The leading glyph draws bold in its tone's color slot. When `topic` is non-empty, `topic:` draws at normal weight in that same tone color. When `topic` is empty, fx omits the colon and renders the body directly after the glyph.
- **UI-N2.1 (Body and detail layout):** Notice body text renders in `system_notice_text_style`. Optional detail lines start on their own dim rows with a 2-space continuation indent, except tree lines beginning with `├ ` or `└ `, which remain at column 0.
- **UI-N3.1 (Inline vs. full detail):** Concise, actionable explanations appear inline. Long technical diagnostics use full-only visibility and render only in `X2` full transcript.
- **UI-N5.1 (Calm cancellation):** User cancellation stops live activity cleanly and never renders as a crash or error.

## Warning and event placement policy

**Severity is not a destination.** Choose the destination by lifetime and required user action:

```text
1. Active mode / key cue / update  ──►  F4 Status line (1 row)
   full access · gpt-6.3-astra             update ready: ctrl+g to reload
   auto · gpt-6.3-astra                                esc again to clear

2. Live retry / compaction         ──►  A1 Activity line (replaced, never saved)
   • Gateway error · retrying (try 2)
   • Compacting 42% (3s)

3. Single tool failure             ──►  T3e Tool child (stays on its action)
   ● Edited files
     ├ Edited main.zig +12/-3
     └ Couldn't edit test.ts · text not found

4. Persistent warning / error      ──►  N3 / N4 Transcript notice (saved)
   ! skills: 1 discovery issue
     Check the name in SKILL.md.
   ✗ gateway: request failed (HTTP 503)

5. Human consent / choice          ──►  D1 to D3 Decision panel (owns keys)
   Permission needed · Choose one · Command
   ❯ 1. Yes   2. Always for this command   3. No

6. Full output / raw diagnostics   ──►  X2 Full transcript (Ctrl+O)
   exit 1 + untruncated stdout/stderr + full-only notices
```

- **UI-P1.1 (General warnings by lifetime):** A general warning with no specific tool appears in `F4` while it actively applies, and in `N3` only when the user needs a record of it afterward.
- **UI-P1.2 (No duplicate failure warnings):** A failed tool action reports its failure on its `T3e` child row and does not emit a second standalone transcript warning unless the second warning requires a different user action.
- **UI-P1.3 (Permanent failures settle to `N4`):** When automatic retries stop permanently, fx removes `A1` and writes one `N4` error notice with the outcome and next action.

## Source owners

| Behavior | Source |
| --- | --- |
| Notice tones and `noticeGlyph` | `src/core/shared/types.zig` |
| Semantic notice layout, bold glyph, topic weight, and continuation indent | `src/ui/render_engine/transcript_blocks.zig` |
| Notice theme tone mapping | `src/ui/render.zig` |
