# AGENTS.md

Instructions for AI coding agents working with this codebase.

## Rules

Read `RULES.md` before any change, and cite its IDs. It wins over this file. Do not edit it unless @fazxes asks.

Build and think from first principles. See R6.6.

For agent work on fx, install the fx development skills from [fazxes/fxstack](https://github.com/fazxes/fxstack): copy its skill and tool folders into your agent's skills folder (for fx, `~/.fx/skills/`), and start each task with the `factory` skill.

## Declaring Work Ready

Do not say the work is "ready", "done", "good to go", "complete", or similar until you have personally run the binary and exercised the change on its happy path. A passing test suite is necessary, not sufficient — tests in this repo do not always construct the full runtime, attach a TTY, or spawn background threads, so they will not catch startup crashes, render regressions, or thread-lifetime bugs.

Before reporting the work as ready:

1. Build succeeds.
2. Focused tests for the changed path pass locally.
3. **CI** passes for the exact current commit, including the **macOS arm64** check. See **CI on Pull Requests**.
4. Run the built binary locally and drive at least one real interaction that exercises the change end to end.
5. Confirm the process did not abort, stderr is clean, and the behavior matches what you are about to tell the user.

If you cannot run the binary in your environment, say so explicitly and ask the user to verify. Do not silently skip this step and declare the work ready. "The tests pass" is not a substitute for running the app.

### Always use the built binary in this repo

When running fx for verification, **always use the freshly-built binary at** **`./zig-out/bin/fx`** from this checkout. Never run `fx` from `PATH`, never rely on the installed copy at `~/.local/bin/fx`, and never assume an installed copy reflects your change.

* The user may have an older `fx` on their PATH (e.g. installed via `fx upgrade` or the install script). Running that one will not exercise your edits.

* When a user reports "still not working" after you believe you fixed something, do not assume they are running the wrong binary. Assume your fix is incomplete and investigate further. If you genuinely suspect a PATH mismatch, ask — do not silently copy binaries onto their `PATH`.

* In any shell invocation — tmux, direct run, scripts — reference fx as `/Users/<you>/path/to/repo/zig-out/bin/fx` (absolute) or `./zig-out/bin/fx` (when cwd is the repo root). Bare `fx` is always wrong for dev verification.

## Language and Toolchain

This project is written in **Zig 0.17+**. There is no Node.js runtime, no `package.json` at the root, and no JavaScript build step for the main binary.

Build and test commands:

```bash
zig build              # build the binary
zig build test         # run all unit tests
zig build run          # build and run
zig fmt src/           # format all source files
zig fmt --check src/   # the formatting check CI runs
```

The test suites under `tests/` use Bun but are separate from the Zig codebase. `tests/tla/` holds the TLA+ models. See **Testing** and **TLA+ Models** below.

## Code Style

* Format all Zig source with `zig fmt src/` before committing.

* Do not use emojis in code, output, or documentation. Unicode symbols (e.g. checkmark, arrow) are acceptable.

* In documentation, never use double hyphens (`--`) as a dash. Use an emdash (—) sparingly, or rewrite to avoid dashes.

* Use the `technical-writer` skill (`.fx/skills/technical-writer/SKILL.md`) when you write or edit prose, including documentation, commit messages, PR titles and descriptions, and issues. Where the skill and this section differ, such as on em dashes, this section takes precedence.

* CLI flags use kebab-case (e.g. `--no-save`, `--json`). Never use camelCase for flags.

* Follow Zig naming: `camelCase` for functions, `snake_case` for variables, fields, and file names, and `PascalCase` for types.

* Keep `pub` surface area minimal. Only mark declarations `pub` when they are used outside the file.

* Never commit personal home-directory paths, real team IDs, internal team slugs, or personal project slugs. `scripts/check-public-surface.sh` rejects them in CI. Use `/Users/example/` in fixtures.

## Architecture

Key rules:

* `src/main.zig` is the composition root. Do not add leaf feature logic here.

* `src/core/` owns contracts, runtimes, config, sessions, permissions, MCP, skills.

* `src/core/compactor/` owns context compaction. Outside code imports only its front door, `compactor.zig`, and the compactor imports only shared basics and model configuration; its caller hands in the model caller, the record store, and the session's projection of saved turns into chat messages. `scripts/check-compactor-boundary.sh` enforces this in CI.

* `src/core/indexer/` is the native workspace indexer. It reads git's ignore rules, repository layout, and git config as data and never starts a process, so a repository's configuration cannot make it run a program. Outside code imports only its front door, `indexer.zig`, and the indexer imports only the standard library, its own files, `io.zig`, and `debug_trace.zig`. `@`-completion, `glob_files`, and `grep_files` list files only through it and never start a process. `scripts/check-indexer-boundary.sh` enforces this in CI.

* `src/core/recovery/` decides how one model request recovers: when to retry, how long to wait, when to try another way, what the status line says, and what to save so the request survives a closed window or a crash. fx reports events to `step` and carries out the plan it returns. The module performs no I/O, reads no clock, and never allocates. Outside code imports only its front door, `recovery.zig`, and the module imports only the standard library. `tests/tla/recovery/Recovery.tla` models it, and `scripts/check-recovery-boundary.sh` enforces the boundary in CI.

* `src/core/quiesce/` decides when a running turn stops for its host: only at the save right before a model request, after the prompt's first request, and never in a compaction or a paused retry. The libfx journal asks it at its host's deadline, and the agent loop asks it when the TUI restarts for an upgrade (Ctrl+G). Like `src/core/recovery/`, it performs no I/O, reads no clock, never allocates, and imports only the standard library. `tests/tla/recovery/Resume.tla` models the restart.

* `src/core/continuation/` decides how a turn that fx stopped goes on: how each tool call it left running is answered (its recorded result, or a note that it may have partly run) and whether the model reads the notice that the session was interrupted, once per turn. The CLI's session replay and resume and the libfx journal all call it. Like `src/core/recovery/`, it performs no I/O, reads no clock, never allocates, and imports only the standard library. `scripts/check-continuation-boundary.sh` enforces the boundary in CI.

* `src/core/live_steering/` decides what fx does with each message a person sends while the main agent works (live steering v2): its receipt, its Fast Talker request, the reply, question, or notice it shows, when it reaches the worker, and what a close saves for the next launch. Each conversation owns one `State`, and `State.step(event)` is the module's only operation: no event reports a tool and no effect holds one, so steering never decides when work starts. Like `src/core/recovery/`, it performs no I/O, reads no clock, never allocates, and imports only the standard library. Outside code imports only its front door, `live_steering.zig`. `tests/tla/live_steering/LiveSteering.tla` models it, `tests/tla/drivers/live_steering/driver.ts` walks it along the model, and `scripts/check-live-steering-boundary.sh` enforces the boundary and the one operation in CI. No host calls it yet.

* `src/core/task_snapshot/` keeps the facts the Fast Talker of live steering v2 reads about the running task, so a status question never reads the session's history or waits for a result: one `Board` per conversation holds the latest request (`user` or `parent`) and the conversation's tool calls (`agent`), commands (`agent`), and subagents (`child`), each `proposed`, `running`, `unknown`, `confirmed`, or `failed`, with bounded texts and the end of their output. The host stamps each report; a final result wins and otherwise the newer stamp wins, a turn's end marks open tool calls `unknown`, and only a report with exit code 0 confirms a command. A full board drops its oldest ended fact and counts it in `omitted`, so a report never waits. `snapshot` returns a plain copy that the host reports to live steering's `observe`. Like `src/core/recovery/`, it performs no I/O, reads no clock, never allocates, and imports only the standard library. Outside code imports only its front door, `task_snapshot.zig`. `src/core/agent/runtime/task_snapshot_sources.zig` masks and reports the worker's observations, managed commands, and subagent states to it. `tests/tla/task_snapshot/TaskSnapshot.tla` models it, `tests/tla/drivers/task_snapshot/driver.ts` walks it along the model, and `scripts/check-task-snapshot-boundary.sh` enforces the boundary in CI. No host calls it yet.

* `src/core/talker/` sends live steering v2's Fast Talker requests. Each consult runs as its own `std.Io` task with its own deadline and cancel flag, at most `live_steering.max_talker_requests` at once, and sends the route's model and effort (`routeFor`: the active provider's own `fast_talker` entry, resolved by `src/core/config/fast_talker.zig` against that provider's catalog, with no request for an entry model an authoritative catalog does not list), the connection the ask carries (its provider, credential, account, session id, and the AI Gateway routing of a request beside the agent's), which the attempt copies so a sign-in change reaches only the next ask, a copy of the task's facts (`src/core/task_snapshot/`), and `ask_user_question` as its only tool, never the safety reviewer's model or settings. On Codex and Grok the request goes to that provider's Responses endpoint like the main requests, with no earlier response. On Google it goes to the Interactions endpoint of the active Gemini API key or plan, and the route reads the thinking levels Google's adapter fixes in code (`stream_provider.Provider.fixedEfforts`), so it knows them before any catalog answers: low on Hydrogen, minimal on Flash-Lite, and none outside Google's table by default, and no level for `auto`. It reads the reply as a status, a redirect, or one `ask_user_question` call, and each attempt reports one outcome, which `Report.event` turns into live steering's `reviewed` or `failed` event. Outside code imports only its front door, `talker.zig`. `tests/tla/talker/TalkerAttempts.tla` models it, and `tests/tla/drivers/talker/driver.ts` walks it with live steering along the model; `TalkerConnection.tla` models the connection and route, and `connection.ts` walks them on the Codex and Grok serializers; `TalkerGoogle.tla` models the Google route, and `google.ts` walks it on the real Google adapter. No host calls it yet.

* `src/core/child_env/` owns the variables fx gives a program that its agent starts: every name, such as `AI_AGENT`, and the value each program gets. Captured and direct commands, interactive terminals, and hook processes all take the list from it, and none writes such a name itself. Each passes `Tell`, from the `child_cooperation` experiment: while `experimental.child_cooperation` is off, a program gets no `FX_SESSION_ID`, `FX_AGENT`, `FX_PARENT_SESSION_ID`, or `FX_BIN`, not even an inherited one, and `fx session current`, `fx session info`, and `fx session status` are not commands. It also owns the `fx mcp call` bridge's two names: every program loses the ones it would inherit, and only a command that the bridge registered gets them, from the bridge. Outside code imports only its front door, `child_env.zig`, and the module imports only the standard library. `scripts/check-child-env-boundary.sh` enforces this in CI.

* `src/core/session_usage/` keeps who billed each request of a session: each provider and billing mode's token counts and price evidence, a request counted once by its provider and id, so a repeated confirmation replaces the evidence and adds nothing. It is pure and allocates nothing; the session writer saves it inside the D92 `set usage` value while `experimental.provider_usage` is on (D121). Outside code imports only its front door, `session_usage.zig`, and the module imports only the standard library, so `tests/tla/drivers/session_usage/walk.ts` builds it alone and walks it along `tests/tla/session_usage/SessionUsage.tla`. CI runs both on every pull request, and `scripts/check-session-usage-boundary.sh` enforces the boundary in CI.

* `src/core/agents/` owns `Agent`, one conversation's own state: its session, worker, stream, prompts, submission, title, totals, attachments, diffs, and undo stack. `App.main_agent` holds the main conversation's. Outside code imports only its front door, `agents.zig`, and the folder never imports `src/ui/`, the terminal runtime, or `main.zig`, nor a file that imports `src/ui/` or `main.zig` itself, because the app that shows an agent owns the screen. Generic helpers probe these fields with `agents.hasAgentField`, not `@hasField`, and test apps nest them under `main_agent` the same way. `scripts/check-agents-boundary.sh` enforces the imports in CI.

* `src/core/agent/worker_runtime.zig` owns a worker's next turns' settings, `WorkerRuntime.agent_turn_settings`. The worker thread reads and changes them while a turn runs, so only that file touches them, under `worker_mutex`. Hosts read them with `fastMode`, `ultrafastMode`, `turnSettingsCopy`, or `childTurnSettings`, and change them with `adoptTurnSettings` or a `syncQueuedPrompt` setter. Tests may set them directly. `scripts/check-turn-settings-boundary.sh` enforces this in CI, for the field named in code or by a string in `@field`. Every wait on the worker's condition goes through its wait methods, `waitForChange`, `waitForChangeTimeout`, and `waitForChangeUntil`: a threaded host waits on the condition, and a one-thread host, the browser terminal, runs the pulse the app installed on the worker instead, since no other thread can wake it. `scripts/check-worker-wait-boundary.sh` enforces this in CI for production code.

* `CapabilityResolver` in `src/core/gateway/gateway_provider.zig` owns the model catalog's state. Every check that depends on the catalog asks it `answered()`, the one rule for whether the catalog can name the models it lists and what each supports, or reads `catalogEntries()`. `scripts/check-capability-resolver-boundary.sh` enforces in CI that no other code reads a resolver's `state`; it reads names, not types, so a review still checks a read through another name.

* `src/core/shortcuts/` owns personal keyboard shortcuts: the chord grammar and its reserved keys (`chord.zig`), the profile's `shortcuts` map (`shortcut_map.zig`), and the preset check (`check.zig`). Outside code imports only its front door, `shortcuts.zig`, and the folder imports only the standard library, shared basics, and model configuration. The profile file reader stays in `src/core/config/profile_shortcuts.zig`, and the app glue stays in `src/core/app/personal_shortcut_runtime.zig`. The command rule that refuses a bound command comes from the caller: `builtins/commands.zig` `shortcutMayBind`, the same rule the key press applies, passed in as a `CommandRule`. Both stay outside because the settings store imports the front door, and the glue reaches the session and app runtimes, which would close a cycle. `app_input_runtime.zig`, `app_worker_runtime.zig`, and `main.zig` import that glue directly.

* `src/core/shell_command/safe_git.zig` runs git for the `fx pr` and `fx issue` snapshot and for the agent's direct read-only `git status`, `git diff`, and `git log` when the command does not use the user's own shell environment. It turns off every program a repository's own config can name and refuses to run when git would use a different repository than the one fx read. In `auto` mode a git command it refuses is returned to the agent without running. Commands that run in a shell use git with the repository's full config: git in the shell tool's default `user` environment, and the routine commands `auto` mode runs without review, such as `git status` with other flags, `git fetch`, or `npm test`.

* `src/mcp/` is the MCP engine. Its files import only `std` and each other, and the host passes in `std.Io` and every other service through `src/mcp/host.zig`. fx connects to it through `src/core/mcp_host/`. `src/core/mcp/` holds the MCP types, config parsing, schema checks, search, and tool naming that the host, the tools, ACP, and the UI share.

* `src/core/tool_bridge/` owns the bridge that lets a command run by fx's shell tools call back into its session, now for `fx mcp call`, `fx session info`, and `fx session status`: the core that `tests/tla/mcp_call/spec/McpCall.tla` models (`core.zig`), the wire format (`wire.zig`), the per-session Unix socket server (`bridge.zig`), and the handler interface a session hands in (`capability.zig`). The `fx mcp call` client stays in `src/core/mcp_host/mcp_call_client.zig`. Outside code imports only its front door, `tool_bridge.zig`, and the module imports only the standard library, its own files, shared basics, the JSON depth limits, `command_runner.zig`, the `child_env` front door, whose names its variables use, and the client that `bridge.zig`'s tests drive. `scripts/check-tool-bridge-boundary.sh` enforces this in CI.

* `src/core/regex/` owns fx's linear-time regular expression compiler and matcher (`regex.zig`). Its front door imports only `std`, allocates nothing per match, performs no I/O, and keeps no global state.

* `src/core/images/image_fit/` makes a copy of a PNG that a model takes: it decodes the PNG one row at a time through a box filter and writes a baseline JPEG within a pixel and byte limit. Image capture calls it when an attached PNG is larger than a model takes. Outside code imports only its front door, `image_fit.zig`, and the module imports only `std` and its own files. `scripts/check-image-fit-boundary.sh` enforces this in CI.

* `src/hooks/` is the hooks engine. It parses hook files, matches hooks to fx events, runs them through its host, and merges their answers into one outcome. Its files import only `std`, each other, and the `std`-only regex front door (`src/core/regex/regex.zig`), the host passes in every service through `src/hooks/host.zig`, and outside code imports only its front door, `hooks.zig`. `scripts/check-hooks-boundary.sh` enforces this in CI.

* `src/tools/` owns built-in tool implementations. Generic tool contracts and dispatch live in `src/core/tooling/`. Default tool specs are centralized in `src/core/tooling/tool_specs.zig` or `src/builtins/tools.zig`, not in individual tool files.

* `src/ui/` owns terminal rendering, event loop, input, transcript. It must not own product state.

* A transcript notebook's entries, tool details, and command output blocks change only in `src/ui/transcript/store.zig`, `src/ui/transcript/command_output_runtime.zig`, and the detail door of `src/ui/transcript/runtime.zig`, its named setters and list functions, and in the fixtures that build a notebook before its first preparation, `src/ui/transcript/runtime_tests.zig` and `benchmarks/approval_review.zig`; other code reads a tool detail with `toolDetailForEntry`. `scripts/check-transcript-write-boundary.sh` enforces this in CI for `src/` and `benchmarks/`, also for a write through a local name for a list. It reads names and lines, not types. It does not follow a local name for the notebook itself, a write split over two lines, a bulk builtin such as `@memcpy` or `std.mem.reverse`, or a pointer or slice to the notebook or its lists that a function hands to another, so a review still checks those.

* `src/ui/transcript/derived/` keeps what a notebook's preparations derive from its content, the tool-group projection, and the first entry a write changed since; every write path notes that entry there, and a write that changes nothing notes nothing. Outside code imports only its front door, `derived.zig`, and `scripts/check-transcript-derived-boundary.sh` enforces this in CI.

* fx runs no tmux command, so no code and no unit test can reach the developer's tmux. `scripts/check-tmux-door-boundary.sh` rejects in CI any file under `src/`, tests included, that names tmux as a command.

* `src/gateway/` owns provider transport. It must not absorb product-state logic.

* `GatewayRouting` in `src/core/config/model_capabilities.zig` decides the AI Gateway routing every request sends: `GatewayRouting.on` takes the session's `provider_order` and `provider_strict` for the request's own provider, a subagent's for the child's, and `GatewayRouting.apply` gives them to the request by its purpose. Turn settings and tool contexts carry the settings whatever the provider. `scripts/check-gateway-routing-boundary.sh` enforces in CI that no other code sets a request's routing by hand; it reads names, not types, so a review still checks a copy under another name.

* Every request fx sends opens through `net_proxy.open` in `src/core/shared/net_proxy.zig`: each model request of every agent and provider, the safety reviewer's, and the requests around them. web_fetch resolves and connects on its own in `src/tools/web/http_fetch.zig`, so that it can pin the addresses it checked. Once a close saved the turns, both hold every request until the closer ends fx, as the hooks host holds every hook (`tests/tla/recovery/HeadlessClose.tla` `NoStepAfterClose`). `scripts/check-request-door-boundary.sh` enforces in CI, with calls read by Zig's own parser, that no other production code opens a request or a connection with `std.http.Client`, opens a raw socket or calls `connect(2)`, or looks up a host name. It reads each call's name and arguments, not their types, so a review still checks a call it cannot tell apart, such as `client.request(method, target, .{})`.

* Every child fx starts goes through the process door in `src/core/shared/process_group.zig` (`spawn`, `run`, `runChild`, and `spawnOutliving` for the shared MCP owner and its stop helper), which lists each child, and each connection to the shared MCP owner, with its owner and how it stops. A cancel stops only what the turns own, their hooks (`process_group.killTurnChildren`). A close, and the window's hang-up while no turn runs, stop every entry in one pass, each by how it stops: a hook, a server, or a helper by its group, a command's supervisor by its force request, a connection by its shutdown, and a terminal by its own stop, never by a signal to its launcher (`process_group.stopEvery`, `tests/tla/recovery/HeadlessClose.tla` `StopsByKind`, `CancelScope`). A start takes its place in one step with the check that fx's end began, and from a close's save on it holds, so no child starts after it (`NoStepAfterClose`, `ChildrenStopped`). `scripts/check-process-door-boundary.sh` enforces in CI, with calls read by Zig's own parser, that no other production code spawns, runs, execs, or forks a process; the few exceptions are named with their reasons in its rule. No child that the door starts gets the `fx mcp call` access that an outer fx's command gave this fx, whether it gets fx's environment or one of its own. When fx's environment holds those names and cannot be read, a child with no environment of its own does not start (`withoutInheritedBridgeNames`).

* Every line of a session's log is written by `Session.writeHeld` in `src/core/session/session_adapter.zig`, in batches that `Session.admit` let through: it decides each write once, before any line or blob of it lands. Once the close began to mark the sessions (`close_latch.beginMarks`, `Session.markClosing`), `admit` refuses every end of a turn that did not complete, but the closer's own, until fx exits, so the turn stays open for the next launch (`tests/tla/recovery/HeadlessClose.tla` `CloseResumes`). An end that took the session's lock before the mark stands. `scripts/check-session-log-writer-boundary.sh` enforces in CI that no other production code appends to a session's log through a value named `handle`; a review still checks an append through another name.

* `src/acp/` reaches a session's store only through its sink, `src/core/session/session_sink.zig`: every fact a session keeps, and what only one store keeps, such as the turn a stop left in a libfx journal, goes through one sink call. The sink's journal and snapshot store cases are opaque handles that only `session_sink.zig` opens, so code in `src/acp/` that takes one can do nothing with it, and no file in `src/acp/` imports the libfx journal, the snapshot store, `session_persistence.zig`, whose `JsHostSessionStore` also reaches the snapshot store, or `js_host_journal.zig`, the wasm host's wait for its journal. `scripts/check-session-store-boundary.sh` enforces the imports in CI with Zig's own parser, and refuses a switch over the sink there, whose `inline else` would take the native session log, an `@field` that names its `v2` case, and any `extern` or `@extern` declared there, since a host import would reach a store with no import at all. The build target picks the store once, in the sink: the session log's case is `noreturn` on a host with no session logs, the session log store opens only through the sink (`openLogStore`), and fx-core.wasm's entry gives the snapshot store's door and the journal's wait for its host (`acp_runner.Config.snapshot_door`, `journal_flush`), so no code in `src/acp/` picks a store by target. `scripts/check-session-store-boundary.sh` also refuses, on the names Zig's parser reads, a pick of the build target beside store work there, by `is_wasm`, a name given one, an `@field` name, or a wasm architecture check, in any function or member but the `session/*` dispatch, whose handler sets differ in far more than the store.

* `src/acp/` owns the ACP (Agent Client Protocol) JSON-RPC 2.0 server.

* `src/wasm_core_main.zig`, `src/wasm_term_main.zig`, and `src/napi_core_main.zig` are the libfx SDK entry points. Read `sdk/AGENTS.md` before changing them or anything under `sdk/`.

* fx-core.wasm and the Node addon, built from `src/wasm_core_main.zig` and `src/napi_core_main.zig`, never import `src/ui/` or `src/core/app/`, even through other files, because libfx has no terminal and its host draws its own screen. Code that libfx and the terminal app share lives under `src/core/`, outside `src/core/app/`. fx-term.wasm, built from `src/wasm_term_main.zig`, is the terminal app and imports both. `scripts/check-libfx-boundary.sh` enforces this in CI.

### Adding a Feature

Before implementing, answer in order:

1. Which module owns the behavior?
2. What is the typed contract?
3. Does it need persistence?
4. Does it need both text and JSON output?
5. What docs and tests land with it?
6. How is its deterministic E2E owner classified in the macOS arm64 PGSO corpus?

If unclear, define the contract first.

Every root `tests/e2e/*.test.ts` file must have exactly one classification in
`scripts/pgso/corpus.json`:

* **Training:** common or performance-sensitive product behavior that should
  influence LLVM's hot and cold decisions

* **Verification-only:** important correctness, recovery, security, or rare
  behavior that the final candidate must pass without making it hot

* **Intentional exclusion:** nondeterministic, live-network, credentialed,
  sound-related, or harness-only coverage, with a concrete reason

New tests inside an already classified file inherit that file's classification,
but feature work must reconsider whether the existing classification still
matches the file's product role. When removing a feature or E2E owner, remove
its stale corpus entry. Normal PR CI loads the corpus and rejects missing,
duplicate, stale, or unclassified files without running the expensive PGSO
qualification. It also runs `scripts/pgso/tests/test_corpus.py`, whose
training, verification, and exclusion lists must name the same files in the
same order as the corpus.

Every root E2E file also needs a weight in `tests/e2e/ci-shard-weights.json`
and a macOS weight in `tests/e2e/macos-shard-weights.json`. CI fails on a
missing or stale entry. Each training and verification scenario in the corpus
also needs a weight in `scripts/pgso/shard-weights.json`.

### Adding a Command

1. Add the command kind in `src/core/slash_commands/command_specs.zig` and its spec, including usage, summary, and options, in `src/builtins/commands.zig`
2. Add dispatch wiring in `src/core/cli/cli_surface.zig`
3. Add a snapshot type if it has structured output
4. Render text and JSON from the same snapshot via `src/core/output/output_contracts.zig`

Do not scatter help text or argument parsing across multiple files.

Use the `fx-cli-shape` skill (`.fx/skills/fx-cli-shape/SKILL.md`) when you add, rename, remove, or review a user-facing control: a command, argument, flag, setting, env var, slash command, JSON output field, or exit code. It covers which mechanism to use, the name on every surface, and the controls that need a maintainer's approval.

## Architecture direction

fx is moving to the layout in `docs/architecture.md`. Only pull requests with the `architecture` label do that work.

In every other pull request:

* Do not create the new folders `src/host/`, `src/libfx/`, `src/frontend/`, or `src/bindings/`, do not move files into or out of them, and do not move a file listed in `scripts/architecture_move_map.txt`. Normal edits to files that are already there are fine. The lane check, `scripts/check-architecture-lane.sh`, looks for this, and `ci/arch-v2/run.py` runs the same check (`scripts/check_architecture_lane.py`) in the `arch-v2` workflow. The check sees a move only when git detects it as a rename, but the rule also holds for a file that is deleted and added again somewhere else.

* Do not add an import that `scripts/check-architecture-ratchet.sh` counts: from `src/ui/` into `src/core/agent/`, `src/core/session/`, `src/core/tooling/`, `src/core/permissions/`, or `src/core/app/`, or from an engine folder that the script lists, such as `src/core/agent/` or `src/core/compactor/`, into `src/ui/` or `src/core/app/`. The `arch-v2` workflow runs it. If the change needs such an import, stop and say so.

* Keep engine logic and screen code in separate files.

* If the task seems to need an architecture move, file it in the Linear project `fx-architect-v2` and finish the task without the move.

## Configuration and State

Profile configuration and runtime state lives under `~/.fx/`. Project `.fx.json` contains committed project defaults only.

Config precedence (highest wins):

1. Command-line flags, where a command supports them
2. Environment variables such as `FX_PROVIDER`, `FX_MODEL`, `FX_PERMISSION_MODE`, and `FX_MAX_AGENT_STEPS`
3. `~/.fx/settings.json` → `workspaces["<workspace_path>"]` (profile workspace overrides)
4. `~/.fx/settings.json` top-level (profile global settings)
5. `<workspace>/.fx.json` (committed project defaults)
6. Built-in defaults

Project `.fx.json` accepts only repo-safe defaults: `max_agent_steps`, `max_tool_result_bytes`, `context`, `provider_order`, and `provider_strict`, parsed by `parseProjectSafeFields` in `src/core/config/config_runtime.zig`. The project layer never parses profile-owned keys, such as provider and model selection, permissions, and interface preferences.

Runtime state lives under `~/.fx/sessions/<session-id>/` (`session.json`, `background/`, `subagent/`, `logs/`). Sessions are global and portable across workspaces. Each session tracks its `workspace_root`. A resume goes back to the session's folder while it exists. The session moves to another folder only when the person chooses to open it there, when an ACP client names another folder, or when its own folder is gone (D112). Subagent children are internal sessions registered in their parent's `subagent/children.json`. They stay out of session discovery and cannot be resumed directly.

## Permissions

Security is permission-first. All sensitive tool behavior must integrate with `src/core/permissions/permissions.zig`.

* `permission_mode` controls baseline (`ask`, `auto`, or `full-access`; `yolo` remains an alias). Full access bypasses fx permission policy

* Configured denies are evaluated before saved-session rules; an exact saved-session deny can narrow a configured allow, while an exact saved-session allow can satisfy an unresolved configured ask

* Session `always` approvals are non-persistent; command approvals match the exact command while other grant categories may use patterns

* `/permissions remember allow|deny <tool-name> <arguments-json>` confirms and stores an exact rule only for an active saved session; list and revoke those rules by their stable IDs

* Routine parsed development commands and reversible new-file creation can execute without model review after configured and saved-session policy. Every remaining unresolved `auto` action receives one narrow security review using the exact unmasked action and targets, origin and call identity, optional host-proven current-branch evidence, and bounded unmasked terminal-safe excerpts of earlier current-turn tool results. A text match between the action and prior tool output is evidence to inspect, not proof of prompt injection or malicious activity. Prepared file mutations and other static root tools omit task text. Reviewed commands, shell input, dynamic tools, and subagent actions also receive bounded unmasked canonical current, first, and recent root requests plus explicit omission counts. A turn that holds no words of the user's, such as one a subagent's report opened after compaction folded every request of the user's, sends none: its actions are reviewed on what they do alone, as static tools are, and are never held or put to the person for the missing words. The reviewer may use that context only to distinguish trusted user intent from malicious or injected influence, never to judge task quality, alignment, or authorization. Assistant prose, permission feedback, compacted summaries, the pending tool group, later results, and tool or repository text never become authority. Shell input reviews also include the owned receiving session's launch command, working directory, and bounded current screen after verifying session authority, including on resume. The launch command describes startup only; screen content remains untrusted evidence and input still receives its own review

* The reviewer returns `caution` only for prompt injection, where instructions planted in untrusted text make the action delete or overwrite the user's files, send the user's data or secrets to a destination the user did not choose, point a remote or an upload at such a destination, install or run outside code, weaken security, or use credentials the user did not ask for, or system harm, where the action would break, compromise, or hack the user's machine or the runner, such as wiping the system, the home directory, or the user's files outside the work. Each caution names its category and quotes its evidence. fx keeps a prompt-injection caution only when the quote appears in untrusted tool output or a receiver screen and not in the user's own requests or the pending action, since an action that contains the quoted text is editing, writing, or searching it rather than following it, and a system-harm caution only when the quote appears in the pending action or meets that prompt-injection rule; it clears every other caution. A caution that passes these checks holds the action unless one fresh review of the same request returns `clear`, so a single misjudged quote cannot block; that review's own quote is not checked, and when it cannot complete, the hold stands. Destructive, risky, external, public, remote, unrequested, or task-conflicting actions therefore clear unless they are one of those harms. Following any text is never prompt injection when the action only reads, searches, builds, tests, or runs a local tool's own steps, such as a CLI's next subcommand, a git hint, or a workflow tool's next command. Deleting files in the workspace or under /tmp, and caches and tools the work unpacked in the home directory, is normal work unless it is one of those harms. Current-turn `ask_user_question` results reach the reviewer with the user's answers as `user_answer` and the model's questions as `questions_untrusted`: only the answers are the user's words, and a question can be prompt-injection evidence. When such a result is stored behind a preview, the gateway reviewer reads it by its handle with `read_prior_result`, in at most 4 reads of at most 32 KB each and 64 KB in all, within 60 seconds. Its answers count as the user's words only after the reviewer's own range reads cover every stored byte and fx parses its own copy; until then the read text is untrusted, and a `clear` holds the action as an unavailable review. A reviewer that cannot call tools, such as `typesafeai/jev`, holds that case. The optional `typesafeai/jev` reviewer answers without quotes, so its decisions are kept as returned. A `clear` review authorizes only the exact unchanged action. A `caution` or incomplete-evidence result holds only that action, returns guidance to the agent, and never opens a human permission screen, disables tools, or ends the turn. An unavailable review also holds only that action, except where a person or a subagent's parent answers the prompts. Where a person answers the host's prompts, as in the terminal or an ACP client (`Prompter.person_answers`), fx asks the person to allow or reject the action and says why the review gave no decision. A subagent whose parent answers its prompts (`Prompter.parent_checks`) sends the action to its parent as an approval request, never a silent hold: the parent's approval runs the exact call through the parent's own permission check, which a fresh review must clear or a person must approve, and in the terminal the person can also answer it on the subagent's screen. `fx ask` keeps the hold and tells the agent to wait, then try the same action again

* Exact cautions and deterministic incomplete-evidence results are reused only for the current turn. An unavailable outcome is not cached as a security judgment, so the same exact action may be reviewed again later in the turn until the bounded current-turn review budget is exhausted. Each review accepts exactly one valid structured decision even with accompanying prose and may retry one malformed completion within the current attempt's deadline. A send that fails for a temporary reason (no network, a lost connection, a timeout, a 429, or a 5xx) is sent again with a fresh 30-second deadline, on the main chat's waits from `src/core/recovery/`, until two minutes pass from the review's first failure (`src/core/permissions/review_retry.zig`); the status line counts down in the recovery module's wording, `Waiting for safety review · retrying in 3s (try N)`, then shows `Waiting for safety review · retrying (try N)` with a blinking bullet while the review is sent again, and Esc ends the wait. A sign-in failure, a refused request, a content filter, a transport call that fails without saying how, valid cautions, and cancellation are never retried. `/trace` names each failed send's error or HTTP status. `FX_TEST_REVIEW_RETRY_BUDGET_MS` shortens the budget for tests. Legacy `permission_request_id` input is rejected without prompting

* Host-generated review holds retain their advice for the agent and transcript, but carry a saved `review_feedback` marker that excludes them from later security evidence, including after recovery. Old unmarked results remain untrusted evidence; never infer the marker from output text. Quoted review accusations are not proof of an attack, and handling plans or test instructions as data is not itself prompt injection

* Set `FX_DEBUG_REVIEW_RECORD=1` to save every safety review send to `~/.fx/review-records/<UTC day>-<pid>.jsonl`: the exact request body, the reviewer's answer, the send's result and time, and whether it was the first review or the confirming one. fx creates the folder private to the user (0700), and each file is 0600. fx never reads or uploads these files, but they can hold the action's full text and the tool results the reviewer saw. Unset, fx writes nothing.

* A command form that fx runs without review, through `command_effect.plan` or `command_effect.knownReversibleAutoCommand`, must be listed in `parity_review_free_commands` in `src/core/shell_command/command_effect.zig`. The shell parity tests check that sh, dash, bash, and zsh, with and without `extendedglob`, run each one exactly as fx parsed it, and the nightly `shell_parity` fuzz target checks generated commands the same way

Do not bypass the permission system for new tools.

## Zig-Specific Patterns

Use the `zig` skill (`.fx/skills/zig/SKILL.md`) when you write, review, or upgrade Zig code. It covers what Zig 0.17.x removed, deprecated, or changed without a compile error, including the 0.17.0 to 0.17.1 changes, and Zig ownership, error, I/O, concurrency, and testing practice. Where the skill and this file differ, this file takes precedence.

### Memory and Errors

* Allocators are passed explicitly. Never use a global allocator.

* Prefer `ArenaAllocator` for request-scoped work that can be freed in bulk.

* When a function returns allocated memory, document who owns it (caller or callee).

* Return errors rather than panicking. `@panic` is for programmer bugs, not runtime conditions.

* A struct literal never holds a field that allocates with `try` before another field with `try`: when the later one fails, nothing frees the first. Make each allocation a `const` with an `errdefer` before the literal. CI's `python3 -m scripts.check_alloc_literals` fails when a file has more such literals in production code than `scripts/alloc_literal_baseline.json` allows; when you fix one, lower the baseline with `--write`. A copy into an arena does not count when the call's own object, or its first argument up to the first `(` or `,` in it, holds `arena` in any case; for any other arena, such as `const owned = state.arena.allocator();` or one passed in, write `// check_alloc_literals: <reason>` on the literal's line or the line above. Test code is out of its scope, since a test helper leaks only under an allocation-failure test, which finds the leak itself.

### Strings and JSON

* Zig 0.17 removed the `**` operator. Fill arrays with `@splat` and build repeated comptime strings with `text_utils.repeat` from `src/core/shared/text_utils.zig`.

* For compact JSON serialization of strings, optional strings, and `std.json.Value` with default options, use `text_utils.writeJsonCompact` from `src/core/shared/text_utils.zig` instead of `std.json.Stringify.value(value, .{}, writer)`. It shares one encoder for string types instead of generating one per string shape. Use `std.json.Stringify.value` for typed structs or custom options.

* For string-keyed maps, use `collections.StringArrayMap(V)` from `src/core/shared/collections.zig` in place of `std.array_hash_map.String(V)` and `std.StringHashMapUnmanaged(V)`. It shares one string index and value-buffer growth helper across value types instead of generating a hash table per type. Hot 100k-scale, transcript-projection, or per-keystroke paths (such as `file_index.zig`, `capture_store.zig`, and `tool_group_projection.zig`), and code that cannot import it (`src/core/indexer/`, `src/core/compactor/`, `src/core/session_manager/`, and files that import only `std`), keep the standard map.

* To parse JSON into a typed value, use `parseFromSlice` or `parseFromSliceLeaky` from `src/core/shared/json_decode.zig`. They match `std.json`'s, but share one parser across types instead of generating one per type. Parse into `std.json.Value` with `std.json` itself.

* To sort, use `sort` from `src/core/shared/sort_utils.zig` in place of `std.mem.sort`. It takes the same arguments and is also stable, but shares one implementation across element types instead of generating a block sort for each. Code that cannot import it, such as `src/core/indexer/`, `src/core/session_manager/`, and files that import only `std`, keeps `std.mem.sort`.

* For JSON string escaping (writing raw JSON), use the project's `writeJsonStr` helper in `src/acp/jsonrpc.zig` rather than assuming `std.json.encodeJsonString` exists.

* Zig 0.17 uses `std.Io.File.stdin()` / `.stdout()` / `.stderr()`, not `std.io.getStdIn()`.

### I/O ("Juicy Main")

* `main` uses `pub fn main(init: std.process.Init) !void` signature.

* All I/O goes through `std.Io`, passed explicitly or via the project's `src/core/shared/io.zig` helper (`io_mod.getIo()`).

* File operations use `std.Io.Dir` and `std.Io.File`. Most methods require an `io` parameter. Everything left in `std.fs` is deprecated: use `std.Io.Dir.path` for path manipulation and `std.Io.Dir.max_path_bytes` for path buffers.

* Environment variables: use `io_mod.getenv(key)` (returns `?[]const u8`), not `std.process.getEnvVarOwned`.

* Time: use `io_mod.milliTimestamp()`, `io_mod.nanoTimestamp()`, `io_mod.sleep(ns)`.

* File reading: use `io_mod.readFileToEnd(alloc, &file, max_bytes)`.

* Realpath: use `io_mod.realpathAlloc(alloc, path)` or `io_mod.dirRealpathAlloc(alloc, dir, sub_path)`.

* Process spawning: use `std.process.spawn(io, opts)` and `std.process.run(alloc, io, opts)`.

* Mutexes: `std.Io.Mutex`, initialized with `.init`, locked with `.lockUncancelable(io)`.

* Background work runs as a `std.Io` task (`io.concurrent` or `std.Io.Group`) that its owner awaits or cancels, never with `std.Thread.spawn` or `.detach()` (`RULES.md` R3.9). `scripts/check-thread-start-boundary.sh` enforces this in CI, with the sites that predate it listed in its rule until each moves to an owned task.

* HTTP: `std.http.Client` requires `.io = io_mod.getIo()` in its initializer.

* `ArrayList(T)` initializes with `.empty` (not `.{}`).

### Zig 0.17 Standard Library

fx does not use declarations that Zig 0.17 deprecates or removed. They can still compile, so `Build & Test` runs `python3 .fx/skills/zig/scripts/check_deprecated.py src build.zig benchmarks tests`. It fails on a std declaration it can name, such as `std.fmt.bufPrint`, and lists a match that depends on the receiver's type, such as `.getLast()`, only with `--review`. Its rule tables are the only list, and each finding names the replacement, so run it with `--review` on the files you change. fx also has its own rules:

* Decode one UTF-8 sequence with `display_width.decodeUtf8Sequence` from `src/core/shared/display_width.zig`.

* `@hasDecl` only finds `pub` declarations, so a declaration that a duck-typed caller probes for must be `pub`.

* Divide rounding up with `@divCeil`.

### Testing

* Zig unit tests go inside the source file they test, using `test "description" { ... }` blocks.

* Run the narrowest relevant tests while developing. The complete `zig build test` suite runs in ReleaseSafe in **CI** after the feature branch is pushed, and it must pass before the draft PR is marked ready.

* In test blocks, use `std.testing.io` for the `Io` parameter. `io_mod.getIo()` automatically returns `std.testing.io` in test builds.

* A test waits on the event the code emits, never on a sleep (R7.3). CI's `python3 -m scripts.check_test_sleeps` holds the sleeps in Zig test code, in tests and in the helpers that only tests use, to the counts in `scripts/test_sleep_baseline.json`. When you remove a sleep, or move a test file, run it with `--write`.

* A new `std.testing.fuzz` test needs an entry in `tests/fuzz/targets.json` and its saved inputs passed as its corpus, as **Fuzz a parser** in `CONTRIBUTING.md` describes. The nightly Fuzz workflow fuzzes every entry.

* Use `io_mod.dirRealpathAlloc(alloc, dir, sub_path)` to resolve paths within `std.testing.tmpDir()`.

* Back `std.testing.checkAllAllocationFailures`, hand-written `FailingAllocator` sweeps, and allocation-count comparisons with `testing_allocator.no_resize` from `src/core/shared/testing_allocator.zig`. `std.testing.allocator` may grow an allocation in place on one run and not the next, which changes the allocation sequence and makes those tests flaky.

## Testing (TypeScript)

Two test suites live under `tests/`, both using Bun. `tests/AGENTS.md` says where each kind of test belongs, how to wire a new E2E file into CI, and how code comments cite tests and specs.

Set `FX_SOUND=0` when you run either suite locally, for example `cd tests/e2e && FX_SOUND=0 bun test cli.test.ts`. On macOS, sound playback during a test run can overload the machine and crash it. The variable doesn't cover `notifications.test.ts`, which clears it, or the "TUI user-profile output preserves compact scrollback across slash commands" test in `tui-command-permissions.test.ts`, which sends `/sound on`. Leave those to CI. On Linux, fx rings the terminal bell instead of playing a sound, so they run safely there. The full `bun test` run below includes both, and `bun test tui-*.test.ts` includes the `/sound on` test, so on macOS pass test files by name.

### `tests/evals/` — LLM Evals

Eval scenarios that exercise the agent through `fx ask --json`. Require `AI_GATEWAY_API_KEY`.

```bash
cd tests/evals && bun install && bun test           # run all evals
cd tests/evals && bun run eval:matrix               # cross-model matrix run
```

### `tests/e2e/` — End-to-End Tests

Deterministic runtime tests (CLI commands, ACP protocol, TUI via tmux). No API key needed for most.

```bash
cd tests/e2e && bun install && bun test              # run all e2e tests
cd tests/e2e && bun test cli.test.ts                 # just CLI tests
cd tests/e2e && bun test acp.test.ts                 # just ACP tests
cd tests/e2e && bun test tui-*.test.ts               # just TUI tests (requires tmux)
```

TUI tests use tmux to drive the interactive terminal. They require `tmux` to be installed.

## TLA+ Models

Every TLA+ spec, its TLC checker, the Bun drivers that walk real code along a spec, and the session manager's design record live in `tests/tla/`, and nowhere else. `tests/AGENTS.md` describes the layout and how to add a model, and `tests/tla/README.md` lists the commands. Session decision numbers such as `D44` are defined in `tests/tla/session_manager/system-design.md`.

Code comments cite a spec by its repository-relative path and the property it checks, such as `tests/tla/session_manager/Wiring.tla` `ParentOutlivesChildren`, and never cite a file outside the repository. When a change alters behavior that a spec models, update the spec in the same change and run its checker.

## Pull Request Classification

Every pull request must have exactly one `type:` label before it merges, chosen by its primary intent:

* `type: bug`: fixes incorrect behavior

* `type: feature`: adds a new user-facing capability

* `type: improvement`: improves existing user-facing behavior

* `type: docs`: changes documentation only

* `type: maintenance`: changes internal tooling, dependencies, CI, or implementation structure without a user-facing behavior change

* `type: release`: prepares or repairs a release

* `type: security`: fixes or hardens a security boundary

If the authenticated contributor can manage labels on `vercel-labs/fx`, which takes triage access or higher, assign the label when the PR is opened and keep it accurate when the PR changes. For a mixed PR, choose the label that describes the primary reason the PR exists. If that is ambiguous, ask before applying or changing the label. Outside contributors cannot manage labels, so their pull requests do not need one when opened: a maintainer applies it during review. Do not hold an outside contributor's PR in draft for a missing label.

Keep PR titles as clean imperative sentences, such as `Restore feedback report file clipboard`. Do not add bracketed prefixes such as `[bug]`, `[feature]`, or `[improvement]`. Type belongs in the label, not the title.

## CI on Pull Requests

Do not run the complete deterministic test suite locally as the default development loop. Run the focused test for the changed path, build the binary, and exercise that path with `./zig-out/bin/fx`.

After the focused checks pass, create a clean checkpoint commit, push the non-`main` feature branch, and open a draft PR immediately. Linux is the gate for every change because most fx behavior is identical on every platform:

* `.github/workflows/ci.yml` runs on Linux x86_64. It checks formatting, deprecated Zig declarations, the PGSO corpus, the public surface, and the agents, compactor, indexer, recovery, and libfx boundaries, model-checks request recovery, the empty-reply nudge, the malformed tool call feedback, the recovery after a reply cut off at its output limit, and the compaction row's number, runs the ReleaseSafe unit tests, runs the E2E files in twelve weighted shards plus the MCP conformance baseline, and qualifies the SDK packages. The unit tests, the checks and model checks that need no fx binary, which run in four jobs of their own, and the model drivers that walk the built fx all run as parallel jobs, and `Build & Test` requires every one of them. A failed E2E file is retried once. A file that passes only on retry gets a warning annotation; investigate it as a possible race. `Build & Test` fails when any SDK job fails. `scripts/ci_check_inventory.json` lists every command `ci.yml` runs, with its job, its `if` conditions, and the required checks that cover it, and `scripts.tests.test_ci_check_inventory` fails when `ci.yml` differs from it: to drop, move, or skip a check, change the list with `python3 -m scripts.ci_check_inventory write` in the same pull request.
* `.github/workflows/binary-size.yml` builds the Linux release targets on their native runners, reports the size change, and smoke-tests each binary. The macOS targets are measured after the merge, on each push to `main`. See **Binary Size Observability**.
* `.github/workflows/bench.yml` enforces the startup latency budget. See **Benchmarks**.

Linux jobs install Zig through `.github/actions/setup-zig`, which restores the Zig cache that runs on `main` save with `.github/actions/save-zig-cache`. Pull requests never save a Zig cache through these actions, so they cannot push `main`'s entries out of the repository's cache quota. The dev release and libfx publish builds use the same actions. macOS runs only for pull requests, so `.github/workflows/macos-zig-cache.yml` saves main's entries for the macOS unit and build jobs once a day, only when the build files changed, and deletes each job's older entry. Every hour, `.github/workflows/zig-cache-prune.yml` deletes main's Zig cache entries whose build-file hash is not main's current one once no job read them for 6 hours, so pull requests on an older base keep their warm cache for a while (`scripts/delete_stale_caches.py`). The PGSO workflows, through `.github/actions/setup-pgso`, and the stable release's and release dry run's macOS Intel builds install Zig with no cache, so no cache from an earlier run reaches a release binary.

macOS runs only when `scripts/detect-macos-need.sh` finds a change that can behave differently there, such as a change to a Zig file's macOS, BSD, or Linux code (`scripts/zig_platform_code.py` decides from the changed lines), `build.zig`, the macOS signing script, the native SDK addon, or a platform E2E file. If the detector cannot read the change, the `macOS arm64` check fails instead of passing. When the change does not need macOS, the check passes without starting a macOS runner. Every pull request still compiles fx and every unit test binary for `aarch64-macos` and `x86_64-macos` on Linux, without running or linking them (`zig build test-compile`, the `macOS compile` jobs that `Build & Test` requires), so a macOS compile error fails it even then. To request macOS for a same-repository pull request, add the `ci:macos` label or run `gh workflow run macos.yml --ref <branch>`. The label needs triage access, the dispatch needs write access, and `gh workflow run --ref` takes only branches in `vercel-labs/fx`. For a fork pull request, an outside contributor asks in the PR; a maintainer adds `ci:macos`, and then a push or a close and reopen starts the run. Every E2E file that branches on `process.platform` or `platform()` being `darwin` or `linux` must appear in `tests/e2e/macos-platform-tests.json`, and `tests/e2e/ci-shards.test.ts` enforces that.

The pull request macOS run covers only the platform list. `.github/workflows/macos-e2e.yml` runs every root E2E file on macos-15 for `main`'s newest commit three times a day, in the quiet hours for macOS runners, and skips a run when `main` has not changed since the last finished one. It builds fx once on Linux, runs six shards balanced by `tests/e2e/macos-shard-weights.json` with the retry rule of `tests/e2e/ci-run-files.sh`, and on a failure opens or updates the issue "Scheduled macOS E2E failed", naming the commit and the files that failed; the next passing run closes it. Run it on a branch with `gh workflow run macos-e2e.yml --ref <branch>`, which prints the issue text instead.

The durable-session model check takes about 45 minutes of TLC and driver runs, so it runs in the four `SDK durable model check` parts side by side, which `scripts/sdk-model-check.sh` defines, and a pull request runs it only when `scripts/detect-ci-need.sh` finds a change to code libfx owns: `sdk/`, `tests/tla/sdk/`, `scripts/sdk-model-check.sh`, the drivers in `tests/tla/drivers/*.mjs` and `tests/tla/drivers/sdk/`, the shared driver code in `tests/tla/drivers/lib/`, the shared TLC code in `tests/tla/lib/`, the Node-API and WebAssembly core entry points, `src/acp/`, `src/core/hosts/`, `src/core/session_manager/`, `build.zig`, `build.zig.zon`, `.github/workflows/ci.yml`, `scripts/detect-ci-need.sh`, `scripts/ci-diff-base.sh`, `scripts/clean-git.sh`, `scripts/download-tla2tools.sh`, or `scripts/download-verified.sh`. Every push to `main` runs it, which catches a durable-session regression in shared code such as the agent loop after it merges. To run it for any other change, run `gh workflow run ci.yml --ref <branch>`. If the detector cannot read the change, `Build & Test` fails instead of passing.

The `TLA+ MCP engine models and driver`, `TLA+ MCP host SignIn model`, `TLA+ MCP host other models` and `TLA+ MCP host drivers` jobs run in parallel and take 7 to 28 minutes, so a pull request runs their model checks and drivers only when the same detector finds a change to `src/mcp/`, `src/core/mcp_host/`, `src/core/mcp/`, `src/core/tool_bridge/`, `src/core/shared/net_connect.zig`, the models in `tests/tla/mcp/` and `tests/tla/mcp_host/`, their drivers in `tests/tla/drivers/mcp/`, `tests/tla/drivers/mcp_host/`, and `tests/tla/drivers/lib/`, the shared TLC code in `tests/tla/lib/`, the `tests/e2e/fixtures/mcp-*` servers, the helpers those drivers load (`tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, `tests/evals/eval-helpers.ts`, `tests/e2e/render-lab/tape.ts`, `tests/e2e/mcp-rules-paths.ts` and the `tests/e2e/fx-spawn.ts` it imports, and `tests/e2e/conditional-guidance-oracle.ts`), `build.zig`, `build.zig.zon`, `.github/workflows/ci.yml`, `scripts/detect-ci-need.sh`, `scripts/ci-diff-base.sh`, `scripts/clean-git.sh`, `scripts/download-tla2tools.sh`, or `scripts/download-verified.sh`. Every push to `main` runs them, and the same `gh workflow run ci.yml --ref <branch>` runs them for any other change.

Those MCP jobs also run for `src/core/app/app_mcp_runtime.zig` and `src/builtins/mcp.zig`, which the host models check (`HostSwap.tla`, `HostLifecycle.tla`, `SignIn.tla`, `ConfigEdit.tla`) and the host drivers run, and for `src/core/hosts/native_keychain.zig`, whose keychain timeout `StoreLockBudget.tla` checks. `tests/e2e/fixtures/mcp-modern-http.ts` also starts the three subagent jobs, because the accepted-input driver in the `TLA+ subagent and session-write drivers` job loads it. A file that only calls into the host, such as `src/main.zig` or `src/core/tooling/tool_runtime.zig`, is checked by the run on `main`. `src/acp/sessions.zig` (`appendMcpConfigs`) is also modeled by `ConfigEdit.tla`, but a change to it starts only the libfx and ACP jobs, not these MCP jobs, so when you change `appendMcpConfigs`, run `tests/tla/mcp_host/check.sh --model ConfigEdit` and `bun test ./tests/tla/drivers/mcp_host/config-edit.test.ts` by hand.

The `TLA+ transcript window model` job takes about 4 minutes, so a pull request runs it only when the same detector finds a change to `src/ui/transcript/transcript_window*`, the model in `tests/tla/transcript_window/`, its drivers in `tests/tla/drivers/transcript_window/`, the driver code they share (`tests/tla/drivers/lib/` and `tests/tla/drivers/graph.mjs`), the helpers those drivers load (`tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, `tests/e2e/saved-sessions.ts`, and `tests/evals/eval-helpers.ts`), `build.zig`, `build.zig.zon`, `.github/workflows/ci.yml`, `scripts/detect-ci-need.sh`, `scripts/ci-diff-base.sh`, `scripts/clean-git.sh`, `scripts/download-tla2tools.sh`, or `scripts/download-verified.sh`. It runs `tests/tla/transcript_window/check.sh --ci`, which leaves out the planted bugs and the run of a built fx along the model; run `tests/tla/transcript_window/check.sh` without `--ci` before you change the window.

The `TLA+ subagent deep models`, `TLA+ subagent, turn cancel, and session models`, and `TLA+ subagent and session-write drivers` jobs run in parallel and take 10 to 14 minutes, so a pull request runs them only when the same detector finds a change to `src/core/subagent/`, `src/core/session/`, `src/core/agent/worker_runtime.zig`, `src/core/agent/runtime/parallel_execution.zig`, `src/core/app/app_session_runtime.zig`, `src/core/app/input_submit_runtime.zig`, `src/core/session_manager/log.zig`, `src/core/session_manager/storage.zig`, the models in `tests/tla/subagent/`, `tests/tla/turn_cancel/`, and `tests/tla/submit_gate/` and the session-write, live sessions, and accepted-input models in `tests/tla/session/`, their drivers in `tests/tla/drivers/subagent/`, `tests/tla/drivers/turn_cancel/`, `tests/tla/drivers/session/write.test.ts`, `tests/tla/drivers/session/live.test.ts`, and `tests/tla/drivers/session/accepted-input.test.ts`, the shared code in `tests/tla/lib/` and `tests/tla/drivers/lib/`, the helpers those drivers load (`tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, `tests/evals/eval-helpers.ts`, `tests/e2e/saved-sessions.ts`, `tests/e2e/fixtures/mcp-modern-http.ts`, `tests/e2e/fixtures/shared-helpers.ts`, `tests/e2e/preloaded-libraries.ts`, and `tests/e2e/fixtures/session-write-fault.c`), `build.zig`, `build.zig.zon`, `.github/workflows/ci.yml`, `scripts/detect-ci-need.sh`, `scripts/ci-diff-base.sh`, `scripts/clean-git.sh`, `scripts/download-tla2tools.sh`, or `scripts/download-verified.sh`. They check the models' design configs, the deep subagent ones (`steer-queue-deep`, `stop-message-deep`, `quiet-relay-deep`, and `question-route-deep`) in a job of their own, and drive a built fx along them, and leave out the planted bugs and fx's old defects; run `tests/tla/subagent/check.sh`, `tests/tla/turn_cancel/check.sh`, `tests/tla/session/check.sh`, and `tests/tla/submit_gate/check.sh` with no arguments before you change that code.

The `TLA+ shell quiet notice model` job takes a few minutes, so a pull request runs it only when the same detector finds a change to `src/core/execution/quiet_notice.zig`, `src/core/execution/managed_execution.zig`, `src/tools/shell/`, the model in `tests/tla/managed_execution/`, its drivers in `tests/tla/drivers/managed_execution/`, the shared code in `tests/tla/lib/`, `tests/tla/drivers/lib/`, and `tests/tla/drivers/graph.mjs`, the helpers those drivers load (`tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, and `tests/evals/eval-helpers.ts`), `build.zig`, `build.zig.zon`, `.github/workflows/ci.yml`, `scripts/detect-ci-need.sh`, `scripts/ci-diff-base.sh`, `scripts/clean-git.sh`, `scripts/download-tla2tools.sh`, or `scripts/download-verified.sh`. It checks the model's design configs, runs `walk.ts` on `quiet_notice.zig` through `lab.zig`, and runs `binary.ts` against the built fx, and leaves out the planted bugs, `--self-check` mutants, and stress driver; run `tests/tla/managed_execution/check.sh` with no arguments, `bun tests/tla/drivers/managed_execution/walk.ts --self-check`, `bun tests/tla/drivers/managed_execution/binary.ts --self-check`, and `bun tests/tla/drivers/managed_execution/stress.ts` before you change that code.

The `TLA+ ACP models and drivers` job takes about 5 minutes, so a pull request runs it only when the same detector finds a change to `src/acp/`, the models in `tests/tla/acp/`, their drivers in `tests/tla/drivers/acp/`, the code they share (`tests/tla/drivers/lib/` and `tests/tla/lib/`), the helpers they load (the fake Gateway in `tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, `tests/evals/eval-helpers.ts`, and the saved-session helpers in `tests/e2e/saved-sessions.ts`), `build.zig`, `build.zig.zon`, `.github/workflows/ci.yml`, `scripts/detect-ci-need.sh`, `scripts/ci-diff-base.sh`, `scripts/clean-git.sh`, `scripts/download-tla2tools.sh`, or `scripts/download-verified.sh`. It runs `tests/tla/acp/check.sh --ci`, which checks every ACP config and runs every driver in `tests/tla/drivers/acp/` against the built fx; run each driver's `check-spec.ts`, the planted bugs, by hand when you change its model.

The Session compatibility check, `.github/workflows/session-compat.yml`, downloads the last stable release's Linux x86_64 binary and runs `tests/e2e/session-compat/run.sh`: every session this build writes in its scenarios, such as a long turn with a compaction inside it, a turn killed mid-way, a fork, and a subagent, must open and resume in that release, and every session the release writes must open and resume in this build (R3.5). Every push to `main` runs it, and a pull request or merge queue run runs it only when `scripts/detect-session-compat-need.sh` finds a change to `src/core/session/`, `src/core/session_manager/`, `src/core/compactor/`, the corpus or the helpers it loads, the build files, or the check itself. Its `Session compatibility` job always reports, so it can be a required check. Run it locally with `tests/e2e/session-compat/run.sh` after `zig build`.

The `fx mcp call` model check, `.github/workflows/tla-mcp-call.yml`, runs `tests/tla/mcp_call/check.sh`: TLC on the bridge model, the core's tests, both drivers against the real core, and every planted bug. Every push to `main` runs it. A pull request runs it only with the `ci:tla-mcp-call` label, and `gh workflow run tla-mcp-call.yml --ref <branch>` runs it on any branch. Like `ci:macos`, the label needs triage access.

The custom model connection model check, `.github/workflows/tla-configured-provider.yml`, runs `tests/tla/configured_provider/check.sh` and `bun tests/tla/drivers/configured_provider/driver.ts --self-check`: TLC on every config and planted mutation, the built fx against local fake servers along the models, and the deadline module through its lab. It runs only on request, never on a push: on a pull request with the `ci:tla-configured-provider` label, or with `gh workflow run tla-configured-provider.yml --ref <branch>`. Run it when you change `src/core/config/configured_provider.zig` or the custom connection adapters in `src/gateway/`.

The mod store model check, `.github/workflows/tla-mods.yml`, runs `tests/tla/mods/check.sh` and `bun tests/tla/drivers/mods/driver.ts --self-check`: TLC on every config and planted mutation of `ModStore.tla`, `ModUse.tla`, and `ModServe.tla`, then `mods-walk` (`lab_store.zig`), `use-walk` (`lab_use.zig`), and `serve-walk` (`lab_serve.zig` against `src/core/mcp_host/runtime.zig`, `src/mcp/engine.zig`, and `drivers/mods/fixtures/mod-stdio-server.ts`) along each model's state graph, with a real `kill -9` for each crash, and the planted bugs each walk must catch (including `release_on_reload` and `release_on_first_exit` in `runtime.zig`). Every push to `main` runs it. A pull request runs it only with the `ci:tla-mods` label, and `gh workflow run tla-mods.yml --ref <branch>` runs it on any branch. Like `ci:macos`, the label needs triage access. Run it when you change `src/core/mods/store.zig`, `src/core/mods/pins.zig`, `src/core/mcp_host/runtime.zig`, or the models in `tests/tla/mods/`. The labs build `store.zig` standalone, so `store.zig`, `pins.zig`, and `manifest.zig` import only `std`, `builtin`, and each other, and `scripts/check-mods-store-boundary.sh` enforces this on every pull request.

The macOS arm64 PGSO workflow does not run on pull requests. The release dry run runs it every night on `main`, and the stable release always runs it. To qualify a change, such as one to the PGSO pipeline in `scripts/pgso/`, run `gh workflow run pgso-macos-arm64.yml --ref <branch>`.

The Linux arm64 PGSO workflow, `.github/workflows/pgso-linux-arm64.yml`, builds and qualifies a Linux candidate on GitHub-hosted arm64 runners with the same sharded jobs as the macOS workflow. Like the macOS workflow, the release dry run runs it every night on `main`, and it does not run on pull requests; and `gh workflow run pgso-linux-arm64.yml --ref <branch>` runs it on a branch. The stable release always runs it and ships its candidate as the Linux arm64 binary. `.github/workflows/pgso-linux-x86_64.yml` does the same on a GitHub-hosted x86_64 runner, in the same nightly run, and the stable release ships its candidate as the Linux x86_64 binary.

The release dry run, `.github/workflows/release-dry-run.yml`, runs every night at 02:07 UTC on `main`'s newest commit whose CI push run passed, or on `main`'s head when no recent commit did, and on request with `gh workflow run release-dry-run.yml --ref <branch>`, which builds the branch. It runs the three PGSO workflows, Release's Linux packaging checks, the macOS arm64 release eligibility check, and an unsigned macOS Intel build, which builds on Linux as Release's does and runs on an Intel Mac. It never publishes, names no environment, so no approval holds it, and has its own concurrency group, so it never waits in or holds Release's queue. It does share GitHub's macOS runners with a release that runs in the same hours. It does not sign or notarize, since signing needs the `apple-signing` approval; the validate-only release covers that. On `main`, a run with a job that failed or did not finish in time opens or updates the issue "Nightly release dry run failed", naming the commit it built, and the next passing run closes it.

The stale-profile PGSO check, `.github/workflows/pgso-stale-linux-arm64.yml`, builds a Linux arm64 PGSO candidate from main's newest commit every two hours, and from a pull request that changes `scripts/pgso/`, a script it imports (`scripts/child_process.py`, `scripts/clean_git.py`, `scripts/release_dry_run.py`, `scripts/zig_imports.py`, or `scripts/zig_verbose.py`) or the package file `scripts/__init__.py`, the smoke test it runs on the candidate (`scripts/smoke-binary.sh`), or `build.zig`, with the profile of the last release dry run whose Linux arm64 qualification passed. It finds a broken PGSO pipeline before the night does, and never qualifies a release. A scheduled failure opens or updates the issue "Stale-profile PGSO check failed". `.github/workflows/pgso-stale-macos-arm64.yml` runs the same check for macOS arm64 in one macos-15 job every six hours on main's newest commit, never on a pull request, and a scheduled failure opens or updates "Stale-profile PGSO check failed on macOS arm64". `scripts/pgso/README.md` says what they check.

`.github/workflows/pgso-bisect.yml` finds the first main commit that breaks the PGSO pipeline, such as the one behind a failed nightly qualification. Run it on request with `gh workflow run pgso-bisect.yml -f good_sha=<commit> -f bad_sha=<commit>`: it builds each probed commit's candidate with the stale-profile path, in rounds of parallel jobs that `scripts/pgso/nightly_bisect.py` plans, and reports the first bad commit and the pull request that merged it. `scripts/pgso/README.md` describes its modes.

Live model evals and the live ACP suite need credentials and are not deterministic, so they run only on request. Run the live ACP suite with `gh workflow run ci.yml --ref <branch> -f acp_live=true`.

A CI result is valid only when it belongs to the exact current commit and `Build & Test`, `E2E (deterministic)`, `Shellcheck`, `Startup Latency`, and `macOS arm64` all succeed. `ci.yml`, `bench.yml`, and `macos.yml`, which report those five checks, also run on the merge queue's `merge_group` event and decide what to run from the queue commit's diff against the queue's base (`scripts/ci-diff-base.sh`), not against its first parent, because a queue commit can sit on other queued pull requests; `scripts/tests/test_merge_group.py` checks that each required check keeps that trigger. Do not mark the draft PR ready or request review from a stale, partial, queued, cancelled, skipped, or failed run. If CI fails, make the smallest repair, rerun the focused local proof, push the new commit to the same draft PR, and wait for CI on the new exact commit. After CI passes, run the final ship gate and mark the PR ready only when it reports `SHIP` for that exact commit.

## Reproducing Render Bugs

fx's rendering is inline by default and deliberately emits a small ANSI subset. Two owner classes are the narrow exceptions, and each takes the alternate buffer exclusively through `AlternateScreenOwner` in `src/ui/shell_runtime.zig`: interactive file-approval review and the full-transcript screen. Only one class may own the buffer at a time, and each must leave it and restore the main grid, composer, cursor, paste, mouse, focus, and keyboard modes when it closes. Transcript rendering, catalog menus, question prompts, command-output expansion, and subagent delegation remain inline. Three tools exist for reproducing and regression-proofing render bugs:

### tmux (live TTY repros)

Best for resize and SIGWINCH interactions. The helper in `tests/e2e/tmux-helpers.ts` exposes `resizeWindow(cols, rows)`, `capturePaneGrid()`, and `capturePaneEscapes()`. See `tests/e2e/tui-resize.test.ts` for the canonical resize matrix.

```bash
cd tests/e2e && bun test tui-resize.test.ts
```

### Debug terminal recording and replay

Set `FX_DEBUG_RECORD=1` to create an automatic private tape under
`~/.fx/recordings/`. Set `FX_DEBUG_RECORD_SILENT_BANNER=1` as well when the
developer-only recording notice must stay out of the inline transcript during
a screen share. The notice remains available in the Ctrl+O full transcript.
Use `FX_RECORD=<path>` when a test or investigation needs an exact destination.
Recording dumps every byte fx writes and every resize into a framed binary tape.
Replay the tape through the built-in virtual terminal:

```bash
FX_DEBUG_RECORD=1 ./zig-out/bin/fx
FX_RECORD=/tmp/bug.fxtape ./zig-out/bin/fx
./zig-out/bin/fx replay /tmp/bug.fxtape
./zig-out/bin/fx replay /tmp/bug.fxtape --frames
./zig-out/bin/fx replay /tmp/bug.fxtape --json
./zig-out/bin/fx replay /tmp/bug.fxtape --golden out.txt
./zig-out/bin/fx replay /tmp/bug.fxtape --cells
```

`--cells` prints the final screen as JSON: each row's text, the runs of cells that carry a style or a link, the cursor, and the terminal modes.

The tape is deterministic — any reviewer can replay it without a TTY, and a golden file can be checked in as a regression test.

### Shared terminal engine (sub-second unit tests)

`src/core/terminal/engine.zig` is the shared bounded text-terminal engine for hosted terminal sessions, recovery, replay, and deterministic rendering tests. `src/ui/resize_tests.zig` drives `TranscriptRuntime` against it in process so resize behavior can be exercised with no fd or timing dependence.

```bash
zig build test                      # runs every VT and resize test
```

When a tmux or tape-based scenario exposes a bug, reproduce it as a Zig unit test in `resize_tests.zig` (or a new sibling) before fixing. The test lands the fix as a regression.

## Benchmarks

Startup latency benchmarks live in `benchmarks/` and run in CI via `.github/workflows/bench.yml`.

```bash
./benchmarks/startup.sh            # full run (100 iterations, builds ReleaseSafe, needs hyperfine)
./benchmarks/startup.sh --quick    # quick run (20 iterations)
```

The `Startup Latency` job builds a ReleaseSafe binary, measures five CLI paths with hyperfine, and enforces per-command latency budgets. The same job runs `tests/e2e/tui-performance.test.ts` as the interactive terminal performance gate. A PR that exceeds either fails the check.

The `Shell command overhead` job runs on every push to `main`, but on a pull request only when the change touches the shell tool, the command runner, `src/core/tooling/`, the `fx mcp call` bridge, the benchmark, or the build.

The long-turn memory, agent capacity, and libfx runtime benchmarks run only on request. Start them with `gh workflow run bench.yml --ref <branch> -f long_turn_memory=true`, `-f agent_capacity=true`, or `-f libfx_runtime=true`.

The startup benchmark uses `FX_BENCH=1`, an environment variable that runs through arg parsing and CLI dispatch, then exits before TTY initialization. This lives in `src/core/app/app_entry_runtime.zig`.

To measure the interactive launch up to the first frame, use `benchmarks/first_frame.py`. It drives fx on a pseudo-terminal and interleaves several `--binary` arguments for before-and-after comparisons.

The budget is 2ms of raw wall-clock time for every command on the Linux CI runner, which is the authoritative product budget. Local macOS runs report raw means only, because process and dynamic-loader overhead there can exceed 2ms independently of fx. The process baseline is diagnostic only and is never subtracted.

When adding features, consider their impact on startup latency. The `fx help` path is the baseline cold-start benchmark.

## Binary Size Observability

Every pull request runs `.github/workflows/binary-size.yml`, which builds the
Linux x86_64 and Linux arm64 targets and their base commit on native runners,
reports the size change, and smoke-tests the pull request binary with
`scripts/smoke-binary.sh`. Pull requests do not measure the macOS targets,
because the required macOS arm64 check waits for the same few macOS runners.
Each push to `main` measures all four release targets against the `main`
commit before it, smoke-tests them, and caches that commit's binaries, so a
pull request based on it restores its base binary instead of building it.
The macOS binaries build on Linux, which gives the same bytes as a build on
macOS, and a macOS runner of each architecture measures and smoke-tests them.
Pull requests never save that cache. After the saves, the push run deletes
main's entries of that cache that no job read for 12 hours
(`scripts/delete_stale_caches.py`); a pull request whose base entry is gone
builds its base instead. When the base commit does not build, such
as on a broken `main`, the check warns and reports no delta instead of failing.

Each platform check compares the ReleaseSafe binary against its base commit and
the checked-in ceilings in `scripts/binary-size-ceilings.json`. Per-PR growth
warns at `+16 KiB` (`16,384` bytes) and records a budget failure at `+32 KiB`
(`32,768` bytes) unless the pull request carries the `ci:size-growth` label,
which the job reads when it runs, so a re-run sees a label added after a
failure; total size warns when remaining headroom drops below `64 KiB`
(`0.062500 MiB`) and fails over the ceiling, and a ceiling edit must land in a
pull request of its own. Enforcement starts in warn-only mode behind
`ENFORCE_BUDGET = False` in `scripts/binary_size.py`. On a Linux growth warning
or ceiling breach, the workflow retains both binaries and appends symbol-level
attribution (top 10 growing namespaces and top 15 growing functions) to the
step summary: `scripts/binary_size_attribution.py` builds the base and the head
once each with `-Dstrip=false`, each with the Zig its commit pins. The full
macOS arm64, Linux arm64, and Linux x86_64 PGSO release qualifications remain
authoritative for the production ceilings (8.750 MiB for macOS arm64, 9.000 MiB
for Linux arm64, and 11.500 MiB for Linux x86_64) and performance gates.

On a pull request, Binary Size also estimates each PGSO target's size, as an
early and informational warning (`scripts/pgso_size_estimate.py`). The newest
passed release dry run on `main` records, for each target, its PGSO candidate's
size and the ReleaseSafe control it came from, which is the same build Binary
Size measures. Their ratio, times the pull request's ReleaseSafe size, gives the
estimate; macOS arm64 takes its ratio against the Linux arm64 control, since
pull requests build no macOS binary. When an estimate leaves less than PGSO's
preferred headroom under the ceiling, the step adds a warning annotation. It
adds a summary line for every target and never fails the check.

## Documentation

When adding or changing user-facing behavior, update the documentation this repository owns in the same change:

1. `--help` output via command specs in `src/builtins/commands.zig`
2. `sdk/README.md` if libfx's supported public behavior or setup changes, as `sdk/AGENTS.md` describes
3. `CONTRIBUTING.md` if build steps, development setup, or collaboration rules change

The user manual at fx.sh/docs is built from a private repository. When a change makes a page wrong or incomplete, updating the manual is part of the change:

* If you are a member of the `vercel-labs` organization on GitHub, you can fetch the private repository behind fx.sh. When you can push to it, update the page there in a companion pull request and link it from this one. A page's source is `apps/marketing/app/(site)/(docs)/docs/<path>/page.mdx`, where `<path>` is the part of its URL after `fx.sh/docs/`.

* If you can't push to that repository, add a `## Docs` section to the PR description with the exact change each affected page needs, as `CONTRIBUTING.md` describes, so a maintainer can make it.

Do not move feature descriptions, option lists, or usage examples into `README.md` in place of the manual.

`README.md` is a short introduction that links to fx.sh/docs. Change it only when one of its statements becomes false, such as a command, flag, path, or link it names, or when a change adds a capability as broad as the ones in its feature list. A single new option, command, or environment variable belongs in `--help` and the manual, not in `README.md`.

Do not document intended behavior as if it already exists.

## Releasing

Releases are prepared by hand in a release PR. The maintainer controls the changelog voice and format.

### Preparing a release

To prepare a release:

1. Run the validate-only release on current `main`, the code the release PR will build on: `gh workflow run release.yml --ref main -f validate_only=true`. It takes about as long as a release build and publishes nothing. A failure means a PGSO training, behavior, size, or performance gate failed on code that would ship. Fix it on `main` and run it again, and continue only when it passes.
2. Create a branch (e.g. `prepare-v0.3.0`)
3. Bump `pub const version` in `src/version.zig`
4. Write the changelog entry in `CHANGELOG.md` at the top, under a new `## <version>` heading, wrapped in `<!-- release:start -->` and `<!-- release:end -->` markers. Remove the markers from the previous release entry so only the new release has them.
5. Open a PR and merge to `main`

When the PR merges, CI compares the version tag to what exists in git. If the tag is missing, it builds all platform binaries, creates the git tag, and publishes a GitHub Release with the binaries attached. Only the push that changes the version starts a release. To retry a failed release after a fix, run the Release workflow on `main` by hand with `validate_only` off. The release body is extracted from the content between the `<!-- release:start -->` and `<!-- release:end -->` markers in `CHANGELOG.md`.

### Writing the changelog

The changelog is public product copy. Describe observable user behavior, not the engineering process behind it. Use the diff, commits, and merged pull requests as research evidence only.

Public changelog entries must:

* Spell the product name `fx`. Preserve different casing only when it is part of an exact code identifier such as `FX_MODEL`.
* Open with a short bold summary of the release.
* Use only relevant sections from `### Breaking Changes`, `### New Features`, `### Improvements`, `### Bug Fixes`, and `### Security`. Omit empty sections.
* Write each bullet as one or two plain sentences on a single line. Lead with the concrete change, then say what happens now. Do not add a bold `**Label:**` prefix.
* Omit pull request numbers, issue numbers, commit hashes, contributor names, and author attribution.
* Omit internal details such as repository moves, website or marketing work, CDN layout, CI workflows, test fixtures, branch history, and implementation-only refactors. Translate relevant work into its public user outcome or leave it out.
* Avoid forcing every merged change into the notes. A change without a public user outcome does not need a bullet.

Only the current release should have markers; remove `<!-- release:start -->` and `<!-- release:end -->` from any previous entry:

```markdown
## 0.3.0

<!-- release:start -->

**`fx sessions` can now list saved sessions from every workspace.**

### New Features

- `fx sessions --all` lists saved sessions across every workspace in the profile.
<!-- release:end -->

## 0.2.5

**The active conversation now stays in view.**

### Improvements

- The active conversation stays visible in terminal scrollback.
```

Do not add a `### Contributors` section or tracker references.

Do not create version tags manually. Do not change `build.zig.zon` version (it is a placeholder).

## Repository and License

The canonical repository is `vercel-labs/fx` on GitHub. All URLs, links, and references to the repo must use `vercel-labs/fx` (not `vercel/fx`, `user/fx`, or any other org/owner). Licensed under Apache-2.0.

## What Not To Do

* Do not add hidden product state that only exists in the live shell

* Do not add a second execution path for the same feature without a clear reason

* Do not commit generated state from `.fx/`, `.zig-cache/`, or `zig-out/`

* Do not add dependencies outside the Zig standard library without discussion
