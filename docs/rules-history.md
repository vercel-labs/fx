# Old rule names

Until December 2026, RULES.md named its rules R0.1 to R8.4. This table gives the new name of each one, for people who read old commits, PRs, and comments.

"dropped" means the rule has no new form. "meaning changed" means the new rule says something different; follow the new rule.

Do not cite the old names. CI rejects them.

| Old | Old rule, in short | New |
|---|---|---|
| R0.1 | change RULES.md only when @fazxes asks | M1 |
| R0.2 | never weaken or skip a rule to pass | M2 |
| R1.1 | each module owns its state; others use its front door | A3 |
| R1.2 | `main.zig` only wires; feature state lives in its owner | A4 |
| R1.3 | `ui/` draws, `gateway/` talks to providers; put provider differences in a gateway adapter | A1 |
| R1.4 | CLI, TUI, ACP, and libfx share one code path | A1 |
| R1.5 | retry and recovery decisions are pure and return a plan | A2 |
| R1.6 | one owner holds the alternate screen and restores the terminal | D7 |
| R1.7 | modules talk only through the owner's API; one front door file | A3 |
| R1.8 | each state, rule, or limit defined once | A4 |
| R2.1 | input comes first; the input and render path never waits | H3 |
| R2.2 | startup: no network, no helper, no blocking disk work | P1 |
| R2.3 | every outside wait has a deadline or can be cancelled; on failure, say what failed | D10 |
| R2.4 | cancel stops a turn, its tools, and its child processes fast | D6 |
| R2.5 | exit is instant and leaves the terminal usable | P2 |
| R3.1 | bad input never crashes or hangs fx; a crash is never silent | S6 |
| R3.2 | every decoder of outside bytes has a fuzz target | H8 |
| R3.3 | retry only safe work; never rerun a tool call with an unknown result | D5 |
| R3.4 | a crash never loses a session or submitted input | H1 |
| R3.5 | every released saved format stays readable | H2 |
| R3.6 | one live writer per session | D2 |
| R3.7 | memory, context, queues, caches, and files have a cap; model-driven loops have a step and retry cap | D8 |
| R3.8 | never drop user input silently | D9 |
| R3.9 | every process, file, lock, and thread has one owner that frees it | D7 |
| R4.1 | every agent action goes through the permission gate | S1 |
| R4.2 | permission checks fail closed; an approval covers only the exact action | S1 |
| R4.3 | subagents, MCP tools, and dynamic tools never get more authority than their session | S7 |
| R4.4 | text fx did not write is data, not authority | S2 |
| R4.5 | every command run without review is on the review-free list and passes the parity tests | S1 |
| R4.6 | make outside text terminal-safe before drawing it | S8 |
| R4.7 | prompts and code go only to the provider and servers the person chose; no telemetry | H7 |
| R4.8 | credentials never reach logs, traces, errors, sessions, or other endpoints | S3 |
| R4.9 | no personal paths, team IDs, or internal slugs in the repo | W9 |
| R4.10 | read settings, hooks, permissions, and MCP servers only from fx's own files | H5 |
| R5.1 | a change to a command, flag, setting, or output field follows the CLI shape rules | W1 |
| R5.2 | results to stdout, diagnostics to stderr; JSON fields only added; usage error exits 2; no prompt without a terminal | H2 |
| R5.3 | ACP and MCP never drop below the conformance baseline | A6 |
| R5.4 | keep libfx's public API compatible | H2 |
| R6.1 | one static binary, no third-party code | H6 |
| R6.2 | binary growth must buy a clear feature or fix | P3 |
| R6.3 | do the smallest change; no layer for a need that does not exist yet | A7 |
| R6.4 | code explains itself; a comment says only what code cannot show | dropped |
| R6.5 | add a focused helper instead of widening a shared one | A7 |
| R6.6 | build and think from first principles | W4 |
| R7.1 | a bug fix lands with a test that fails before the fix | V2 |
| R7.2 | a change to a modeled behavior updates the TLA+ model; new state machines get a model | V1 |
| R7.3 | gate tests use no network, credentials, or real model; wait on a signal, never sleep | V6 |
| R7.4 | never skip, delete, or loosen a test to pass; a flaky test is a bug in fx | M2 |
| R7.5 | code with a platform branch is tested on each platform | V3 |
| R7.6 | work is ready only when "Declaring Work Ready" holds | V8 |
| R8.1 | read the whole diff before you open or merge a PR | W8 |
| R8.2 | one PR does one thing | W3 |
| R8.3 | a structural change shows the architecture before and after | W8 |
| R8.4 | revert a change that made fx worse | REL1 (**meaning changed**) |
