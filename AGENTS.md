# AGENTS.md

Instructions for AI coding agents working with this codebase.

## Rules

Read `RULES.md` before any change, and cite its IDs. It wins over this file. Do not edit it unless @fazxes asks.

Build and think from first principles. See R6.6.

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

* `src/core/` owns contracts, runtimes, config, and sessions. The MCP core, skills, permissions, and fx's own hook kinds live under `src/libfx/`, as the rules below say.

* `src/core/shared/` is the named module `shared`: the small helpers that the engine, the host and the screen all use, with no engine rule and no import outside the folder. Its root, `shared.zig`, names each file, so code outside the folder imports one as `@import("shared").<name>`, and the files inside import each other by path. `python3 -m scripts.shared_module_imports` rewrites a path import into that form. `build.zig` gives each artifact one instance (`addShared`), and the module's tests run in `zig build test-shared`, which `zig build test` includes.

* `src/libfx/compactor/` owns context compaction. Outside code imports only its front door, `compactor.zig`, and the compactor imports only shared basics and model configuration; its caller hands in the model caller, the record store, and the session's projection of saved turns into chat messages. `scripts/check-compactor-boundary.sh` enforces this in CI.

* `src/libfx/skills/` owns skills: the catalog and its search, the skill file contract, loading, invocation, and the skill commands. Outside code imports only its front door, `skills.zig`, and the import rules driver rejects an import past it (`FrontDoorOnly` in `tests/tla/import_rules/ImportRules.tla`).

* `src/core/indexer/` is the native workspace indexer. It reads git's ignore rules, repository layout, and git config as data and never starts a process, so a repository's configuration cannot make it run a program. Outside code imports only its front door, `indexer.zig`, and the indexer imports only the standard library, its own files, `io.zig`, and `debug_trace.zig`. `@`-completion, `glob_files`, and `grep_files` list files only through it and never start a process. `scripts/check-indexer-boundary.sh` enforces this in CI.

* `src/libfx/recovery/` decides how one model request recovers: when to retry, how long to wait, when to try another way, what the status line says, and what to save so the request survives a closed window or a crash. fx reports events to `step` and carries out the plan it returns. The module performs no I/O, reads no clock, and never allocates. Outside code imports only its front door, `recovery.zig`, and the module imports only the standard library. `tests/tla/recovery/Recovery.tla` models it, and `scripts/check-recovery-boundary.sh` enforces the boundary in CI.

* `src/libfx/quiesce/` decides when a running turn stops for its host: only at the save right before a model request, after the prompt's first request, and never in a compaction or a paused retry. The libfx journal asks it at its host's deadline, and the agent loop asks it when the TUI restarts for an upgrade (Ctrl+G). Like `src/libfx/recovery/`, it performs no I/O, reads no clock, never allocates, and imports only the standard library. `tests/tla/recovery/Resume.tla` models the restart.

* `src/libfx/continuation/` decides how a turn that fx stopped goes on: how each tool call it left running is answered (its recorded result, or a note that it may have partly run) and whether the model reads the notice that the session was interrupted, once per turn. The CLI's session replay and resume and the libfx journal all call it. Like `src/libfx/recovery/`, it performs no I/O, reads no clock, never allocates, and imports only the standard library. `scripts/check-continuation-boundary.sh` enforces the boundary in CI.

* `src/libfx/agent/` is the agent loop: the turn, its worker, its runtime steps and its stream provider. Outside code imports only its front door, `agent.zig`, and the import rules driver rejects an import past it (`FrontDoorOnly`). The screen files that the engine still reaches live in `src/host/agent/` until L18g moves them to the front end. The question prompt and the wait card, which only the terminal app reads, live in `src/ui/agent/`.

* `src/libfx/session/` is the session: its store, log, replay, catalog and SessionRuntime. Outside code imports only its front door, `session.zig`, and the import rules driver rejects an import past it (`FrontDoorOnly`). The prompt history's store and host adapter live in `src/host/session/`, and the usage menu in `src/ui/session/`.

* `src/core/agents/` owns `Agent`, one conversation's own state: its session, worker, stream, submission, title, totals, attachments, diffs, and undo stack. `App.main_agent` holds the main conversation's. The prompts the person answers for an agent (its approval, question and wait card) are screen state: the app holds them in `src/core/app/agent_prompts.zig`'s `AgentPrompts`, beside each agent, and `agent_prompts.of` finds them. Outside code imports only its front door, `agents.zig`, and the folder never imports `src/ui/`, the terminal runtime, or `main.zig`, nor a file that imports `src/ui/` or `main.zig` itself, because the app that shows an agent owns the screen. Generic helpers probe these fields with `agents.hasAgentField`, not `@hasField`, and test apps nest them under `main_agent` the same way. `scripts/check-agents-boundary.sh` enforces the imports in CI.

* `src/core/shortcuts/` owns personal keyboard shortcuts: the chord grammar and its reserved keys (`chord.zig`), the profile's `shortcuts` map (`shortcut_map.zig`), and the preset check (`check.zig`). Outside code imports only its front door, `shortcuts.zig`, and the folder imports only the standard library, shared basics, and model configuration. The profile file reader stays in `src/core/config/profile_shortcuts.zig`, and the app glue stays in `src/core/app/personal_shortcut_runtime.zig`. Both stay outside because the settings store imports the front door, and the glue reaches the session and app runtimes, which would close a cycle. `app_input_runtime.zig`, `app_worker_runtime.zig`, and `main.zig` import that glue directly.

* `src/core/shell_command/safe_git.zig` runs git for the `fx pr` and `fx issue` snapshot and for the agent's direct read-only `git status`, `git diff`, and `git log` when the command does not use the user's own shell environment. It turns off every program a repository's own config can name and refuses to run when git would use a different repository than the one fx read. In `auto` mode a git command it refuses is returned to the agent without running. Commands that run in a shell use git with the repository's full config: git in the shell tool's default `user` environment, and the routine commands `auto` mode runs without review, such as `git status` with other flags, `git fetch`, or `npm test`.

* `src/mcp/` is the MCP engine. Its files import only `std`, each other, and the engine's core and client protocol in `src/libfx/mcp/core/` and `src/libfx/mcp/protocol/`, and the host passes in `std.Io` and every other service through `src/mcp/host.zig`. fx connects to it through `src/core/mcp_host/`. `src/libfx/mcp/` holds the MCP types, config parsing, schema checks, search, and tool naming that the host, the tools, ACP, and the UI share. Outside code reaches `src/libfx/mcp/` only through its front door, `mcp.zig`, and the engine's core and client protocol only through `core/core.zig` and `protocol/protocol.zig`; the import rules driver rejects an import past them (`FrontDoorOnly` in `tests/tla/import_rules/ImportRules.tla`).

* `src/hooks/` is the hooks engine. It parses hook files, matches hooks to fx events, runs them through its host, and merges their answers into one outcome. Its files import only `std` and each other, the host passes in every service through `src/hooks/host.zig`, and it is the named module `hooks`, whose root is its front door, `hooks.zig`: outside code imports it as `@import("hooks")`, and its tests run in `zig build test-hooks`, which `zig build test` includes. `scripts/check-hooks-boundary.sh` enforces this in CI. `src/libfx/hooks/` holds fx's own hook kinds and their runtime, and outside code reaches it only through its front door, `hooks.zig`, which the import rules driver enforces (`FrontDoorOnly`).

* `src/libfx/session_manager/` is the session store's format: it reads and writes session logs, the index and blobs, and reaches storage only through its storage socket, `storage_socket.zig`, which the host fills. `src/core/session_storage/`, the named module `session_storage`, fills it with the file system for fx, the Node addon and fx-core.wasm; the session manager imports it only in its own test builds. `tests/tla/session_manager/StorageSocket.tla` states the socket's rules, and `scripts/check-session-format-boundary.sh` enforces the boundary in CI.

* `src/libfx/host/` holds the host socket's types: what a host can do (`Capabilities`), the services it hands in (URL opening, the terminal title, the secret store, the clipboard, binary payloads) and the target facts its capabilities come from. Outside code imports only its front door, `host.zig`; hosts use `lib.host`, and the import rules driver rejects an import past it (`FrontDoorOnly`). Host code that does I/O stays in `src/core/hosts/`.

* `src/libfx/workspace/` holds the workspace socket's types: the folders a session may act in (`AccessScope`) and the context contract a host fills to give the engine its project context and instruction files. Outside code imports only its front door, `workspace.zig`; hosts use `lib.workspace`, and the import rules driver rejects an import past it (`FrontDoorOnly`). Host code that reads the workspace stays in `src/core/workspace/`.

* `src/libfx/profiles/` holds the engine's half of agent profiles: a profile's type, its rules (a repository's or a mod's profile never sets the permission mode), its parse, and the block a subagent saves of what its profile set (`started_with.zig`). Outside code imports only its front door, `profiles.zig`; hosts use `lib.profiles`, and the import rules driver rejects an import past it (`FrontDoorOnly`). The host finds a profile by name and reads its files in `src/host/profiles/profile_loader.zig`.

* `src/libfx/model/` holds the model tables: the providers and models fx knows, what each model can do, its context limits, how images reach it (`image_route.zig`), custom model connections (`configured_provider.zig`), the agent's step budget and where each built-in tool is offered. They read no file, no environment and no terminal. Outside code imports only its front door, `model.zig`, which `lib.zig` names `lib.model`, and the import rules driver rejects an import past it (`FrontDoorOnly`).

* `src/libfx/images/` holds the engine's image data (`image_data.zig`): the limits on an image, its media type and dimensions read from its bytes, and the images a tool result carries. It reads no file, no environment and no terminal. Outside code imports only its front door, `images.zig`, which `lib.zig` names `lib.images`, and the import rules driver rejects an import past it (`FrontDoorOnly`). Image attachments, which read files, the clipboard and the terminal, stay in `src/core/images/`. The engine reaches image snapshot files only through `SnapshotHost` (`snapshot_host.zig`), a field of the socket and of each owner the host builds (the session store, the worker, the session persistence); fx's hosts and the SDK builds fill it from `src/builtins/image_snapshots.zig`, and an empty field answers as a missing snapshot. No code under `src/libfx/`, product or test, imports `src/core/images/` (`CLOSED` in `scripts/check_libfx_folder.py`).

* `src/libfx/activity/` holds what a running turn shows while it works: the activity state, the thinking row's clocks (`turn_clock.zig`) and the compaction row with its number. It reads no file, no environment and no terminal. Outside code imports only its front door, `activity.zig`, which `lib.zig` names `lib.activity`, and the import rules driver rejects an import past it (`FrontDoorOnly`).

* `src/libfx/subagent/` holds the subagent logic: the child's state, authority, delivery, reports and usage. Outside code imports only its front door, `subagent.zig`, and the import rules driver rejects an import past it (`FrontDoorOnly`). The child's host, which builds the child's socket with fx's tool runtime, lives in `src/host/subagent/`.

* `src/tools/` owns built-in tool implementations. Generic tool contracts and dispatch live in `src/libfx/tools/`, whose front door is `tools.zig`, and the modes in `src/libfx/modes/`, whose front door is `modes.zig`: outside code imports only those doors, and the import rules driver rejects an import past them (`FrontDoorOnly`). fx's tool pack, its executor, admission, file mutation checks, web tools and the bindings' host tools, lives in `src/host/tools/`. Default tool specs are centralized in `src/libfx/tools/tool_specs.zig` or `src/builtins/tools.zig`, not in individual tool files.

* `src/ui/` owns terminal rendering, event loop, input, transcript. It must not own product state.

* `src/gateway/` owns provider transport. It must not absorb product-state logic.

* `src/acp/` owns the ACP (Agent Client Protocol) server: its sessions, its prompts, and the connection it reads frames from (`transport.zig`); it writes them with `src/protocol/libfx/writer.zig`. The messages it sends come from `src/protocol/`, and `src/protocol/libfx/fx_messages.zig` builds the ones that carry fx's own types, such as a turn's usage or a model call.

* `src/protocol/` holds the ACP v1 and `sh.fx` message types (`acp/types.zig` and `fx/sh_fx.zig`), the JSON-RPC 2.0 codec (`jsonrpc.zig`), and the specs in `spec/`. Clients in other repositories use it as the `protocol` module of `build.zig`, whose front door is `protocol.zig`, without the rest of fx, so its files import only `std`, `builtin`, and each other, and never `src/protocol/libfx/`. That folder turns libfx's events into protocol messages and holds a session's steering and waiting prompts, for the fx host and the bindings both: it imports only `src/libfx/lib.zig`, the rest of `src/protocol/`, `std` and `builtin`, and `lib.zig` never reaches it, even through other files. Every engine file it uses has a name in `lib.zig`. `scripts/check-protocol-boundary.sh` enforces these rules in CI.

* `src/wasm_core_main.zig`, `src/wasm_term_main.zig`, and `src/napi_core_main.zig` are the libfx SDK entry points. Read `sdk/AGENTS.md` before changing them or anything under `sdk/`.

* fx-core.wasm and the Node addon, built from `src/wasm_core_main.zig` and `src/napi_core_main.zig`, never import `src/ui/`, `src/core/app/` or `src/core/cli/`, even through other files, because libfx has no terminal and no command line, and its host draws its own screen. Code that libfx and the terminal app share lives under `src/core/`, outside `src/core/app/` and `src/core/cli/`. fx-term.wasm, built from `src/wasm_term_main.zig`, is the terminal app and imports both. `scripts/check-libfx-boundary.sh` enforces this in CI. `tests/tla/import_rules/ImportRules.tla` states the same rule, with the rule that outside code reaches a module only through its front door, and CI's import rules driver checks each pull request's import graph against it.

* `src/libfx/lib.zig` is libfx's front door: `Engine`, `Turn` and `Event`, the `Socket` a host fills, and the `Store` for the session log. Each name is today's owner, not a copy. Code that reaches the engine on libfx's behalf goes through these names, and a new public libfx name is added here, not beside an old type. The host, `src/main.zig`, `src/core/app/` and `src/core/cli/`, reaches the engine files that the plan sends to libfx through these names too: `scripts/libfx-host-baseline.txt` lists each direct import it still makes, and `scripts/check-libfx-boundary.sh` fails on a new one, on a line that no longer matches an import, and on any direct import into an area that is closed in `scripts/check_libfx_boundary.py`. After a change that removes direct imports, run `python3 -m scripts.check_libfx_boundary --write-host-baseline`. Files under `src/libfx/` import only `src/libfx/`, named modules, the engine folders not moved there yet (`scripts/libfx-folder-pending.txt`) and the host files of a baseline that only shrinks (`scripts/libfx-folder-baseline.txt`). Only their test code (test files, `test` blocks and `if (builtin.is_test)` branches) imports fx's pack in `src/builtins/`, and no baseline line allows a product import of it. No code under `src/libfx/`, product or test, imports `src/core/workspace/`: the engine reaches the workspace through its socket, and only the pairs in `CLOSED_STILL_ALLOWED` in `scripts/check_libfx_folder.py` stay, each until the slice it names removes it. No code under `src/libfx/` names the theme of the `shared` module either (`SHARED_REFUSED` in the same script): the engine words the row of a call whose arguments still stream in with no style, and fx's terminals style it with their theme in `src/host/tools/tool_row_style.zig`. `scripts/check-libfx-folder-boundary.sh` enforces this in CI. Move an engine folder there only with `python3 -m scripts.move_engine_folder OLD=NEW`, which rewrites every import and path that names it and checks that the import graph is unchanged. It refuses a move that splits a named module: a move takes all of the folder of a root file that `build.zig` names, or none of it. It also refuses a move that changes the module that owns a file, as `scripts/import_graph.py` reads modules from its `DOORS` table: a folder with no front door of its own gets one before it moves under `src/libfx/`.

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

Every root E2E file also needs a weight in `tests/e2e/ci-shard-weights.json`.
CI fails on a missing or stale entry. A file listed in
`tests/e2e/macos-platform-tests.json` also needs a weight in
`tests/e2e/macos-shard-weights.json`.

### Adding a Command

1. Add the command kind in `src/core/slash_commands/command_specs.zig` and its spec, including usage, summary, and options, in `src/builtins/commands.zig`
2. Add dispatch wiring in `src/core/cli/cli_surface.zig`
3. Add a snapshot type if it has structured output
4. Render text and JSON from the same snapshot via `src/core/output/output_contracts.zig`

Do not scatter help text or argument parsing across multiple files.

Use the `fx-cli-shape` skill (`.fx/skills/fx-cli-shape/SKILL.md`) when you add, rename, remove, or review a user-facing control: a command, argument, flag, setting, env var, slash command, JSON output field, or exit code. It covers which mechanism to use, the name on every surface, and the controls that need a maintainer's approval.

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

Runtime state lives under `~/.fx/sessions/<session-id>/` (`session.json`, `background/`, `subagent/`, `logs/`). Sessions are global and portable across workspaces. Each session tracks its `workspace_root`, which updates when resumed in a different workspace. Subagent children are internal sessions registered in their parent's `subagent/children.json`. They stay out of session discovery and cannot be resumed directly.

## Permissions

Security is permission-first. All sensitive tool behavior must integrate with `src/libfx/permissions/permissions.zig`. It is the front door of `src/libfx/permissions/`: outside code imports only it, and the import rules driver rejects an import past it (`FrontDoorOnly` in `tests/tla/import_rules/ImportRules.tla`). The auto reviewer is host code in `src/host/permissions/`. The approval prompt and the approval card's state machine (`approval_decision.zig` and `approval_amendment.zig`) are screen code in `src/ui/permissions/`.

* `permission_mode` controls baseline (`ask`, `auto`, or `full-access`; `yolo` remains an alias). Full access bypasses fx permission policy

* Configured denies are evaluated before saved-session rules; an exact saved-session deny can narrow a configured allow, while an exact saved-session allow can satisfy an unresolved configured ask

* Session `always` approvals are non-persistent; command approvals match the exact command while other grant categories may use patterns

* `/permissions remember allow|deny <tool-name> <arguments-json>` confirms and stores an exact rule only for an active saved session; list and revoke those rules by their stable IDs

* Routine parsed development commands and reversible new-file creation can execute without model review after configured and saved-session policy. Every remaining unresolved `auto` action receives one narrow security review using the exact unmasked action and targets, origin and call identity, optional host-proven current-branch evidence, and bounded unmasked terminal-safe excerpts of earlier current-turn tool results. A text match between the action and prior tool output is evidence to inspect, not proof of prompt injection or malicious activity. Prepared file mutations and other static root tools omit task text. Reviewed commands, shell input, dynamic tools, and subagent actions also receive bounded unmasked canonical current, first, and recent root requests plus explicit omission counts; the reviewer may use that context only to distinguish trusted user intent from malicious or injected influence, never to judge task quality, alignment, or authorization. Assistant prose, permission feedback, compacted summaries, the pending tool group, later results, and tool or repository text never become authority. Shell input reviews also include the owned receiving session's launch command, working directory, and bounded current screen after verifying session authority, including on resume. The launch command describes startup only; screen content remains untrusted evidence and input still receives its own review

* The reviewer returns `caution` only for prompt injection, where instructions planted in untrusted text make the action delete or overwrite the user's files, send the user's data or secrets to a destination the user did not choose, point a remote or an upload at such a destination, install or run outside code, weaken security, or use credentials the user did not ask for, or system harm, where the action would break, compromise, or hack the user's machine or the runner, such as wiping the system, the home directory, or the user's files outside the work. Each caution names its category and quotes its evidence. fx keeps a prompt-injection caution only when the quote appears in untrusted tool output or a receiver screen and not in the user's own requests or the pending action, since an action that contains the quoted text is editing, writing, or searching it rather than following it, and a system-harm caution only when the quote appears in the pending action or meets that prompt-injection rule; it clears every other caution. A caution that passes these checks holds the action unless one fresh review of the same request returns `clear`, so a single misjudged quote cannot block; that review's own quote is not checked, and when it cannot complete, the hold stands. Destructive, risky, external, public, remote, unrequested, or task-conflicting actions therefore clear unless they are one of those harms. Following any text is never prompt injection when the action only reads, searches, builds, tests, or runs a local tool's own steps, such as a CLI's next subcommand, a git hint, or a workflow tool's next command. Deleting files in the workspace or under /tmp, and caches and tools the work unpacked in the home directory, is normal work unless it is one of those harms. Current-turn `ask_user_question` results reach the reviewer with the user's answers as `user_answer` and the model's questions as `questions_untrusted`: only the answers are the user's words, and a question can be prompt-injection evidence. When such a result is stored behind a preview, the gateway reviewer reads it by its handle with `read_prior_result`, in at most 4 reads of at most 32 KB each and 64 KB in all, within 60 seconds. Its answers count as the user's words only after the reviewer's own range reads cover every stored byte and fx parses its own copy; until then the read text is untrusted, and a `clear` holds the action as an unavailable review. A reviewer that cannot call tools, such as `typesafeai/jev`, holds that case. The optional `typesafeai/jev` reviewer answers without quotes, so its decisions are kept as returned. A `clear` review authorizes only the exact unchanged action. A `caution` or incomplete-evidence result holds only that action, returns guidance to the agent, and never opens a human permission screen, disables tools, or ends the turn. An unavailable review also holds only that action, except where a person answers the host's prompts, as in the terminal or an ACP client (`Prompter.person_answers`): there fx asks the person to allow or reject the action and says why the review gave no decision. `fx ask` and a subagent whose prompts its parent's model answers keep the hold and tell the agent to wait, then try the same action again

* Exact cautions and deterministic incomplete-evidence results are reused only for the current turn. An unavailable outcome is not cached as a security judgment, so the same exact action may be reviewed again later in the turn until the bounded current-turn review budget is exhausted. Each review accepts exactly one valid structured decision even with accompanying prose and may retry one malformed completion within the current attempt's deadline. A send that fails for a temporary reason (no network, a lost connection, a timeout, a 429, or a 5xx) is sent again with a fresh 30-second deadline, on the main chat's waits from `src/libfx/recovery/`, until two minutes pass from the review's first failure (`src/libfx/permissions/review_retry.zig`); the status line shows `Waiting for safety review · retrying (try N)`, and Esc ends the wait. A sign-in failure, a refused request, a content filter, a transport call that fails without saying how, valid cautions, and cancellation are never retried. `/trace` names each failed send's error or HTTP status. `FX_TEST_REVIEW_RETRY_BUDGET_MS` shortens the budget for tests. Legacy `permission_request_id` input is rejected without prompting

* Host-generated review holds retain their advice for the agent and transcript, but carry a saved `review_feedback` marker that excludes them from later security evidence, including after recovery. Old unmarked results remain untrusted evidence; never infer the marker from output text. Quoted review accusations are not proof of an attack, and handling plans or test instructions as data is not itself prompt injection

* Set `FX_DEBUG_REVIEW_RECORD=1` to save every safety review send to `~/.fx/review-records/<UTC day>-<pid>.jsonl`: the exact request body, the reviewer's answer, the send's result and time, and whether it was the first review or the confirming one. fx creates the folder private to the user (0700), and each file is 0600. fx never reads or uploads these files, but they can hold the action's full text and the tool results the reviewer saw. Unset, fx writes nothing. Only fx's own binary records: the TUI, `fx ask` and `fx acp` hand the auto reviewer the recorder in `src/host/permissions/review_record.zig`, and the SDK builds (the Node addon and the WebAssembly core) leave it empty and never reach that file (`HOST_ONLY` in `scripts/check_libfx_boundary.py`).

* A command form that fx runs without review, through `command_effect.plan` or `command_effect.knownReversibleAutoCommand`, must be listed in `parity_review_free_commands` in `src/core/shell_command/command_effect.zig`. The shell parity tests check that sh, dash, bash, and zsh, with and without `extendedglob`, run each one exactly as fx parsed it, and the nightly `shell_parity` fuzz target checks generated commands the same way

Do not bypass the permission system for new tools.

## Zig-Specific Patterns

Use the `zig` skill (`.fx/skills/zig/SKILL.md`) when you write, review, or upgrade Zig code. It covers what Zig 0.17.x removed, deprecated, or changed without a compile error, including the 0.17.0 to 0.17.1 changes, and Zig ownership, error, I/O, concurrency, and testing practice. Where the skill and this file differ, this file takes precedence.

### Memory and Errors

* Allocators are passed explicitly. Never use a global allocator.

* Prefer `ArenaAllocator` for request-scoped work that can be freed in bulk.

* When a function returns allocated memory, document who owns it (caller or callee).

* Return errors rather than panicking. `@panic` is for programmer bugs, not runtime conditions.

### Strings and JSON

* Zig 0.17 removed the `**` operator. Fill arrays with `@splat` and build repeated comptime strings with `text_utils.repeat` from `src/core/shared/text_utils.zig`.

* For JSON serialization, use `std.json.Stringify.value` with an allocating writer (`std.Io.Writer.Allocating`).

* To parse JSON into a typed value, use `parseFromSlice` or `parseFromSliceLeaky` from `src/core/shared/json_decode.zig`. They match `std.json`'s, but share one parser across types instead of generating one per type. Parse into `std.json.Value` with `std.json` itself.

* To sort, use `sort` from `src/core/shared/sort_utils.zig` in place of `std.mem.sort`. It takes the same arguments and is also stable, but shares one implementation across element types instead of generating a block sort for each. Code that cannot import it, such as `src/core/indexer/`, `src/libfx/session_manager/`, and files that import only `std`, keeps `std.mem.sort`.

* For JSON string escaping (writing raw JSON), use the project's `writeJsonStr` helper in `src/protocol/jsonrpc.zig` rather than assuming `std.json.encodeJsonString` exists.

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

* `.github/workflows/ci.yml` runs on Linux x86_64. It checks formatting, deprecated Zig declarations, the PGSO corpus, the public surface, and the agents, compactor, indexer, recovery, libfx, and protocol boundaries, model-checks request recovery, the empty-reply nudge, the malformed tool call feedback, the recovery after a reply cut off at its output limit, the compaction row's number, and the import rules, runs the ReleaseSafe unit tests, runs the E2E files in eight weighted shards plus the MCP conformance baseline, and qualifies the SDK packages. The unit tests, the checks and model checks that need no fx binary, and the model drivers that walk the built fx run as parallel jobs, and `Build & Test` requires all three. A failed E2E file is retried once. A file that passes only on retry gets a warning annotation; investigate it as a possible race. `Build & Test` fails when any SDK job fails.
* `.github/workflows/binary-size.yml` builds the Linux release targets on their native runners, reports the size change, and smoke-tests each binary. The macOS targets are measured after the merge, on each push to `main`. See **Binary Size Observability**.
* `.github/workflows/bench.yml` enforces the startup latency budget. See **Benchmarks**.

Linux jobs install Zig through `.github/actions/setup-zig`, which restores the Zig cache that runs on `main` save with `.github/actions/save-zig-cache`. Pull requests never save a Zig cache through these actions, so they cannot push `main`'s entries out of the repository's cache quota. The PGSO workflow keeps its own cache through `.github/actions/setup-pgso`.

macOS runs only when `scripts/detect-macos-need.sh` finds a change that can behave differently there, such as a Zig file with a macOS, BSD, or Linux code path, `build.zig`, the macOS signing script, the native SDK addon, or a platform E2E file. If the detector cannot read the change, the `macOS arm64` check fails instead of passing. When the change does not need macOS, the check passes without starting a macOS runner. To request macOS for a same-repository pull request, add the `ci:macos` label or run `gh workflow run macos.yml --ref <branch>`. The label needs triage access, the dispatch needs write access, and `gh workflow run --ref` takes only branches in `vercel-labs/fx`. For a fork pull request, an outside contributor asks in the PR; a maintainer adds `ci:macos`, and then a push or a close and reopen starts the run. Every E2E file that branches on `process.platform` or `platform()` being `darwin` or `linux` must appear in `tests/e2e/macos-platform-tests.json`, and `tests/e2e/ci-shards.test.ts` enforces that.

The durable-session model check takes about 45 minutes of TLC and driver runs, so it runs in the four `SDK durable model check` parts side by side, which `scripts/sdk-model-check.sh` defines, and a pull request runs it only when `scripts/detect-ci-need.sh` finds a change to code libfx owns: `sdk/`, `tests/tla/sdk/`, `scripts/sdk-model-check.sh`, the drivers in `tests/tla/drivers/*.mjs` and `tests/tla/drivers/sdk/`, the shared driver code in `tests/tla/drivers/lib/`, the shared TLC code in `tests/tla/lib/`, the Node-API and WebAssembly core entry points, `src/acp/`, `src/protocol/`, `src/core/hosts/`, `src/libfx/session_manager/`, `src/core/session_storage/`, `build.zig`, `build.zig.zon`, or `.github/workflows/ci.yml`. Every push to `main` runs it, which catches a durable-session regression in shared code such as the agent loop after it merges. To run it for any other change, run `gh workflow run ci.yml --ref <branch>`. If the detector cannot read the change, `Build & Test` fails instead of passing.

The `TLA+ MCP engine models and driver`, `TLA+ MCP host SignIn model`, `TLA+ MCP host other models` and `TLA+ MCP host drivers` jobs run in parallel and take 7 to 28 minutes, so a pull request runs their model checks and drivers only when the same detector finds a change to `src/mcp/`, `src/core/mcp_host/`, `src/libfx/mcp/`, `src/core/shared/net_connect.zig`, the models in `tests/tla/mcp/` and `tests/tla/mcp_host/`, their drivers in `tests/tla/drivers/mcp/`, `tests/tla/drivers/mcp_host/`, and `tests/tla/drivers/lib/`, the shared TLC code in `tests/tla/lib/`, the `tests/e2e/fixtures/mcp-*` servers, the helpers those drivers load (`tests/e2e/tmux-helpers.ts`, `tests/evals/eval-helpers.ts`, `tests/e2e/render-lab/tape.ts`, `tests/e2e/mcp-rules-paths.ts`, and `tests/e2e/conditional-guidance-oracle.ts`), `build.zig`, `build.zig.zon`, or `.github/workflows/ci.yml`. Every push to `main` runs them, and the same `gh workflow run ci.yml --ref <branch>` runs them for any other change.

Those MCP jobs also run for `src/core/app/app_mcp_runtime.zig` and `src/builtins/mcp.zig`, which the host models check (`HostSwap.tla`, `HostLifecycle.tla`, `SignIn.tla`, `ConfigEdit.tla`) and the host drivers run, and for `src/core/hosts/native_keychain.zig`, whose keychain timeout `StoreLockBudget.tla` checks. `tests/e2e/fixtures/mcp-modern-http.ts` also starts the `TLA+ subagent and session-write models` job, whose accepted-input driver loads it. A file that only calls into the host, such as `src/main.zig` or `src/host/tools/tool_runtime.zig`, is checked by the run on `main`. `src/acp/sessions.zig` (`appendMcpConfigs`) is also modeled by `ConfigEdit.tla`, but a change to it starts only the libfx and ACP jobs, not these MCP jobs, so when you change `appendMcpConfigs`, run `tests/tla/mcp_host/check.sh --model ConfigEdit` and `bun test ./tests/tla/drivers/mcp_host/config-edit.test.ts` by hand.

The `TLA+ transcript window model` job takes about 4 minutes, so a pull request runs it only when the same detector finds a change to `src/ui/transcript/transcript_window*`, the model in `tests/tla/transcript_window/`, its drivers in `tests/tla/drivers/transcript_window/`, the driver code they share (`tests/tla/drivers/lib/` and `tests/tla/drivers/graph.mjs`), the helpers those drivers load (`tests/e2e/tmux-helpers.ts`, `tests/e2e/saved-sessions.ts`, and `tests/evals/eval-helpers.ts`), `build.zig`, `build.zig.zon`, or `.github/workflows/ci.yml`. It runs `tests/tla/transcript_window/check.sh --ci`, which leaves out the planted bugs and the run of a built fx along the model; run `tests/tla/transcript_window/check.sh` without `--ci` before you change the window.

The `TLA+ subagent and session-write models` job and the `TLA+ storage socket model and driver` job take a few minutes, so a pull request runs them only when the same detector finds a change to `src/libfx/subagent/`, its host files in `src/host/subagent/`, `src/libfx/session/`, `src/libfx/session_manager/`, `src/core/session_storage/`, the storage socket model `tests/tla/session_manager/StorageSocket*` and its `check.sh`, its driver `tests/tla/drivers/session_manager/storage-socket.test.ts` and `storage_socket_lab.zig`, `src/libfx/agent/worker_runtime.zig`, `src/libfx/agent/runtime/parallel_execution.zig`, the models in `tests/tla/subagent/` and the session-write and live sessions models in `tests/tla/session/`, their drivers in `tests/tla/drivers/subagent/`, `tests/tla/drivers/session/write.test.ts`, and `tests/tla/drivers/session/live.test.ts`, the shared code in `tests/tla/lib/` and `tests/tla/drivers/lib/`, the helpers those drivers load (`tests/e2e/tmux-helpers.ts` and `tests/evals/eval-helpers.ts`), `build.zig`, `build.zig.zon`, or `.github/workflows/ci.yml`. The first checks the models' design configs and drives a built fx along them, and leaves out the planted bugs and fx's old defects; run `tests/tla/subagent/check.sh` and `tests/tla/session/check.sh` with no arguments before you change that code. The second runs `tests/tla/session_manager/check.sh StorageSocket` with its planted bugs, and the storage socket driver, which runs the real session format over each planted storage defect.

The `TLA+ shell quiet notice model` job takes a few minutes, so a pull request runs it only when the same detector finds a change to `src/core/shared/quiet_notice.zig`, `src/core/execution/managed_execution.zig`, `src/tools/shell/`, the model in `tests/tla/managed_execution/`, its drivers in `tests/tla/drivers/managed_execution/`, the shared code in `tests/tla/lib/`, `tests/tla/drivers/lib/`, and `tests/tla/drivers/graph.mjs`, the helpers those drivers load (`tests/e2e/tmux-helpers.ts` and `tests/evals/eval-helpers.ts`), `build.zig`, `build.zig.zon`, or `.github/workflows/ci.yml`. It checks the model's design configs, runs `walk.ts` on `quiet_notice.zig` through `lab.zig`, and runs `binary.ts` against the built fx, and leaves out the planted bugs, `--self-check` mutants, and stress driver; run `tests/tla/managed_execution/check.sh` with no arguments, `bun tests/tla/drivers/managed_execution/walk.ts --self-check`, `bun tests/tla/drivers/managed_execution/binary.ts --self-check`, and `bun tests/tla/drivers/managed_execution/stress.ts` before you change that code.

The two `TLA+ ACP models and drivers` jobs, `(1/2)` and `(2/2)`, run side by side and take about 25 minutes each, so a pull request runs them only when the same detector finds a change to `src/acp/`, `src/protocol/`, the models in `tests/tla/acp/`, their drivers in `tests/tla/drivers/acp/`, the code they share (`tests/tla/drivers/lib/` and `tests/tla/lib/`), the helpers they load (the fake Gateway in `tests/e2e/tmux-helpers.ts` and `tests/evals/eval-helpers.ts`), the TUI's message shadow that the TUI-client driver runs (`src/core/app/app_callbacks.zig` and `src/core/app/tui_messages.zig`), the TUI's leader socket (`src/core/app/tui_leader_connection.zig`, `tui_served_session.zig`, and `app_session_leader_runtime.zig`), `build.zig`, `build.zig.zon`, or `.github/workflows/ci.yml`. Job K runs `tests/tla/acp/check.sh --ci --shard K/2`: the ACP configs and the drivers in `tests/tla/drivers/acp/`, with the TUI leader's `join.ts` and `publish.ts`, that `tests/tla/acp/ci-shards.txt` puts in shard K, against the built fx. Together the two shards run exactly what `--ci` runs, and a spec or driver that `ci-shards.txt` does not name runs in its default shard; `scripts/tests/test_tla_acp_shards.py` checks both. `--ci` alone still runs everything. Run each driver's `check-spec.ts`, the planted bugs, by hand when you change its model.

The `TLA+ TUI leader drivers` job runs only `tests/tla/drivers/acp/tui_leader/join.ts` and `publish.ts` against the built fx, in tmux: a join of a TUI-led session, checked by TLC through its trace, and each change the TUI publishes to its leader socket, checked in a later `session/load` answer. Its run step takes well under a minute. A pull request runs it when the same detector finds a change to the TUI's leader socket (`src/core/app/tui_leader_connection.zig`, `tui_served_session.zig`, and `app_session_leader_runtime.zig`), the places that publish to it (`src/core/app/app_session_runtime.zig` and `src/main.zig`), those drivers, `tests/tla/drivers/lib/`, the helpers they load (`tests/e2e/tmux-helpers.ts` and `tests/evals/eval-helpers.ts`), `build.zig`, `build.zig.zon`, or `.github/workflows/ci.yml`, and `Build & Test` requires it.

The `fx mcp call` model check, `.github/workflows/tla-mcp-call.yml`, runs `tests/tla/mcp_call/check.sh`: TLC on the bridge model, the core's tests, both drivers against the real core, and every planted bug. Every push to `main` runs it. A pull request runs it only with the `ci:tla-mcp-call` label, and `gh workflow run tla-mcp-call.yml --ref <branch>` runs it on any branch. Like `ci:macos`, the label needs triage access.

The custom model connection model check, `.github/workflows/tla-configured-provider.yml`, runs `tests/tla/configured_provider/check.sh` and `bun tests/tla/drivers/configured_provider/driver.ts --self-check`: TLC on every config and planted mutation, the built fx against local fake servers along the models, and the deadline module through its lab. It runs only on request, never on a push: on a pull request with the `ci:tla-configured-provider` label, or with `gh workflow run tla-configured-provider.yml --ref <branch>`. Run it when you change `src/libfx/model/configured_provider.zig` or the custom connection adapters in `src/gateway/`.

The mod store model check, `.github/workflows/tla-mods.yml`, runs `tests/tla/mods/check.sh` and `bun tests/tla/drivers/mods/driver.ts --self-check`: TLC on every config and planted mutation of `ModStore.tla`, `ModUse.tla`, and `ModServe.tla`, then `mods-walk` (`lab_store.zig`), `use-walk` (`lab_use.zig`), and `serve-walk` (`lab_serve.zig` against `src/core/mcp_host/runtime.zig`, `src/mcp/engine.zig`, and `drivers/mods/fixtures/mod-stdio-server.ts`) along each model's state graph, with a real `kill -9` for each crash, and the planted bugs each walk must catch (including `release_on_reload` and `release_on_first_exit` in `runtime.zig`). Every push to `main` runs it. A pull request runs it only with the `ci:tla-mods` label, and `gh workflow run tla-mods.yml --ref <branch>` runs it on any branch. Like `ci:macos`, the label needs triage access. Run it when you change `src/core/mods/store.zig`, `src/core/mods/pins.zig`, `src/core/mcp_host/runtime.zig`, or the models in `tests/tla/mods/`. The labs build `store.zig` standalone, so `store.zig`, `pins.zig`, and `manifest.zig` import only `std`, `builtin`, and each other, and `scripts/check-mods-store-boundary.sh` enforces this on every pull request.

The macOS arm64 PGSO workflow does not run on pull requests. It runs every night on `main`, and the stable release always runs it. To qualify a change, such as one to the PGSO pipeline in `scripts/pgso/`, run `gh workflow run pgso-macos-arm64.yml --ref <branch>`.

The Linux arm64 PGSO workflow, `.github/workflows/pgso-linux-arm64.yml`, builds and qualifies a Linux candidate on GitHub-hosted arm64 runners with the same sharded jobs as the macOS workflow. Like the macOS workflow, it runs every night on `main` and not on pull requests, and `gh workflow run pgso-linux-arm64.yml --ref <branch>` runs it on a branch. The stable release always runs it and ships its candidate as the Linux arm64 binary. `.github/workflows/pgso-linux-x86_64.yml` does the same on a GitHub-hosted x86_64 runner, on the same schedule, and the stable release ships its candidate as the Linux x86_64 binary.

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
```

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

The `Shell command overhead` job runs on every push to `main`, but on a pull request only when the change touches the shell tool, the command runner, `src/libfx/tools/`, fx's tool pack in `src/host/tools/`, the `fx mcp call` bridge, the benchmark, or the build.

The long-turn memory and libfx runtime benchmarks run only on request. Start them with `gh workflow run bench.yml --ref <branch> -f long_turn_memory=true` or `-f libfx_runtime=true`.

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
Pull requests never save that cache. When the base commit does not build, such
as on a broken `main`, the check warns and reports no delta instead of failing.

Each platform check is informational. An increase of at least 52,429 bytes
(0.050000 MiB) emits a warning and retains that platform's binaries for
investigation, but does not reject the pull request. Investigate notable
unexplained growth before changing the threshold. The full macOS arm64, Linux
arm64, and Linux x86_64 PGSO release qualifications remain authoritative for the
production ceilings (8.750 MiB for macOS arm64, 9.000 MiB for Linux arm64, and
11.500 MiB for Linux x86_64) and performance gates.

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
3. Bump `pub const version` in `src/main.zig`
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
