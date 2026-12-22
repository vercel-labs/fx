# Visual Tokens, Symbols, and Accessibility

Every component uses shared semantic symbols and theme slots rather than ad-hoc colors or private glyphs.

## Standard symbols

| Role | Glyph | Notes |
| --- | --- | --- |
| User message and editable composer rail | `┃` | Connected vertical rail (`T1`, `F1`) |
| Pending steering rail | `┋` | Dotted vertical rail (`F0`) |
| Tool group header | `●` | Owned exclusively by tool groups (`T3`) |
| Tool tree branches | `├`, `└` | Aligned children (`T3a` to `T3e`) |
| Live activity marker | `•` | Blinks on 500ms clock lock (`A1`) |
| Field separator | `·` | Separates status segments and counts |
| Fast / Ultrafast indicator | `⚡︎` | Plain for fast mode; yellow for ultrafast mode |
| Semantic notices | `»`, `i`, `✓`, `!`, `✗`, `⊘` | Neutral, info, success, warning, error, cancelled (`N0` to `N5`) |
| Diff markers | `+`, `-` | Always kept alongside diff color (`T3c`, `T4`, `T5`) |
| Selection pointer | `❯` | Decision panels (`D1` to `D3`, `X1`) |
| Navigation arrows | `↑↓`, `←→` | Lowercase key hints (`F4`) |

## Theme architecture

- **Monochrome-first built-ins (`fx-dark`, `fx-light`):** Default terminal-following themes keep diff markers monochrome and recovered tool failures dim (`failure_style`), so routine work stays calm and failures the model recovers from do not shout.
- **Shipped named themes:** `geist`, `breadbin`, `dotmatrix`, and `beige` (`named_themes` in `src/core/shared/theme.zig`).
- **Custom themes:** Native fx JSON slot schema and VS Code theme schema (`colors` + `tokenColors`).
- **Terminal palette mode (`palette_only`):** Uses only the terminal's default foreground and 16 palette colors with bold and reverse, and no background fills.
- **Capability adaptation:** Truecolor hex colors quantize cleanly to the xterm-256 palette when truecolor is unavailable.

## Token families

| Family | Theme slots (`src/core/shared/theme.zig` / `src/ui/render.zig`) |
| --- | --- |
| Chrome | `divider_style`, `hint_style`, `statusline_style`, `tag_style`, `subtitle_style`, `dim_style`, `permission_auto_style`, `accent_style`, `user_card_marker_style`, `user_card_accent_style`, `selected_completion_style`, `approval_button_inactive_style`, `link_style` |
| Semantic | `warning_style`, `green_style`, `red_style`, `failure_style`, `system_notice_label_style`, `system_notice_text_style`, and per-tone notice styles |
| Diffs | `diff_added_style`, `diff_removed_style`, `diff_added_word_style`, `diff_removed_word_style`, `diff_added_marker_truecolor`/`fallback`, `diff_removed_marker_truecolor`/`fallback` |
| Markdown and code | `heading_open`, `quote_open`, `list_marker_open`, `rule_open`, `inline_code_open`, `task_completed_open`, `tool_stdout_style`, `tool_stderr_style`, and `SyntaxPalette` (`keyword`, `string`, `number`, `comment`, `function`, `variable`, `operator`, `constant`, `type`, `punctuation`, `code_function`) |
| Multi-agent | `agent_1_style` through `agent_6_style` |

## Rules

- **UI-TOK.1 (Shared tokens only):** Components read styling from `src/core/shared/theme.zig` and `src/ui/render.zig` rather than hardcoding ANSI escapes.
- **UI-TOK.2 (Monochrome-first defaults):** Built-in `fx-dark` and `fx-light` keep diff markers monochrome until a theme or variant pin is explicitly chosen, and keep `failure_style` dim unless a named theme sets its own red.
- **UI-TOK.3 (Color never acts alone):** Every semantic state keeps an explicit symbol or wording (`+`/`-`, `!`, `✗`, `✓`, `full access`) so dark, light, `palette_only`, and `NO_COLOR` output remain unambiguous.
- **UI-TOK.4 (Lowercase key hints):** Footer keyboard hints use lowercase key names and short verbs (`↑↓ navigate`, `enter use`, `esc close`) and must remain legible against both dark and light backgrounds.
- **UI-TOK.5 (Terminal-safe outside text):** All external text passes through terminal sanitization (`text_utils.terminalSafe`) before painting (R4.6).

## Source owners

| Behavior | Source |
| --- | --- |
| Theme structs, built-ins, named themes, VS Code and native JSON parsers | `src/core/shared/theme.zig` |
| Active style resolution, `failureStyle`, `fast_marker`, `applyTheme` | `src/ui/render.zig` |
| Notice glyphs | `src/core/shared/types.zig` |
